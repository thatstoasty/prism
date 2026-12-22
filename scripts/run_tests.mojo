"""Runs the test files in parallel and reports the results the way pytest does.

Each file runs in its own `mojo` process, started with `posix_spawnp`, so a crash in one file
(a segfault in FFI code, say) can't take the others or the runner down. The runner passes each
file `--report <path>`; the file's `main` hands its suite to `run_suite` (`test/harness.mojo`),
which writes one record per test there. A file that exits without writing one is reported as an
error with its output, which is how compile errors and crashes show up.

Build and run it with `pixi run tests`, or by hand:

```
mojo build -I test scripts/run_tests.mojo -o build/run_tests
./build/run_tests [options] [path[::test[,test...]] ...]
```

With no paths, runs every `test/test_*.mojo`. A path may be a directory, a file, or a file with
`::` and test names, which runs only those tests (`--only`). Run with `-h` for the options.
"""

from harness import REPORT_FLAG, TestOutcome, TestRecord, read_report
from std import os, tempfile
from std.builtin.sort import sort
from std.ffi import CompilationTarget, OwnedDLHandle, c_int, external_call
from std.sys import argv, exit, num_logical_cores
from std.time import perf_counter_ns, sleep


# ===----------------------------------------------------------------------=== #
# Processes
# ===----------------------------------------------------------------------=== #

comptime _O_RDONLY = c_int(0)
comptime _O_WRONLY = c_int(1)
comptime _O_CREAT = c_int(0x200) if CompilationTarget.is_macos() else c_int(0x40)
comptime _O_TRUNC = c_int(0x400) if CompilationTarget.is_macos() else c_int(0x200)
comptime _WNOHANG = c_int(1)
comptime _SIGKILL = c_int(9)
# `posix_spawn_file_actions_t` is a pointer on macOS and an 80-byte struct in glibc. `Int` elements
# give the buffer pointer alignment; 32 of them leave room to spare on both.
comptime _FILE_ACTIONS_WORDS = 32


def _environ() raises -> Int:
    """Returns the process's `environ` (a `char **`), so children inherit the environment."""
    comptime if CompilationTarget.is_macos():
        # `environ` isn't visible to code loaded after the executable on macOS; this is the
        # supported way to reach it.
        var environ_ptr = external_call["_NSGetEnviron", Int]()
        return Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=environ_ptr)[]
    else:
        var process = OwnedDLHandle()
        return process.get_symbol[Int]("environ")[][]


def _check(rc: c_int, what: StaticString) raises:
    if rc != 0:
        raise Error(t"{what} failed with error {rc}")


def _spawn(mut args: List[String], mut log_path: String, environ: Int) raises -> c_int:
    """Starts `args` with stdin from /dev/null and stdout and stderr going to `log_path`.

    Args:
        args: The program (looked up on `PATH`) and its arguments.
        log_path: The file the child's output goes to; created or truncated.
        environ: The environment for the child, from `_environ`.

    Returns:
        The child's pid.
    """
    var actions = List[Int](length=_FILE_ACTIONS_WORDS, fill=0)
    var dev_null = String("/dev/null")
    _check(external_call["posix_spawn_file_actions_init", c_int](actions.unsafe_ptr()), "posix_spawn_file_actions_init")
    try:
        _check(
            external_call["posix_spawn_file_actions_addopen", c_int](
                actions.unsafe_ptr(), c_int(0), dev_null.as_c_string_span().ptr(), _O_RDONLY, c_int(0)
            ),
            "posix_spawn_file_actions_addopen",
        )
        _check(
            external_call["posix_spawn_file_actions_addopen", c_int](
                actions.unsafe_ptr(),
                c_int(1),
                log_path.as_c_string_span().ptr(),
                _O_WRONLY | _O_CREAT | _O_TRUNC,
                c_int(0o644),
            ),
            "posix_spawn_file_actions_addopen",
        )
        _check(
            external_call["posix_spawn_file_actions_adddup2", c_int](actions.unsafe_ptr(), c_int(1), c_int(2)),
            "posix_spawn_file_actions_adddup2",
        )

        # SAFETY: `args` is borrowed for the whole call, so every pointer in `argv` stays valid
        # until `posix_spawnp` has copied the arguments into the child.
        var argv = List[Int](capacity=len(args) + 1)
        for ref arg in args:
            argv.append(Int(arg.as_c_string_span().ptr()))
        argv.append(0)

        var pid = c_int(0)
        var rc = external_call["posix_spawnp", c_int](
            Pointer(to=pid), args[0].as_c_string_span().ptr(), actions.unsafe_ptr(), 0, argv.unsafe_ptr(), environ
        )
        if rc == 2:  # ENOENT
            raise Error(t"could not find `{args[0]}` on PATH; run under `pixi run` or pass --mojo")
        _check(rc, "posix_spawnp")
        _ = argv^
        _ = dev_null^
        _ = external_call["posix_spawn_file_actions_destroy", c_int](actions.unsafe_ptr())
        return pid
    except e:
        _ = external_call["posix_spawn_file_actions_destroy", c_int](actions.unsafe_ptr())
        raise e^


