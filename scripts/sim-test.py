#!/usr/bin/env python3
"""Run the iOS simulator XCTest suite with a bounded post-summary watchdog.

``xcodebuild test`` can print the top-level ``Test Suite 'All tests'`` summary
and then keep running while still holding the build lock (observed with Xcode
27.2 betas). A run like that hangs CI and local shells until an external timeout
kills it, and the exit status stops telling you anything about the tests.

This runner keeps the exit status honest:

* the child starts in its own session, so it and everything it spawns can be
  signalled and swept as one process group;
* output is streamed live from a reader thread (optionally teed to ``--log``),
  so a stuck child can never deadlock against a full pipe;
* only top-level suite summaries (``All tests`` / ``Selected tests``) are
  parsed, and a header only counts when the ``Executed ...`` counts line is the
  *immediately following* line -- sub-suite or stale-headed counts never arm the
  watchdog;
* scanning continues after the first summary: a second top-level block or a new
  ``Test Suite ... started`` line restarts the post-summary grace, and failure
  markers (``** TEST FAILED **``, ``** BUILD FAILED **``, ``Testing failed:``)
  always fail the run;
* after the summary it waits ``--summary-grace`` for a natural exit, then
  escalates ``SIGINT`` -> ``SIGTERM`` -> ``SIGKILL`` against the process group,
  waits ``--sigint-grace`` / ``--sigterm-grace`` between steps, and finally
  sweeps any surviving grandchildren before draining the reader;
* it fails closed: exit 0 requires captured, fully passing counts, a non-zero
  ``passed`` count, and either a clean child exit or a child the watchdog itself
  ended. A positive child exit code is never masked as 0.

External ``SIGINT`` / ``SIGTERM`` / ``SIGHUP`` are recorded by an
async-signal-safe handler and handled entirely by the supervisor loop; the
resulting cancellation is published as ``128 + signal`` in the shell status, the
JSON ``exit_code`` and the final line alike.

Python 3 standard library only. ``--cmd`` runs an arbitrary command instead of
``xcodebuild``, which is how the unit tests drive it without Xcode.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time

ALL_TESTS = "All tests"
SELECTED_TESTS = "Selected tests"
TOP_LEVEL_SUITES = (ALL_TESTS, SELECTED_TESTS)
WATCHDOG_SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGKILL)
TERMINATION_CODES = tuple(-signum for signum in WATCHDOG_SIGNALS)

#: Supervisor poll interval. Signal handling, grace deadlines and group sweeps
#: all ride on this tick.
POLL_INTERVAL = 0.02

#: Bound on how long we wait for the reader thread after the child is gone.
READER_DRAIN_GRACE = 0.5

#: Bound on the process-group sweep that runs after the lead process is reaped.
GROUP_SWEEP_GRACE = 2.0

#: ``Test Suite 'All tests' passed at 2026-01-02 03:04:05.678.`` -- the final,
#: top-level suite summary emitted once every other suite has finished.
SUITE_HEADER_RE = re.compile(
    r"^Test Suite '(?P<suite>All tests|Selected tests)' (?P<status>passed|failed) at \S"
)

#: ``Test Suite 'MTLSListenerTests' started at 2026-01-02 03:04:05.000.``
SUITE_STARTED_RE = re.compile(r"^\s*Test Suite '(?P<suite>[^']*)' started at \S")

#: ``   Executed 181 tests, with 2 tests skipped and 0 failures (0 unexpected) in 12.3 (12.4) seconds``
SUMMARY_COUNT_RE = re.compile(
    r"^\s*Executed (?P<executed>\d+) tests?,\s*"
    r"with (?:(?P<skipped>\d+) tests? skipped and )?"
    r"(?P<failed>\d+) failures? \((?P<unexpected>\d+) unexpected\)"
)

#: ``Test Case '-[SidecarchyTests.AlphaTests testA]' skipped (0.001 seconds).``
SKIPPED_CASE_RE = re.compile(r"^\s*Test Case '.*' skipped \(")

#: Markers xcodebuild prints when the run itself failed, regardless of counts.
FAILURE_MARKERS = ("** TEST FAILED **", "** BUILD FAILED **", "Testing failed:")


class SuiteBlock:
    """One completed top-level ``All tests`` / ``Selected tests`` block."""

    __slots__ = ("suite", "status", "executed", "failed", "unexpected", "skipped", "summary_line")

    def __init__(self, suite, status, executed, failed, unexpected, skipped, summary_line):
        self.suite = suite
        self.status = status
        self.executed = executed
        self.failed = failed
        self.unexpected = unexpected
        self.skipped = skipped
        self.summary_line = summary_line

    @property
    def passed(self):
        return max(0, self.executed - self.failed - (self.skipped or 0))

    @property
    def ok(self):
        return (
            self.status == "passed"
            and self.executed > 0
            and self.failed == 0
            and self.unexpected == 0
            and self.passed > 0
        )


class SummaryParser:
    """Parse top-level suite summaries and failure markers from output lines.

    Fed by the reader thread, read (under a lock) by the supervisor. Rules:

    * a header is only honoured when the next line is its ``Executed ...``
      counts line -- anything else drops the pending header;
    * every completed block is recorded, so a second target or
      ``-test-iterations`` run is both counted and allowed its own grace;
    * ``generation`` increments whenever a new top-level block starts after a
      summary, which is the supervisor's cue to restart the grace deadline.
    """

    def __init__(self):
        self._lock = threading.Lock()
        self._blocks = []
        self._pending = None
        self._saw_failure_marker = False
        self._skipped_cases = 0
        self._generation = 0
        self._rejected_headers = 0
        self._open_run = False

    # -- reader side -----------------------------------------------------

    def feed(self, line):
        """Consume one line. Returns True when a top-level summary completed."""
        text = line.rstrip("\r\n")
        with self._lock:
            if any(marker in text for marker in FAILURE_MARKERS):
                self._saw_failure_marker = True
            if SKIPPED_CASE_RE.match(text):
                self._skipped_cases += 1

            if self._pending is not None:
                match = SUMMARY_COUNT_RE.match(text)
                if match is None:
                    # Strict adjacency: the counts line must follow immediately.
                    self._pending = None
                    self._rejected_headers += 1
                else:
                    self._complete(match)
                    return True

            header = SUITE_HEADER_RE.match(text)
            if header:
                if self._blocks:
                    self._generation += 1
                self._pending = (header.group("suite"), header.group("status"))
                return False

            started = SUITE_STARTED_RE.match(text)
            if started:
                # A suite is running: no summary of a *finished* run to act on.
                # A later `Test Suite 'X' started` also restarts the grace.
                if started.group("suite") in TOP_LEVEL_SUITES or self._blocks:
                    self._open_run = True
                if started.group("suite") not in TOP_LEVEL_SUITES and self._blocks:
                    self._generation += 1
            return False

    def _complete(self, match):
        suite, status = self._pending
        self._pending = None
        self._open_run = False
        skipped = match.group("skipped")
        self._blocks.append(
            SuiteBlock(
                suite=suite,
                status=status,
                executed=int(match.group("executed")),
                failed=int(match.group("failed")),
                unexpected=int(match.group("unexpected")),
                skipped=None if skipped is None else int(skipped),
                summary_line=match.string.strip(),
            )
        )

    # -- supervisor side -------------------------------------------------

    @property
    def summary_count(self):
        with self._lock:
            return len(self._blocks)

    @property
    def generation(self):
        with self._lock:
            return self._generation

    @property
    def saw_failure_marker(self):
        with self._lock:
            return self._saw_failure_marker

    @property
    def open_run(self):
        with self._lock:
            return self._open_run

    def verdict(self):
        with self._lock:
            blocks = list(self._blocks)
            marker = self._saw_failure_marker
            skipped_cases = self._skipped_cases
            rejected = self._rejected_headers
            open_run = self._open_run

        executed = sum(block.executed for block in blocks)
        failed = sum(block.failed for block in blocks)
        unexpected = sum(block.unexpected for block in blocks)

        explicit = [block.skipped for block in blocks if block.skipped is not None]
        if blocks and len(explicit) == len(blocks):
            skipped = sum(explicit)
        else:
            skipped = skipped_cases
        passed = max(0, executed - failed - skipped)

        ok = (
            not open_run
            and not marker
            and bool(blocks)
            and all(block.ok for block in blocks)
            and executed > 0
            and failed == 0
            and unexpected == 0
            and passed > 0
        )
        if open_run:
            # A suite started that never produced its summary: the run did not
            # finish, whatever the earlier blocks said.
            status = "incomplete"
        elif ok:
            status = "passed"
        elif blocks:
            status = "failed"
        else:
            status = "incomplete"
        return {
            "suite": blocks[-1].suite if blocks else ALL_TESTS,
            "status": status,
            "ok": ok,
            "executed": executed,
            "passed": passed,
            "failed": failed,
            "unexpected": unexpected,
            "skipped": skipped,
            "blocks": len(blocks),
            "rejected_headers": rejected,
            "saw_failure_marker": marker,
            "open_run": open_run,
            "summary_line": blocks[-1].summary_line if blocks else None,
        }


class LogSink:
    """Tee for the ``--log`` file. Records the first write error instead of raising."""

    def __init__(self, stream):
        self.stream = stream
        self.error = None
        self._lock = threading.Lock()

    def write(self, text):
        if self.error is not None:
            return
        try:
            with self._lock:
                stream = self.stream
                if stream is None:
                    return
                stream.write(text)
                stream.flush()
        except (OSError, ValueError) as error:
            self.error = error

    def close(self):
        # Clearing the stream under the lock makes a late write from a still
        # running reader thread a safe no-op instead of a race on a closed file.
        try:
            with self._lock:
                stream = self.stream
                self.stream = None
                if stream is None:
                    return
                stream.flush()
                stream.close()
        except (OSError, ValueError) as error:
            if self.error is None:
                self.error = error


class Cancellation:
    """Tracks external signals. Written only by the (async-signal-safe) handler.

    The handler appends to a list and nothing else: no output, no log writes, no
    locks. The supervisor polls :meth:`signum` and does all the real work.
    """

    def __init__(self):
        self.signals = []

    def signum(self):
        return self.signals[0] if self.signals else None


class Outcome:
    """Why the supervisor stopped, and what the shutdown did to the child."""

    def __init__(self):
        self.reason = "natural"
        self.cancelled = None
        self.signal_used = None
        self.raw_exit = None
        self.reader_timed_out = False


#: Tee target for the runner's own diagnostics (set while ``--log`` is open).
_LOG = None
_STDOUT_BROKEN = False


def _silence_stdout():
    """Point fd 1 at /dev/null after EPIPE.

    Python flushes stdout at interpreter shutdown; on a closed pipe that turns a
    successful run into exit code 120. Redirecting the fd keeps the shell status
    in agreement with the JSON.
    """
    global _STDOUT_BROKEN
    if _STDOUT_BROKEN:
        return
    _STDOUT_BROKEN = True
    try:
        sys.stdout.flush()
    except (OSError, ValueError):
        pass
    try:
        devnull = os.open(os.devnull, os.O_WRONLY)
        try:
            os.dup2(devnull, 1)
        finally:
            os.close(devnull)
    except OSError:
        pass


def say(message):
    line = "sim-test: %s\n" % message
    if not _STDOUT_BROKEN:
        try:
            sys.stdout.write(line)
            sys.stdout.flush()
        except (BrokenPipeError, ValueError, OSError):
            _silence_stdout()
    if _LOG is not None:
        _LOG.write(line)


def positive_int(text):
    try:
        value = int(text, 10)
    except ValueError:
        raise argparse.ArgumentTypeError("expected a positive integer, got %r" % text)
    if value <= 0:
        raise argparse.ArgumentTypeError("expected a positive integer, got %r" % text)
    return value


def grace_seconds(text):
    try:
        value = float(text)
    except ValueError:
        raise argparse.ArgumentTypeError("expected a finite number of seconds, got %r" % text)
    if not math.isfinite(value):
        raise argparse.ArgumentTypeError("expected a finite number of seconds, got %r" % text)
    if value < 0:
        raise argparse.ArgumentTypeError("expected a non-negative number of seconds, got %r" % text)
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
        type=grace_seconds,
        default=15.0,
        metavar="SEC",
        help="wait this long after a top-level summary for a natural exit before "
        "signalling; restarted when another top-level block starts "
        "(default: %(default)s)",
    )
    parser.add_argument(
        "--sigint-grace",
        type=grace_seconds,
        default=5.0,
        metavar="SEC",
        help="wait this long after SIGINT before escalating (default: %(default)s)",
    )
    parser.add_argument(
        "--sigterm-grace",
        type=grace_seconds,
        default=5.0,
        metavar="SEC",
        help="wait this long after SIGTERM before escalating to SIGKILL "
        "(default: %(default)s)",
    )
    parser.add_argument(
        "--summary-json",
        metavar="PATH",
        help="write the parsed run summary as JSON (atomically, with an "
        "'incomplete' placeholder published before the run starts)",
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


def wait_until(predicate, timeout):
    deadline = time.monotonic() + max(0.0, timeout)
    while True:
        if predicate():
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(POLL_INTERVAL)


def wait_for_exit(proc, grace):
    try:
        proc.wait(timeout=max(0.0, grace))
        return True
    except subprocess.TimeoutExpired:
        return False


def kill_group(pgid, signum):
    """Signal the whole child session. Returns False if it is already gone."""
    if pgid is None:
        return False
    try:
        os.killpg(pgid, signum)
        return True
    except ProcessLookupError:
        return False
    except OSError as error:
        # EPERM and friends: report, never swallow silently.
        say("warning: could not signal process group %d with %s: %s" % (pgid, signum, error))
        return False


def group_alive(pgid):
    if pgid is None:
        return False
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except OSError as error:
        say("warning: could not probe process group %d: %s" % (pgid, error))
        return True


def sweep_group(pgid, sigterm_grace):
    """Kill anything the lead process left behind in its session."""
    if not group_alive(pgid):
        return
    say("process group %d still has live members; terminating them" % pgid)
    kill_group(pgid, signal.SIGTERM)
    if wait_until(lambda: not group_alive(pgid), min(sigterm_grace, GROUP_SWEEP_GRACE)):
        return
    say("process group %d ignored SIGTERM; sending SIGKILL" % pgid)
    kill_group(pgid, signal.SIGKILL)
    if not wait_until(lambda: not group_alive(pgid), GROUP_SWEEP_GRACE):
        say("warning: process group %d still has live members" % pgid)


def terminate(proc, pgid, steps, record):
    """Escalate through ``steps`` until the child exits.

    Returns the name of the signal that ended it when ``record`` is true, so a
    cancellation sweep never reports itself as a watchdog intervention.
    """
    used = None
    for signum, grace in steps:
        if proc.poll() is not None:
            break
        name = signal.Signals(signum).name
        say("sending %s to process group %d" % (name, pgid))
        kill_group(pgid, signum)
        used = name
        if wait_for_exit(proc, grace):
            break
    if proc.poll() is None:
        say("warning: process %d survived SIGKILL" % proc.pid)
        try:
            proc.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            pass
    return used if record else None


def drain_reader(reader, proc, done, eof=None):
    """Finish the reader before the log is closed; never wait on a descendant.

    Returns True when the reader is still alive or stopped without reaching a
    genuine EOF, i.e. output may be unread and the run cannot be trusted. Never
    closes the pipe: a reader blocked behind a detached descendant holding
    stdout would either block here or be woken before EOF, and we cannot tell.
    """
    if reader is None:
        return False
    if not done[0]:
        reader.join(timeout=READER_DRAIN_GRACE)
    if reader.is_alive():
        return True
    return eof is not None and not eof.is_set()


def shutdown_steps(outcome, args):
    if outcome.reason == "crash":
        return [(signal.SIGKILL, GROUP_SWEEP_GRACE)], False
    # Cancellations and log failures end the run for reasons the tests did not
    # cause, so they must never look like a post-summary watchdog intervention.
    record = outcome.reason not in ("cancel", "log_error")
    if outcome.reason == "cancel":
        first = outcome.cancelled or signal.SIGTERM
        grace = min(max(args.sigterm_grace, 0.0), GROUP_SWEEP_GRACE)
        return [
            (first, grace),
            (signal.SIGTERM, grace),
            (signal.SIGKILL, GROUP_SWEEP_GRACE),
        ], record
    return [
        (signal.SIGINT, args.sigint_grace),
        (signal.SIGTERM, args.sigterm_grace),
        (signal.SIGKILL, GROUP_SWEEP_GRACE),
    ], record


def stream_output(proc, state, log, reader_done, reader_error, reader_eof=None):
    """Forward child output live while parsing it (reader thread)."""
    stream = proc.stdout
    mirror = True
    try:
        while True:
            try:
                line = stream.readline()
            except (OSError, ValueError, RuntimeError):
                break
            if not line:
                if reader_eof is not None:
                    reader_eof.set()  # genuine EOF, not an exception
                break

            if mirror:
                try:
                    sys.stdout.write(line)
                    sys.stdout.flush()
                except (BrokenPipeError, ValueError, OSError):
                    # Our stdout is gone; keep draining and parsing regardless.
                    mirror = False
                    _silence_stdout()

            if log is not None:
                log.write(line)

            if reader_error[0] is None:
                try:
                    state.feed(line)
                except Exception as error:  # pragma: no cover - defensive
                    reader_error[0] = error
    finally:
        try:
            stream.close()
        except (OSError, ValueError):
            pass
        reader_done[0] = True


def supervise(proc, pgid, state, outcome, cancellation, log, args):
    """Wait for a natural exit, the summary grace, a cancel, or a log error."""
    deadline = None
    generation = -1
    announced = 0
    disarmed = False

    while True:
        if proc.poll() is not None:
            outcome.reason = "natural"
            return

        signum = cancellation.signum()
        if signum is not None:
            outcome.reason = "cancel"
            outcome.cancelled = signum
            say("received %s; cancelling" % signal.Signals(signum).name)
            kill_group(pgid, signum)
            return

        if log is not None and log.error is not None:
            outcome.reason = "log_error"
            say("error: writing --log failed: %s" % log.error)
            return

        completed = state.summary_count
        if completed and state.open_run:
            # A later suite is still running: the captured summary does not
            # cover its output, so the watchdog must not fire while it runs.
            if not disarmed:
                disarmed = True
                say("a later test suite is still running; watchdog disarmed")
            deadline = None
            generation = -1
            time.sleep(POLL_INTERVAL)
            continue

        if completed:
            if disarmed:
                disarmed = False
                say(
                    "test suite finished; re-arming the %.2fs post-summary grace"
                    % args.summary_grace
                )
            current = state.generation
            if deadline is None or current != generation:
                if deadline is not None:
                    say(
                        "another top-level suite block started after the summary; "
                        "restarting the %.2fs post-summary grace" % args.summary_grace
                    )
                generation = current
                deadline = time.monotonic() + args.summary_grace
            if completed != announced:
                announced = completed
                verdict = state.verdict()
                say(
                    "captured top-level '%s' summary: executed %d, failed %d, "
                    "unexpected %d" % (
                        verdict["suite"], verdict["executed"], verdict["failed"],
                        verdict["unexpected"],
                    )
                )
            elif time.monotonic() >= deadline:
                outcome.reason = "watchdog"
                return

        time.sleep(POLL_INTERVAL)


def cleanup(proc, pgid, reader, outcome, args, reader_done, reader_eof):
    """Terminate whatever is left, reap the lead, sweep the group, drain."""
    if proc is None:
        return
    if proc.poll() is None:
        steps, record = shutdown_steps(outcome, args)
        outcome.signal_used = terminate(proc, pgid, steps, record)
    try:
        proc.wait()
    except subprocess.SubprocessError:
        pass
    outcome.raw_exit = proc.returncode
    sweep_group(pgid, args.sigterm_grace)
    if drain_reader(reader, proc, reader_done, reader_eof):
        say("error: the output reader did not finish; unread output may matter")
        outcome.reader_timed_out = True


def compute_exit_code(verdict, raw_exit, signal_used):
    if verdict["ok"]:
        if signal_used is not None:
            # The watchdog ended a stuck run. That is a success only when the
            # child was clean, or actually died from the signal we sent.
            if raw_exit == 0 or raw_exit in TERMINATION_CODES:
                return 0
            # It ignored the signal and failed on its own: never mask that.
            return raw_exit if raw_exit and raw_exit > 0 else 1
        if raw_exit == 0:
            return 0
        return raw_exit if raw_exit and raw_exit > 0 else 1
    if raw_exit is not None and raw_exit > 0:
        return raw_exit
    return 1


def final_line(verdict, outcome, cancelled, exit_code, log):
    parts = [
        "%s %s" % (verdict["suite"], verdict["status"]),
        "executed %d" % verdict["executed"],
        "passed %d" % verdict["passed"],
        "failed %d" % verdict["failed"],
        "unexpected %d" % verdict["unexpected"],
        "skipped %d" % verdict["skipped"],
    ]
    if cancelled is not None:
        parts.append("cancelled by %s" % cancelled)
    else:
        parts.append("watchdog %s" % (outcome.signal_used or "none"))
    parts.append("child exit %s" % ("unknown" if outcome.raw_exit is None else outcome.raw_exit))
    if log is not None and log.error is not None:
        parts.append("log error %s" % log.error)
    return "%s; exit %d" % (", ".join(parts), exit_code)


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


def base_payload(args, verdict=None, exit_code=1):
    verdict = verdict or {
        "suite": ALL_TESTS,
        "status": "incomplete",
        "executed": 0,
        "passed": 0,
        "failed": 0,
        "unexpected": 0,
        "skipped": 0,
        "summary_line": None,
    }
    return {
        "suite": verdict["suite"],
        "status": verdict["status"],
        "executed": verdict["executed"],
        "passed": verdict["passed"],
        "failed": verdict["failed"],
        "unexpected": verdict["unexpected"],
        "skipped": verdict["skipped"],
        "exit_code": exit_code,
        "raw_exit_code": -1,
        "terminated_after_summary": False,
        "signal_used": None,
        "cancelled_by_signal": None,
        "summary_line": verdict["summary_line"],
        "log_path": os.path.abspath(args.log) if args.log else None,
    }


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


def install_signal_handlers(cancellation):
    def handler(signum, _frame):
        # Async-signal-safe: record and nothing else. The supervisor forwards,
        # logs and reaps on its own thread.
        cancellation.signals.append(signum)

    previous = {}
    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        try:
            previous[signum] = signal.signal(signum, handler)
        except (ValueError, OSError):
            pass
    return previous


def main(argv=None):
    global _LOG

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

    # Publish the placeholder before touching --log: a stale "passed" must not
    # survive an early exit, including one caused by an unusable log path.
    if args.summary_json:
        try:
            atomic_write_json(args.summary_json, base_payload(args))
        except OSError as error:
            parser.error("cannot write --summary-json: %s" % error)

    log = None
    if args.log:
        try:
            log = LogSink(open_log(args.log))
        except OSError as error:
            parser.error("cannot open --log file: %s" % error)
        _LOG = log

    state = SummaryParser()
    outcome = Outcome()
    cancellation = Cancellation()
    reader_done = [False]
    reader_eof = threading.Event()
    reader_error = [None]
    proc = None
    pgid = None
    reader = None

    previous_handlers = install_signal_handlers(cancellation)

    shutdown_done = [False]

    def shutdown_once():
        if shutdown_done[0] or not (args.shutdown_sim and args.udid):
            return
        shutdown_done[0] = True
        shutdown_simulator(args.udid)

    try:
        exit_code = 1
        try:
            say("running: %s" % " ".join(command))
            if log is not None and log.error is not None:
                # Fail before spawning anything: a --log we cannot write means
                # the run is unverifiable, so do not start it.
                say("error: cannot write --log file: %s" % log.error)
                return 1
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
                return 127
            except OSError as error:
                say("error: could not start %s: %s" % (command[0], error))
                return 126

            pgid = proc.pid
            try:
                pgid = os.getpgid(proc.pid)
            except OSError:
                pass

            reader = threading.Thread(
                target=stream_output,
                args=(proc, state, log, reader_done, reader_error, reader_eof),
                name="sim-test-reader",
                daemon=True,
            )
            reader.start()

            try:
                supervise(proc, pgid, state, outcome, cancellation, log, args)
            except BaseException:
                outcome.reason = "crash"
                raise
            finally:
                cleanup(proc, pgid, reader, outcome, args, reader_done, reader_eof)

            # Shut the simulator down first, then consume any signal that
            # arrived while escalating or shrinking the run: an operator's
            # SIGTERM must win over the watchdog's own SIGINT.
            shutdown_once()
            signum = cancellation.signum()
            if signum is not None and outcome.cancelled is None:
                outcome.reason = "cancel"
                outcome.cancelled = signum
                outcome.signal_used = None
                say("received %s; reporting a cancelled run" % signal.Signals(signum).name)

            verdict = state.verdict()
            if outcome.reader_timed_out:
                verdict = dict(verdict, status="incomplete", ok=False)

            cancelled = (
                signal.Signals(outcome.cancelled).name
                if outcome.cancelled is not None
                else None
            )
            if cancelled is not None:
                exit_code = 128 + outcome.cancelled
            else:
                exit_code = compute_exit_code(verdict, outcome.raw_exit, outcome.signal_used)
                if log is not None and log.error is not None and exit_code == 0:
                    exit_code = 1
                if reader_error[0] is not None and exit_code == 0:
                    exit_code = 1

            payload = base_payload(args, verdict, exit_code)
            payload["raw_exit_code"] = (
                outcome.raw_exit if outcome.raw_exit is not None else -1
            )
            payload["terminated_after_summary"] = (
                outcome.signal_used is not None and cancelled is None
            )
            payload["signal_used"] = outcome.signal_used if cancelled is None else None
            payload["cancelled_by_signal"] = cancelled

            if args.summary_json:
                try:
                    atomic_write_json(args.summary_json, payload)
                except OSError as error:
                    say("error: could not write --summary-json: %s" % error)
                    exit_code = exit_code or 1

            # Shut the simulator down while the signal handlers are still
            # armed, then print the verdict so the final line is the last one.
            say(final_line(verdict, outcome, cancelled, exit_code, log))
            return exit_code
        finally:
            shutdown_once()
    finally:
        for signum, handler in previous_handlers.items():
            try:
                signal.signal(signum, handler)
            except (ValueError, OSError):
                pass
        if log is not None:
            log.close()
        _LOG = None


def open_log(path):
    return open(path, "w", encoding="utf-8")


if __name__ == "__main__":
    sys.exit(main())
