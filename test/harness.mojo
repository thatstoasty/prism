"""Glue between the test files and `scripts/run_tests.mojo`.

Each test file's `main` hands its suite to `run_suite`:

```mojo
from harness import run_suite

def main() raises:
    run_suite(TestSuite.discover_tests[__functions_in_module()]())
```

Run directly (`mojo -I . test/test_x.mojo`), the suite runs as it always has. When the runner starts
the file, it passes `--report <path>` as the first arguments; `run_suite` then runs the tests with
`TestSuite.generate_report`, writes one record per test to that path, and prints nothing. Any
`--only`/`--skip` arguments after it go to the suite as usual.

The report is plain text so that both sides can read it without a JSON library:

```
slight-test-report 1
<name>\t<pass|fail|skip>\t<duration_ns>\t<error, escaped>
```

The error field is empty unless the test failed; `\\`, tab and newline in it are escaped as `\\\\`,
`\\t` and `\\n`.
"""

from std.sys import get_defined_string
from std.testing import TestSuite
from std.testing.suite import TestResult, TestSuiteReport


comptime TEST_ENDPOINT = get_defined_string["TEST_ENDPOINT", "https://httpbingo.org"]()
"""The base URL of the httpbin service the tests talk to, with no trailing slash.

Set it with `-D TEST_ENDPOINT=<url>` (for the runner: `pixi run tests -D ASSERT=all -D TEST_ENDPOINT=<url>`)
to point the tests at a local httpbin, such as the go-httpbin service in CI. Defaults to `https://httpbingo.org`.
Tests that exercise TLS itself keep using `https://httpbingo.org` whatever this is set to.
"""


def endpoint_host() -> String:
    """Returns the host of `TEST_ENDPOINT`, without its scheme or port.

    Use it where a test needs the bare host, such as a cookie's domain or a proxy bypass list.

    Returns:
        The host, for example `localhost` for `http://localhost:8080`.
    """
    var parts = String(TEST_ENDPOINT).split("://")
    return String(String(parts[len(parts) - 1]).split(":")[0])


comptime REPORT_FLAG = "--report"
"""The argument that tells `run_suite` where to write the report."""
comptime REPORT_HEADER = "slight-test-report 1"
"""The first line of every report, which names its format version."""


@fieldwise_init
struct TestOutcome(Copyable, Equatable, ImplicitlyCopyable, Writable):
    """What happened to one test."""

    var _value: Int

    comptime passed = Self(0)
    """The test passed."""
    comptime failed = Self(1)
    """The test raised."""
    comptime skipped = Self(2)
    """The test was skipped with `--skip`, `--only` or `TestSuite.skip`."""

    def __eq__(self, other: Self) -> Bool:
        """Compares two outcomes.

        Args:
            other: The outcome to compare with.

        Returns:
            True if both are the same outcome.
        """
        return self._value == other._value

    def write_to(self, mut writer: Some[Writer]):
        """Writes the outcome as it appears in a report: `pass`, `fail` or `skip`.

        Args:
            writer: The writer to write to.
        """
        if self == Self.passed:
            writer.write("pass")
        elif self == Self.failed:
            writer.write("fail")
        else:
            writer.write("skip")

    @staticmethod
    def parse(text: StringSpan) raises -> Self:
        """Reads an outcome written by `write_to`.

        Args:
            text: `pass`, `fail` or `skip`.

        Returns:
            The outcome.

        Raises:
            Error: If `text` is none of those.
        """
        if text == "pass":
            return Self.passed
        if text == "fail":
            return Self.failed
        if text == "skip":
            return Self.skipped
        raise Error(t"unknown test outcome: {text}")