@fieldwise_init
struct _Exit(ImplicitlyCopyable):
    """How a child ended, decoded from a `waitpid` status."""

    var pid: c_int
    var code: Int
    """The exit code, or -1 if a signal ended it."""
    var signal: Int
    """The signal that ended it, or 0."""


def _wait_any() -> Optional[_Exit]:
    """Collects one child that has finished, without blocking.

    Returns:
        The child, or None if no child has finished yet.
    """
    var status = c_int(0)
    var pid = external_call["waitpid", c_int](c_int(-1), Pointer(to=status), _WNOHANG)
    if pid <= 0:
        return None
    var term_signal = Int(status & 0x7F)
    if term_signal == 0:
        return _Exit(pid=pid, code=Int((status >> 8) & 0xFF), signal=0)
    return _Exit(pid=pid, code=-1, signal=term_signal)


def _signal_name(signal: Int) -> String:
    if signal == 4:
        return "SIGILL"
    if signal == 6:
        return "SIGABRT"
    if signal == 9:
        return "SIGKILL"
    if signal == 11:
        return "SIGSEGV"
    if signal == 7 or signal == 10:
        return "SIGBUS"
    return String(t"signal {signal}")


# ===----------------------------------------------------------------------=== #
# Options
# ===----------------------------------------------------------------------=== #


@fieldwise_init
struct _Target(Copyable):
    """A test file and, if any were given with `::`, the only tests to run in it."""

    var path: String
    var only: List[String]


struct _Options(Movable):
    var targets: List[_Target]
    var jobs: Int
    var keyword: String
    var exit_first: Bool
    var verbose: Bool
    var timeout_s: Int
    var durations: Int
    var defines: List[String]
    var mojo: String
    var color: Bool

    def __init__(out self):
        self.targets = []
        self.jobs = max(1, min(num_logical_cores(), 4))
        self.keyword = ""
        self.exit_first = False
        self.verbose = False
        self.timeout_s = 900
        self.durations = 0
        self.defines = ["ASSERT=all"]
        self.mojo = "mojo"
        self.color = external_call["isatty", c_int](c_int(1)) == 1 and not os.getenv("NO_COLOR")


comptime _USAGE = """usage: run_tests [options] [path[::test[,test...]] ...]

Runs Mojo test files in parallel, one process per file. With no paths, runs test/test_*.mojo.

options:
  -j, --jobs N        files to run at once (default: min(cores, 4))
  -k TEXT             only run files whose path contains TEXT
  -x, --exitfirst     stop after the first failing file
  -v, --verbose       one line per test instead of one character
  --timeout SECONDS   kill a file that runs longer than this (default: 900)
  --durations N       list the N slowest tests
  -D KEY[=VALUE]      pass a define to mojo (default: ASSERT=all; giving any replaces it)
  --mojo PATH         the mojo executable (default: mojo, looked up on PATH)
  --color yes|no      color the output (default: when stdout is a terminal and NO_COLOR is unset)
  -h, --help          show this message
"""


def _usage_error(message: String) -> None:
    print("run_tests: error:", message)
    print(_USAGE)
    exit(4)


def _int_arg(args: List[String], i: Int, flag: StaticString) raises -> Int:
    if i >= len(args):
        _usage_error(String(flag, " needs a value"))
    try:
        return Int(args[i])
    except:
        _usage_error(String(flag, " needs a number, got ", args[i]))
    return 0


