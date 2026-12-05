#!/usr/bin/env python3
"""Run the iOS simulator XCTest suite with a bounded post-summary watchdog.

``xcodebuild test`` can print the top-level ``Test Suite 'All tests'`` summary
and then never exit (observed with Xcode 27.2 betas). A run like that hangs CI
and local shells until an external timeout kills it, and the exit status no
longer tells you anything about the tests.

This runner keeps the exit status honest:

* the child is started in its own session, output is streamed live (and
  optionally teed to a log), so a stuck child can be signalled safely;
* only the top-level ``All tests`` summary is parsed -- sub-suite summaries such
  as ``Test Suite 'SomeTests' passed`` never arm the watchdog;
* after the summary it waits ``--summary-grace`` for a natural exit, then
  escalates ``SIGINT`` -> ``SIGTERM`` -> ``SIGKILL`` against the child's process
  group, waiting ``--sigint-grace`` / ``--sigterm-grace`` between steps;
* an optional atomic JSON summary is written, and the target simulator can be
  shut down on the way out (even on failure or signal);
* it fails closed: exit 0 requires a captured, fully passing summary (plus a
  clean child exit, unless the watchdog -- not the tests -- ended the run).

Python 3 standard library only. Requires no Xcode when ``--cmd`` is used, which
is how the unit tests drive it.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import threading

ALL_TESTS = "All tests"

#: ``Test Suite 'All tests' passed at 2026-01-02 03:04:05.678.`` -- the final,
#: top-level suite summary emitted after every other suite has finished.
SUITE_HEADER_RE = re.compile(
    r"^Test Suite '(?P<suite>All tests)' (?P<status>passed|failed) at \S"
)

#: ``   Executed 181 tests, with 2 tests skipped and 0 failures (0 unexpected) in 12.3 (12.4) seconds``
SUMMARY_COUNT_RE = re.compile(
    r"^\s*Executed (?P<executed>\d+) tests?,\s*"
    r"with (?:(?P<skipped>\d+) tests? skipped and )?"
    r"(?P<failed>\d+) failures? \((?P<unexpected>\d+) unexpected\)"
)

#: Individual skipped test cases, counted only inside the ``All tests`` block so
#: that a stray skip line elsewhere can never pollute the top-level counts.
SKIPPED_CASE_RE = re.compile(r"^\s*Test Case '.*' skipped \(")


class SummaryParser:
    """Parse the top-level ``All tests`` summary out of streamed output lines.

    ``feed`` is called from the reader thread and returns ``True`` exactly once:
    when the matching ``Executed ...`` counts line for the ``All tests`` suite
    has been seen, which is the point at which the watchdog may be armed.
    """

    def __init__(self) -> None:
        self.in_all_tests = False
        self.armed = False
        self.suite_status = None
        self.executed = 0
        self.failed = 0
        self.unexpected = 0
        self.skipped = 0
        self.skipped_cases = 0
        self.summary_line = None

    def feed(self, line: str) -> bool:
        if self.armed:
            return False
        text = line.rstrip("\r\n")

        header = SUITE_HEADER_RE.match(text)
        if header:
            self.in_all_tests = True
            self.suite_status = header.group("status")
            self.skipped_cases = 0
            return False

        if not self.in_all_tests:
            return False

        # Guard against a nested/duplicated suite header appearing between the
        # top-level header and its counts line: those counts belong to a
        # sub-suite, so keep waiting for the real ``All tests`` totals.
        if text.lstrip().startswith("Test Suite '"):
            self.in_all_tests = False
            self.suite_status = None
            self.skipped_cases = 0
            return False

        if SKIPPED_CASE_RE.match(text):
            self.skipped_cases += 1
            return False

        match = SUMMARY_COUNT_RE.match(text)
        if not match:
            return False

        self.executed = int(match.group("executed"))
        self.failed = int(match.group("failed"))
        self.unexpected = int(match.group("unexpected"))
        if match.group("skipped") is None:
            self.skipped = self.skipped_cases
        else:
            self.skipped = int(match.group("skipped"))
        self.summary_line = text.strip()
        self.in_all_tests = False
        self.armed = True
        return True

    @property
    def passed(self) -> int:
        return max(0, self.executed - self.failed - self.skipped)

    @property
    def status(self) -> str:
        if not self.armed:
            return "incomplete"
        if (
            self.suite_status == "passed"
            and self.executed > 0
            and self.failed == 0
            and self.unexpected == 0
        ):
            return "passed"
        return "failed"


def positive_int(text):
    try:
        value = int(text, 10)
    except ValueError:
        raise argparse.ArgumentTypeError("expected a positive integer, got %r" % text)
    if value <= 0:
        raise argparse.ArgumentTypeError("expected a positive integer, got %r" % text)
    return value


def non_negative_float(text):
    try:
        value = float(text)
    except ValueError:
        raise argparse.ArgumentTypeError("expected a number of seconds, got %r" % text)
    if value < 0:
        raise argparse.ArgumentTypeError("expected a number of seconds, got %r" % text)
    return value


def build_parser():
    parser = argparse.ArgumentParser(
        prog="sim-test.py",
        description=(
            "Run the iOS simulator XCTest suite and bound the known "
            "post-summary xcodebuild hang."
        ),
        epilog=(
            "Any arguments after a bare '--' are appended to the xcodebuild "
            "command line."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    target = parser.add_mutually_exclusive_group()
    target.add_argument(
        "--udid",
        metavar="UDID",
        help="simulator UDID to test on (required unless --destination or --cmd)",
    )
    target.add_argument(
        "--destination",
        metavar="DEST",
        help="full xcodebuild -destination string, e.g. "
        "'platform=iOS Simulator,name=iPad Pro 11-inch (M4)'",
    )
    parser.add_argument(
        "--project",
        default="Sidecarchy.xcodeproj",
        help="Xcode project path (default: %(default)s)",
    )
    parser.add_argument(
        "--scheme",
        default="Sidecarchy",
        help="scheme to test (default: %(default)s)",
    )
    parser.add_argument(
        "--jobs",
        type=positive_int,
        default=6,
        help="maximum concurrent build jobs (default: %(default)s)",
    )
    parser.add_argument(
        "--derived-data",
        metavar="PATH",
        help="pass -derivedDataPath PATH to xcodebuild",
    )
    parser.add_argument(
        "--code-sign-identity",
        metavar="ID",
        default="-",
        help="CODE_SIGN_IDENTITY for the build (default: '%(default)s', ad-hoc, "
        "so Keychain tests do not fail with -34018)",
    )
    parser.add_argument(
        "--summary-grace",
        type=non_negative_float,
        default=15.0,
        metavar="SEC",
        help="wait this long after the 'All tests' summary for a natural exit "
        "before signalling (default: %(default)s)",
    )
    parser.add_argument(
        "--sigint-grace",
        type=non_negative_float,
        default=5.0,
        metavar="SEC",
        help="wait this long after SIGINT before escalating (default: %(default)s)",
    )
    parser.add_argument(
        "--sigterm-grace",
        type=non_negative_float,
        default=5.0,
        metavar="SEC",
        help="wait this long after SIGTERM before escalating to SIGKILL "
        "(default: %(default)s)",
    )
    parser.add_argument(
        "--summary-json",
        metavar="PATH",
        help="write the parsed run summary as JSON (atomically)",
    )
    parser.add_argument(
        "--log",
        metavar="PATH",
        help="tee the full merged stdout/stderr of the child to PATH",
    )
    parser.add_argument(
        "--shutdown-sim",
        action="store_true",
        help="run 'xcrun simctl shutdown <UDID>' on the way out (needs --udid)",
    )
    parser.add_argument(
        "--cmd",
        nargs=argparse.REMAINDER,
        metavar=("PROG", "ARG"),
        help="run this command instead of xcodebuild (test hook); consumes the "
        "remaining arguments",
    )
    return parser


#: Optional tee for the runner's own diagnostics, so a ``--log`` file holds the
#: whole story (child output plus why the watchdog intervened).
_TEE = None


def say(message: str) -> None:
    line = "sim-test: %s\n" % message
    sys.stdout.write(line)
    sys.stdout.flush()
    if _TEE is not None:
        try:
            _TEE.write(line)
            _TEE.flush()
        except (OSError, ValueError):
            pass


def build_command(args, passthrough):
    if args.cmd:
        if passthrough:
            say("--cmd is set; ignoring arguments after '--'")
        return list(args.cmd)

    destination = args.destination
    if args.udid:
        destination = "platform=iOS Simulator,id=%s" % args.udid
    if not destination:
        raise SystemExit(
            "sim-test: error: --udid or --destination is required to select a "
            "simulator (refusing to guess a shared device)"
        )

    command = [
        "xcodebuild",
        "test",
        "-project",
        args.project,
        "-scheme",
        args.scheme,
        "-destination",
        destination,
        "-jobs",
        str(args.jobs),
        "CODE_SIGN_IDENTITY=%s" % args.code_sign_identity,
    ]
    if args.derived_data:
        command += ["-derivedDataPath", args.derived_data]
    return command + list(passthrough)


def stream_output(proc, parser, log_file, armed_event):
    """Forward child output live while parsing it. Runs in a reader thread."""
    stream = proc.stdout
    try:
        for line in stream:
            sys.stdout.write(line)
            sys.stdout.flush()
            if log_file is not None:
                log_file.write(line)
                log_file.flush()
            if parser.feed(line):
                armed_event.set()
    finally:
        try:
            stream.close()
        except Exception:
            pass


def wait_briefly(proc, armed_event, external):
    """Block until the child exits, the summary is armed, or we are signalled."""
    while True:
        if proc.poll() is not None:
            return
        if armed_event.is_set():
            return
        if external:
            return
        armed_event.wait(0.02)


def terminate(proc, pgid, summary_grace, sigint_grace, sigterm_grace, reason="post-summary"):
    """Bounded escalation. Returns the name of the signal that ended the child.

    Returns ``None`` when the child exited on its own before any signal.
    """
    grace_steps = (
        (signal.SIGINT, sigint_grace),
        (signal.SIGTERM, sigterm_grace),
    )
    alive = proc.poll() is None
    if alive:
        try:
            proc.wait(timeout=summary_grace)
            alive = False
        except subprocess.TimeoutExpired:
            pass
    if not alive:
        return None

    say(
        "child still running after the %s grace (%.2fs); starting bounded "
        "shutdown" % (reason, summary_grace)
    )
    for signum, grace in grace_steps:
        name = signal.Signals(signum).name
        alive = proc.poll() is None
        if not alive:
            break
        say("sending %s to process group %d" % (name, pgid))
        kill_group(pgid, signum)
        try:
            proc.wait(timeout=grace)
            return name
        except subprocess.TimeoutExpired:
            continue

    if proc.poll() is None:
        say("sending SIGKILL to process group %d" % pgid)
        kill_group(pgid, signal.SIGKILL)
        proc.wait()
        return "SIGKILL"
    return None


def kill_group(pgid, signum):
    try:
        os.killpg(pgid, signum)
    except ProcessLookupError:
        pass
    except OSError:
        # Fall back to the single process if the group is already gone.
        pass


def atomic_write_json(path, payload):
    directory = os.path.dirname(os.path.abspath(path)) or "."
    os.makedirs(directory, exist_ok=True)
    handle, temp_path = tempfile.mkstemp(prefix=".sim-test-", suffix=".json", dir=directory)
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as stream:
            json.dump(payload, stream, indent=2, sort_keys=False)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp_path, path)
    except BaseException:
        try:
            os.unlink(temp_path)
        except OSError:
            pass
        raise


def shutdown_simulator(udid):
    say("shutting down simulator %s" % udid)
    try:
        completed = subprocess.run(
            ["xcrun", "simctl", "shutdown", udid],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=120,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as error:
        say("simulator shutdown failed: %s" % error)
        return
    output = (completed.stdout or b"").decode("utf-8", "replace").strip()
    if completed.returncode == 0:
        return
    # xcodebuild often shuts the device down itself; simctl then reports the
    # device is already in the state we wanted, which is not a failure.
    if "current state: Shutdown" in output:
        say("simulator was already shut down")
        return
    if output:
        say("simulator shutdown returned %d: %s" % (completed.returncode, output))


def compute_exit_code(parser, raw_exit, signal_used):
    ok = (
        parser.status == "passed"
        and parser.executed > 0
        and parser.failed == 0
        and parser.unexpected == 0
    )
    if ok:
        if signal_used is not None:
            # The tests all ran and passed; the watchdog -- not the tests --
            # ended the stuck process, so this run succeeded.
            return 0
        if raw_exit == 0:
            return 0
        return raw_exit if raw_exit and raw_exit > 0 else 1
    if raw_exit is not None and raw_exit > 0:
        return raw_exit
    return 1


def final_line(parser, raw_exit, signal_used, exit_code):
    return (
        "All tests %s: executed %d, passed %d, failed %d, unexpected %d, "
        "skipped %d; watchdog %s; child exit %s; exit %d"
        % (
            parser.status,
            parser.executed,
            parser.passed,
            parser.failed,
            parser.unexpected,
            parser.skipped,
            signal_used or "none",
            "unknown" if raw_exit is None else raw_exit,
            exit_code,
        )
    )


def main(argv=None):
    global _TEE

    argv = list(sys.argv[1:] if argv is None else argv)

    # Everything after a bare '--' goes straight to xcodebuild.
    passthrough = []
    if "--" in argv:
        index = argv.index("--")
        passthrough = argv[index + 1 :]
        argv = argv[:index]

    parser = build_parser()
    args = parser.parse_args(argv)

    if not args.cmd and not (args.udid or args.destination):
        parser.error(
            "--udid or --destination is required (pass --cmd to run an "
            "arbitrary command instead)"
        )
    if args.shutdown_sim and not args.udid:
        parser.error("--shutdown-sim requires --udid")

    command = build_command(args, passthrough)

    log_file = None
    if args.log:
        try:
            log_file = open(args.log, "w", encoding="utf-8")
        except OSError as error:
            parser.error("cannot open --log file: %s" % error)
        _TEE = log_file

    state = SummaryParser()
    armed_event = threading.Event()
    external = []
    proc = None
    pgid = None
    reader = None

    def forward_signal(signum, _frame):
        external.append(signum)
        if pgid is not None:
            say("received %s; forwarding to process group %d" % (signal.Signals(signum).name, pgid))
            kill_group(pgid, signum)

    previous_handlers = {}
    for signum in (signal.SIGINT, signal.SIGTERM):
        try:
            previous_handlers[signum] = signal.signal(signum, forward_signal)
        except (ValueError, OSError):
            pass

    raw_exit = None
    signal_used = None
    code = 1
    try:
        try:
            say("running: %s" % " ".join(command))
            try:
                proc = subprocess.Popen(
                    command,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    stdin=subprocess.DEVNULL,
                    text=True,
                    bufsize=1,
                    errors="replace",
                    start_new_session=True,
                )
            except FileNotFoundError:
                say("error: command not found: %s" % command[0])
                code = 127
                proc = None
            except OSError as error:
                say("error: could not start %s: %s" % (command[0], error))
                code = 126
                proc = None

            if proc is not None:
                pgid = proc.pid
                try:
                    pgid = os.getpgid(proc.pid)
                except OSError:
                    pass

                reader = threading.Thread(
                    target=stream_output,
                    args=(proc, state, log_file, armed_event),
                    name="sim-test-reader",
                    daemon=True,
                )
                reader.start()

                wait_briefly(proc, armed_event, external)

                if external:
                    # Ctrl-C / SIGTERM handed to us: still bound the child, but
                    # do not pretend the suite finished.
                    signal_used = terminate(
                        proc, pgid, 0.0, args.sigint_grace, args.sigterm_grace, reason="interrupt"
                    )
                else:
                    signal_used = terminate(
                        proc,
                        pgid,
                        args.summary_grace,
                        args.sigint_grace,
                        args.sigterm_grace,
                    )

                try:
                    proc.wait()
                except subprocess.SubprocessError:
                    pass
                raw_exit = proc.returncode

                if reader is not None:
                    reader.join(timeout=30)
        finally:
            for signum, handler in previous_handlers.items():
                try:
                    signal.signal(signum, handler)
                except (ValueError, OSError):
                    pass
            if args.shutdown_sim and args.udid:
                shutdown_simulator(args.udid)

        if proc is not None:
            code = compute_exit_code(state, raw_exit, signal_used)

        payload = {
            "suite": ALL_TESTS,
            "status": state.status,
            "executed": state.executed,
            "passed": state.passed,
            "failed": state.failed,
            "unexpected": state.unexpected,
            "skipped": state.skipped,
            "exit_code": code,
            "raw_exit_code": raw_exit if raw_exit is not None else -1,
            "terminated_after_summary": signal_used is not None,
            "signal_used": signal_used,
            "summary_line": state.summary_line,
            "log_path": os.path.abspath(args.log) if args.log else None,
        }
        if args.summary_json:
            try:
                atomic_write_json(args.summary_json, payload)
            except OSError as error:
                say("error: could not write --summary-json: %s" % error)
                code = code or 1

        if proc is not None:
            say(final_line(state, raw_exit, signal_used, code))
        else:
            say("no child process was run; exit %d" % code)

        if external:
            # Preserve conventional "died from signal" status for callers.
            return 128 + external[0]
        return code
    finally:
        _TEE = None
        if log_file is not None:
            try:
                log_file.flush()
                log_file.close()
            except (OSError, ValueError):
                pass


if __name__ == "__main__":
    sys.exit(main())