@fieldwise_init
struct TestRecord(Copyable, Writable):
    """One line of a report: a test's name, outcome, time and error message."""

    var name: String
    """The test function's name."""
    var outcome: TestOutcome
    """Whether it passed, failed or was skipped."""
    var duration_ns: Int
    """How long it ran, in nanoseconds; 0 when skipped."""
    var error: String
    """The error it raised, or empty."""

    def write_to(self, mut writer: Some[Writer]):
        """Writes the record as one report line, without the newline.

        Args:
            writer: The writer to write to.
        """
        writer.write(self.name, "\t", self.outcome, "\t", self.duration_ns, "\t", _escape(self.error))

    @staticmethod
    def parse(line: StringSpan) raises -> Self:
        """Reads a line written by `write_to`.

        Args:
            line: The report line, without its newline.

        Returns:
            The record.

        Raises:
            Error: If the line doesn't have four tab-separated fields.
        """
        var fields = line.split("\t", maxsplit=3)
        if len(fields) != 4:
            raise Error(t"malformed report line: {line}")
        return Self(
            name=String(fields[0]),
            outcome=TestOutcome.parse(fields[1]),
            duration_ns=Int(fields[2]),
            error=_unescape(fields[3]),
        )


def read_report(text: StringSpan) raises -> List[TestRecord]:
    """Parses a whole report.

    Args:
        text: The report file's contents.

    Returns:
        One record per test, in the order the suite ran them.

    Raises:
        Error: If the header is missing or a line is malformed.
    """
    var lines = text.splitlines()
    if len(lines) == 0 or lines[0] != REPORT_HEADER:
        raise Error("not a test report (missing header)")
    var records = List[TestRecord](capacity=len(lines) - 1)
    for i in range(1, len(lines)):
        if lines[i]:
            records.append(TestRecord.parse(lines[i]))
    return records^


def _to_record(report: TestSuiteReport) -> List[TestRecord]:
    var records = List[TestRecord](capacity=len(report.reports))
    for r in report.reports:
        var outcome: TestOutcome
        if r.result == TestResult.pass:
            outcome = TestOutcome.passed
        elif r.result == TestResult.fail:
            outcome = TestOutcome.failed
        else:
            outcome = TestOutcome.skipped
        var error = String(r.error.value()) if r.error else String()
        records.append(TestRecord(name=r.name, outcome=outcome, duration_ns=r.duration_ns, error=error^))
    return records^


def run_suite(var suite: TestSuite) raises:
    """Runs a test file's suite, writing a report instead of printing when the runner asks for one.

    Args:
        suite: The suite from `TestSuite.discover_tests`.

    Raises:
        Error: Without `--report`, whatever `TestSuite.run` raises, including when a test fails.
            With it, only an argument error or a failure to write the report; failing tests are in
            the report.
    """
    if len(suite.cli_args) < 3 or suite.cli_args[1] != REPORT_FLAG:
        suite^.run()
        return

    var path = String(suite.cli_args[2])
    # Leave the program name and whatever follows the report path for the suite's own parsing.
    var rest = List[StaticString](capacity=len(suite.cli_args) - 2)
    rest.append(suite.cli_args[0])
    for i in range(3, len(suite.cli_args)):
        rest.append(suite.cli_args[i])
    suite.cli_args = rest^

    var report: TestSuiteReport
    try:
        report = suite.generate_report()
    except e:
        suite^.abandon()
        raise e^
    suite^.abandon()

    var out = String(REPORT_HEADER, "\n")
    for record in _to_record(report):
        out.write(record, "\n")
    with open(path, "w") as f:
        f.write(out)


def _escape(text: StringSpan) -> String:
    var out = String(capacity_bytes=text.byte_length())
    for cp in text.codepoint_slices():
        if cp == "\\":
            out += "\\\\"
        elif cp == "\n":
            out += "\\n"
        elif cp == "\t":
            out += "\\t"
        else:
            out += cp
    return out^


def _unescape(text: StringSpan) -> String:
    var out = String(capacity_bytes=text.byte_length())
    var escaped = False
    for cp in text.codepoint_slices():
        if escaped:
            if cp == "n":
                out += "\n"
            elif cp == "t":
                out += "\t"
            else:
                out += cp
            escaped = False
        elif cp == "\\":
            escaped = True
        else:
            out += cp
    return out^