def _collect_dir(dir: String, mut targets: List[_Target]) raises:
    var names = os.listdir(dir)
    sort(names)
    for name in names:
        if name.startswith("test_") and name.endswith(".mojo"):
            targets.append(_Target(path=os.path.join(dir, name), only=[]))


def _add_target(arg: String, mut targets: List[_Target]) raises:
    var parts = arg.split("::", maxsplit=1)
    var path = String(parts[0])
    if len(parts) == 2:
        var only = List[String]()
        for name in parts[1].split(","):
            if name:
                only.append(String(name))
        # `a.mojo::x a.mojo::y` runs both tests in one process.
        for ref target in targets:
            if target.path == path:
                target.only.extend(only^)
                return
        if not os.path.isfile(path):
            _usage_error(String("no such file: ", path))
        targets.append(_Target(path=path, only=only^))
    elif os.path.isdir(path):
        _collect_dir(path, targets)
    elif os.path.isfile(path):
        targets.append(_Target(path=path, only=[]))
    else:
        _usage_error(String("no such file or directory: ", path))


def _parse_options() raises -> _Options:
    var args = List[String]()
    for arg in argv():
        args.append(String(arg))

    var options = _Options()
    var defines_given = False
    var i = 1
    while i < len(args):
        var arg = args[i]
        if arg == "-h" or arg == "--help":
            print(_USAGE)
            exit(0)
        elif arg == "-j" or arg == "--jobs":
            i += 1
            options.jobs = max(1, _int_arg(args, i, "--jobs"))
        elif arg.startswith("-j") and arg.byte_length() > 2:
            options.jobs = max(1, _int_arg([String(arg[byte=2:])], 0, "-j"))
        elif arg == "-k":
            i += 1
            if i >= len(args):
                _usage_error("-k needs a value")
            options.keyword = args[i]
        elif arg == "-x" or arg == "--exitfirst":
            options.exit_first = True
        elif arg == "-v" or arg == "--verbose":
            options.verbose = True
        elif arg == "--timeout":
            i += 1
            options.timeout_s = _int_arg(args, i, "--timeout")
        elif arg == "--durations":
            i += 1
            options.durations = _int_arg(args, i, "--durations")
        elif arg == "-D":
            i += 1
            if i >= len(args):
                _usage_error("-D needs a value")
            if not defines_given:
                options.defines.clear()
                defines_given = True
            options.defines.append(args[i])
        elif arg == "--mojo":
            i += 1
            if i >= len(args):
                _usage_error("--mojo needs a value")
            options.mojo = args[i]
        elif arg == "--color":
            i += 1
            if i >= len(args) or (args[i] != "yes" and args[i] != "no"):
                _usage_error("--color needs yes or no")
            options.color = args[i] == "yes"
        elif arg.startswith("-"):
            _usage_error(String("unknown option: ", arg))
        else:
            _add_target(arg, options.targets)
        i += 1

    if len(options.targets) == 0:
        _collect_dir("test", options.targets)
    if options.keyword:
        var kept = List[_Target]()
        for target in options.targets:
            if options.keyword in target.path:
                kept.append(target.copy())
        options.targets = kept^
    return options^


# ===----------------------------------------------------------------------=== #
# Results
# ===----------------------------------------------------------------------=== #


struct _FileResult(Copyable):
    """What one test file did."""

    var path: String
    var records: List[TestRecord]
    var problem: String
    """Why the file as a whole is an error (didn't compile, crashed, timed out), or empty."""
    var output: String
    """Everything the process printed: test output, compiler errors, crash messages."""
    var duration_ns: Int
    var deselected: Int
    """Tests the `file::name` selection left out."""

    def __init__(out self, path: String, duration_ns: Int):
        self.path = path
        self.deselected = 0
        self.records = []
        self.problem = ""
        self.output = ""
        self.duration_ns = duration_ns

    def count(self, outcome: TestOutcome) -> Int:
        var n = 0
        for record in self.records:
            if record.outcome == outcome:
                n += 1
        return n

    def failed(self) -> Bool:
        return self.problem.byte_length() > 0 or self.count(TestOutcome.failed) > 0


def _read_file(path: String) -> String:
    try:
        with open(path, "r") as f:
            return f.read()
    except:
        return ""


