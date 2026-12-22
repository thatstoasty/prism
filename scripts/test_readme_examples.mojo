"""Compile-test the Mojo code blocks embedded in README.md.

Scans README.md for fenced ```mojo code blocks, writes each one to a temporary
`.mojo` file, and compiles it with `mojo build -I .`. A successful build means the
example type-checks against the current `prism` package; it is not run.

A block whose info string also contains `snippet` (```mojo snippet) is an excerpt
of a larger program, not a complete one, so it is skipped.

Run from the repository root:
    pixi run test_readme_examples

Exits with the number of blocks that failed to compile (0 = all passed).
"""

from std.os import remove, rmdir
from std.pathlib import Path
from std.subprocess import run
from std.sys import exit
from std.tempfile import mkdtemp
from std.time import perf_counter_ns


comptime README = "README.md"
"""The Markdown file to scan, relative to the repository root."""
comptime INCLUDE_PATH = "."
"""Passed to `mojo build -I` so `import prism` resolves to this checkout."""
comptime EXIT_MARKER = "__README_EXAMPLE_EXIT__="
"""Precedes the exit status that `_run` appends to a command's output."""


@fieldwise_init
struct CodeBlock(Copyable):
    """A fenced ```mojo block from the README."""

    var index: Int
    """1-based ordinal among the tested blocks."""
    var start_line: Int
    """1-based line number of the opening fence."""
    var code: String
    """The block's contents, without the fences."""


@fieldwise_init
struct BuildResult(Copyable):
    """The outcome of compiling one block."""

    var ok: Bool
    """Whether `mojo build` succeeded."""
    var output: String
    """The compiler's combined stdout and stderr."""
    var seconds: Float64
    """How long the build took."""


def _leading_backticks(line: StringSpan) -> Int:
    var n = 0
    for b in line.as_bytes():
        if b != Byte(ord("`")):
            break
        n += 1
    return n


def extract_mojo_blocks(markdown: String) -> List[CodeBlock]:
    """Returns the complete ```mojo blocks in `markdown`.

    A block ends at a fence with the same number of backticks and nothing after it,
    so fences of a different length inside a block don't close it.
    """
    var blocks = List[CodeBlock]()
    var lines = markdown.splitlines()
    var i = 0
    while i < len(lines):
        var stripped = lines[i].lstrip()
        var fence_len = _leading_backticks(stripped)
        if fence_len < 3:
            i += 1
            continue

        var fence = String("`") * fence_len
        var info = stripped[byte=fence_len:].strip()
        var words = info.split()
        var start_line = i + 1
        i += 1
        var body = List[String]()
        while i < len(lines):
            var candidate = lines[i].lstrip()
            if candidate.startswith(fence) and candidate[byte = fence.byte_length() :].strip() == "":
                break
            body.append(String(lines[i]))
            i += 1

        var is_snippet = False
        for w in range(1, len(words)):
            if words[w] == "snippet":
                is_snippet = True
        if len(words) > 0 and String(words[0]).lower() == "mojo" and not is_snippet:
            blocks.append(CodeBlock(len(blocks) + 1, start_line, "\n".join(body) + "\n"))
        i += 1
    return blocks^


def _run(command: String) raises -> Tuple[Int, String]:
    """Runs `command` in a shell, returning its exit status and combined stdout and stderr."""
    var output = run(command + " 2>&1; echo " + EXIT_MARKER + "$?")
    guard case .some(marker) = output.rfind(EXIT_MARKER) else:
        raise Error("could not read the exit status of: ", command)
    var status = Int(output[byte = marker + EXIT_MARKER.byte_length() :].strip())
    return (status, String(output[byte=:marker].strip()))


def compile_block(block: CodeBlock, work_dir: Path) raises -> BuildResult:
    """Writes `block` to `work_dir` and compiles it."""
    var name = String("readme_block_", "0" if block.index < 10 else "", block.index)
    var src = work_dir / (name + ".mojo")
    src.write_text(block.code)
    var binary = work_dir / (name + ".bin")

    var start = perf_counter_ns()
    var result = _run(String("mojo build -I ", INCLUDE_PATH, " '", src, "' -o '", binary, "'"))
    var seconds = Float64(perf_counter_ns() - start) / 1e9

    remove(src)
    if binary.exists():
        remove(binary)
    return BuildResult(result[0] == 0, result[1], seconds)


def _seconds(s: Float64) -> String:
    """Formats `s` like Python's `{s:6.2f}`."""
    var hundredths = Int(s * 100 + 0.5)
    var frac = hundredths % 100
    return _pad_left(String(hundredths // 100, ".", "0" if frac < 10 else "", frac), 6)


def _pad_left(s: String, width: Int) -> String:
    return String(" ") * max(width - s.byte_length(), 0) + s


def _pad_right(s: String, width: Int) -> String:
    return s + String(" ") * max(width - s.byte_length(), 0)


def _indent(text: String) -> String:
    var out = String()
    for line in text.splitlines():
        out.write("    ", line, "\n")
    return out


def main() raises:
    var readme = Path(README)
    if not readme.exists():
        print("error: README not found:", readme, "(run this from the repository root)")
        exit(2)

    var blocks = extract_mojo_blocks(readme.read_text())
    if len(blocks) == 0:
        print("No `mojo` code blocks found in", readme)
        return
    print(t"Testing {len(blocks)} `mojo` block(s) from {readme}\n")

    var work_dir = Path(mkdtemp(prefix="prism_readme_"))
    var results = List[BuildResult]()
    for block in blocks:
        var result = compile_block(block, work_dir)
        var status = "PASS" if result.ok else "FAIL"
        var location = String(README, ":", _pad_right(String(block.start_line), 4))
        print(t"[{status}] block #{_pad_left(String(block.index), 2)}  ({location})  {_seconds(result.seconds)}s")
        results.append(result^)
    rmdir(work_dir)

    var failed = 0
    for result in results:
        if not result.ok:
            failed += 1
    print("\n" + String("=") * 60)
    print(t"Results: {len(results) - failed}/{len(results)} passed, {failed} failed")
    for i in range(len(results)):
        if not results[i].ok:
            print(t"\n--- FAILED: block #{blocks[i].index} ({README}:{blocks[i].start_line}) ---")
            print(_indent(results[i].output if results[i].output else "(no compiler output)"), end="")

    exit(failed)