def _remove(path: String):
    try:
        os.remove(path)
    except:
        pass


def _collect_result(
    target: _Target,
    exit: _Exit,
    timed_out: Bool,
    timeout_s: Int,
    duration_ns: Int,
    report_path: String,
    log_path: String,
) -> _FileResult:
    var result = _FileResult(target.path, duration_ns)
    result.output = _read_file(log_path)
    var report_text = _read_file(report_path)
    _remove(report_path)
    _remove(log_path)

    if timed_out:
        result.problem = String(t"timed out after {timeout_s}s")
    elif exit.signal != 0:
        result.problem = String("killed by ", _signal_name(exit.signal))
    elif report_text:
        var records: List[TestRecord]
        try:
            records = read_report(report_text)
        except e:
            result.problem = String("could not read its test report: ", e)
            return result^
        # Tests left out by `file::name` come back as skipped; count them as deselected instead.
        for ref record in records:
            if len(target.only) > 0 and record.name not in target.only:
                result.deselected += 1
            else:
                result.records.append(record.copy())
        if exit.code != 0:
            result.problem = String(t"exited with code {exit.code} after its tests ran")
    elif exit.code == 0:
        # A file whose main doesn't use `run_suite` (a plain script) passes by exiting cleanly. It has
        # no time of its own: the process time is mostly compiling, so it would top `--durations`.
        result.records.append(TestRecord(name="main", outcome=TestOutcome.passed, duration_ns=0, error=""))
    else:
        result.problem = String(t"exited with code {exit.code} without a test report (compile error or crash)")
    return result^


# ===----------------------------------------------------------------------=== #
# Output
# ===----------------------------------------------------------------------=== #


struct _Painter(ImplicitlyCopyable):
    var enabled: Bool

    def __init__(out self, enabled: Bool):
        self.enabled = enabled

    def paint(self, text: String, code: Int) -> String:
        if not self.enabled:
            return text
        return String("\x1b[", code, "m", text, "\x1b[0m")

    def green(self, text: String) -> String:
        return self.paint(text, 32)

    def red(self, text: String) -> String:
        return self.paint(text, 31)

    def yellow(self, text: String) -> String:
        return self.paint(text, 33)

    def bold(self, text: String) -> String:
        return self.paint(text, 1)


def _width() -> Int:
    try:
        return max(40, Int(os.getenv("COLUMNS", "80")))
    except:
        return 80


def _banner(text: String, fill: StaticString, width: Int) -> String:
    """Centers ` text ` in a line of `fill`, like pytest's section headers."""
    if not text:
        return String(fill) * width
    var label = String(" ", text, " ")
    var side = max(1, (width - label.byte_length()) // 2)
    var line = String(fill) * side + label + String(fill) * side
    if line.byte_length() < width:
        line += fill
    return line^


def _seconds(ns: Int) -> String:
    var hundredths = (ns + 5_000_000) // 10_000_000
    var frac = hundredths % 100
    return String(hundredths // 100, ".", "0" if frac < 10 else "", frac, "s")


def _percent(done: Int, total: Int) -> String:
    var pct = String(done * 100 // max(total, 1))
    return String("[", " " * (3 - pct.byte_length()), pct, "%]")


def _short_error(text: String) -> String:
    """The first line of an error, without the `At <file>:<line>:<col>: ` that assertions add."""
    var lines = text.splitlines()
    if len(lines) == 0:
        return ""
    var line = String(lines[0])
    if line.startswith("At "):
        var parts = line.split(": ", maxsplit=1)
        if len(parts) == 2:
            var message = String(parts[1])
            line = message^
    return line.replace("\t", " ")


def _print_progress(result: _FileResult, done: Int, total: Int, options: _Options, painter: _Painter):
    var percent = _percent(done, total)
    var tint = painter.red(percent) if result.failed() else painter.green(percent)
    if options.verbose:
        for record in result.records:
            var label: StaticString
            var code: Int
            if record.outcome == TestOutcome.passed:
                label, code = "PASSED", 32
            elif record.outcome == TestOutcome.failed:
                label, code = "FAILED", 31
            else:
                label, code = "SKIPPED", 33
            var used = result.path.byte_length() + 2 + record.name.byte_length() + 1 + label.byte_length()
            print(
                result.path,
                "::",
                record.name,
                " ",
                painter.paint(label, code),
                " " * max(1, _width() - used - 6),
                tint,
                sep="",
            )
        if result.problem:
            var used = result.path.byte_length() + 6
            print(result.path, " ", painter.red("ERROR"), " " * max(1, _width() - used - 6), tint, sep="")
        return

    var marks = String()
    var visible = 0
    for record in result.records:
        if record.outcome == TestOutcome.passed:
            marks += painter.green(".")
        elif record.outcome == TestOutcome.failed:
            marks += painter.red("F")
        else:
            marks += painter.yellow("s")
        visible += 1
    if result.problem:
        marks += painter.red("E")
        visible += 1
    var used = result.path.byte_length() + 1 + visible
    var pad = max(1, _width() - used - 6)
    print(result.path, " ", marks, " " * pad, tint, sep="", flush=True)


def _print_report(results: List[_FileResult], options: _Options, painter: _Painter, elapsed_ns: Int):
    var width = _width()
    var passed = 0
    var failed = 0
    var skipped = 0
    var errors = 0
    var deselected = 0
    for result in results:
        deselected += result.deselected
        passed += result.count(TestOutcome.passed)
        failed += result.count(TestOutcome.failed)
        skipped += result.count(TestOutcome.skipped)
        if result.problem:
            errors += 1

    if failed > 0:
        print()
        print(painter.red(_banner("FAILURES", "=", width)))
        for result in results:
            for record in result.records:
                if record.outcome != TestOutcome.failed:
                    continue
                print(painter.red(painter.bold(_banner(String(result.path, "::", record.name), "_", width))))
                print()
                print(record.error)
                if result.output:
                    print(_banner("Captured output (whole file)", "-", width))
                    print(result.output, end="" if result.output.endswith("\n") else "\n")
                print()

    if errors > 0:
        print()
        print(painter.red(_banner("ERRORS", "=", width)))
        for result in results:
            if not result.problem:
                continue
            print(painter.red(painter.bold(_banner(String("ERROR in ", result.path), "_", width))))
            print(result.problem)
            if result.output:
                print(_banner("Output", "-", width))
                print(result.output, end="" if result.output.endswith("\n") else "\n")
            print()

    if options.durations > 0:
        var timed = List[Tuple[Int, String]]()
        for result in results:
            for record in result.records:
                if record.outcome != TestOutcome.skipped:
                    timed.append((record.duration_ns, String(result.path, "::", record.name)))
        # Insertion sort, slowest first; there are only a few hundred tests.
        for i in range(1, len(timed)):
            var j = i
            while j > 0 and timed[j - 1][0] < timed[j][0]:
                timed.swap_elements(j - 1, j)
                j -= 1
        print()
        print(_banner(String("slowest ", options.durations, " durations"), "=", width))
        for i in range(min(options.durations, len(timed))):
            var seconds = _seconds(timed[i][0])
            print(seconds, " " * max(1, 9 - seconds.byte_length()), timed[i][1], sep="")

    if failed > 0 or errors > 0:
        print()
        print(_banner("short test summary info", "=", width))
        for result in results:
            for record in result.records:
                if record.outcome == TestOutcome.failed:
                    print(
                        painter.red("FAILED"),
                        String(" ", result.path, "::", record.name, " - ", _short_error(record.error)),
                        sep="",
                    )
            if result.problem:
                print(painter.red("ERROR"), String(" ", result.path, " - ", result.problem), sep="")

    # Each part as (text, ANSI color code); the banner is measured on the uncolored text.
    var parts = List[Tuple[String, Int]]()
    if failed > 0:
        parts.append((String(failed, " failed"), 31))
    if passed > 0:
        parts.append((String(passed, " passed"), 32))
    if skipped > 0:
        parts.append((String(skipped, " skipped"), 33))
    if deselected > 0:
        parts.append((String(deselected, " deselected"), 33))
    if errors > 0:
        parts.append((String(errors, " error" if errors == 1 else " errors"), 31))
    if len(parts) == 0:
        parts.append((String("no tests ran"), 33))

    var plain = String()
    var colored = String()
    for i in range(len(parts)):
        if i > 0:
            plain += ", "
            colored += ", "
        plain += parts[i][0]
        colored += painter.paint(parts[i][0], parts[i][1])
    var tail = String(" in ", _seconds(elapsed_ns))
    var fill = max(2, width - plain.byte_length() - tail.byte_length() - 2)
    var edge_code = 31 if failed > 0 or errors > 0 else 32
    var left = painter.paint("=" * (fill // 2), edge_code)
    var right = painter.paint("=" * (fill - fill // 2), edge_code)
    print(left, " ", colored, tail, " ", right, sep="")


# ===----------------------------------------------------------------------=== #
# Main loop
# ===----------------------------------------------------------------------=== #


struct _Running(Copyable):
    var pid: c_int
    var index: Int
    var start_ns: Int
    var report_path: String
    var log_path: String
    var timed_out: Bool
    """Killed for running past `--timeout`."""
    var cancelled: Bool
    """Killed because `-x` stopped the run."""

    def __init__(out self, pid: c_int, index: Int, start_ns: Int, report_path: String, log_path: String):
        self.pid = pid
        self.index = index
        self.start_ns = start_ns
        self.report_path = report_path
        self.log_path = log_path
        self.timed_out = False
        self.cancelled = False


def _command(options: _Options, target: _Target, report_path: String) -> List[String]:
    var args: List[String] = [options.mojo]
    for define in options.defines:
        args.append("-D")
        args.append(define)
    args.append("-I")
    args.append(".")
    args.append(target.path)
    args.append(REPORT_FLAG)
    args.append(report_path)
    if len(target.only) > 0:
        args.append("--only")
        args.extend(target.only.copy())
    return args^


def main() raises:
    var options = _parse_options()
    var painter = _Painter(options.color)
    var width = _width()
    var total = len(options.targets)

    print(painter.bold(_banner("test session starts", "=", width)))
    print(t"collected {total} file{'' if total == 1 else 's'}, running {min(options.jobs, max(total, 1))} at a time")
    print()
    if total == 0:
        print(painter.yellow(_banner("no test files found", "=", width)))
        exit(5)

    var environ = _environ()
    var scratch = tempfile.mkdtemp(prefix="prism-tests-")
    var results = List[_FileResult]()
    var running = List[_Running]()
    var next = 0
    var stopping = False
    var session_start = perf_counter_ns()
    var timeout_ns = options.timeout_s * 1_000_000_000

    while (next < total and not stopping) or len(running) > 0:
        while not stopping and next < total and len(running) < options.jobs:
            var report_path = os.path.join(scratch, String(next, ".report"))
            var log_path = os.path.join(scratch, String(next, ".log"))
            var args = _command(options, options.targets[next], report_path)
            var pid = _spawn(args, log_path, environ)
            running.append(_Running(pid, next, perf_counter_ns(), report_path, log_path))
            next += 1

        guard case .some(exit_info) = _wait_any() else:
            var now = perf_counter_ns()
            for ref child in running:
                if not child.timed_out and now - child.start_ns > timeout_ns:
                    child.timed_out = True
                    _ = external_call["kill", c_int](child.pid, _SIGKILL)
            sleep(0.02)
            continue

        var slot = -1
        for i in range(len(running)):
            if running[i].pid == exit_info.pid:
                slot = i
                break
        if slot < 0:
            continue
        var child = running.pop(slot)
        if stopping and child.cancelled:
            _remove(child.report_path)
            _remove(child.log_path)
            continue
        var target = options.targets[child.index].copy()
        var result = _collect_result(
            target,
            exit_info,
            child.timed_out,
            options.timeout_s,
            perf_counter_ns() - child.start_ns,
            child.report_path,
            child.log_path,
        )
        _print_progress(result, len(results) + 1, total, options, painter)
        if options.exit_first and result.failed() and not stopping:
            # Kill the files still running; they're collected above and left out of the report.
            stopping = True
            for ref other in running:
                other.cancelled = True
                _ = external_call["kill", c_int](other.pid, _SIGKILL)
        results.append(result^)

    var elapsed = perf_counter_ns() - session_start
    try:
        os.rmdir(scratch)
    except:
        pass

    if stopping:
        print(painter.red(String("stopping after the first failing file (-x); ", total - len(results), " not run")))

    _print_report(results, options, painter, elapsed)
    for result in results:
        if result.failed():
            exit(1)
