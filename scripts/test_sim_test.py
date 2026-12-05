#!/usr/bin/env python3
"""Unit tests for ``scripts/sim-test.py``.

Every behavioural test drives the real runner as a subprocess so the process
group, signal and reaping paths are exercised for real, while the child is a
tiny ``sys.executable -c`` stub passed through ``--cmd``: no Xcode, no
simulator, no builder lock.

Stubs report what they received through a receipt *file*, never through the
runner's combined output (which echoes the stub's own source), and they install
their signal handlers before printing anything.
"""

import contextlib
import importlib.util
import io
import json
import os
import signal
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
RUNNER = os.path.join(HERE, "sim-test.py")

PASSED_SUMMARY = (
    "Test Suite 'All tests' passed at 2026-01-02 03:04:05.678.\n"
    "\t Executed 181 tests, with 0 failures (0 unexpected) in 12.345 (12.456) seconds\n"
)
FAILED_SUMMARY = (
    "Test Suite 'All tests' failed at 2026-01-02 03:04:05.678.\n"
    "\t Executed 181 tests, with 2 failures (1 unexpected) in 12.345 (12.456) seconds\n"
)

JSON_KEYS = {
    "suite",
    "status",
    "executed",
    "passed",
    "failed",
    "unexpected",
    "skipped",
    "exit_code",
    "raw_exit_code",
    "terminated_after_summary",
    "signal_used",
    "cancelled_by_signal",
    "summary_line",
    "log_path",
}

#: Shared stub prologue: receipt helper, note-only handlers installed *before*
#: any summary is printed, and the shared summary constants.
PREAMBLE = """
import os, signal, sys, time

RECEIPT = sys.argv[1]

def note(text):
    with open(RECEIPT, "a", encoding="utf-8") as handle:
        handle.write(text + "\\n")

def emit(text):
    sys.stdout.write(text)
    sys.stdout.flush()

def _note_only(signum, frame):
    note("signal " + signal.Signals(signum).name)

for _name in ("SIGINT", "SIGTERM", "SIGHUP"):
    try:
        signal.signal(getattr(signal, _name), _note_only)
    except (ValueError, OSError, AttributeError):
        pass

PASSED = {passed!r}
FAILED = {failed!r}
""".format(passed=PASSED_SUMMARY, failed=FAILED_SUMMARY)


def stub(body):
    return PREAMBLE + textwrap.dedent(body)


# -- stubs ----------------------------------------------------------------

STUB_CLEAN_PASS = stub(
    """
    emit(PASSED)
    """
)

STUB_PASS_THEN_BAD_EXIT = stub(
    """
    emit(PASSED)
    raise SystemExit(3)
    """
)

STUB_HANG_IGNORES_SIGINT = stub(
    """
    def on_int(signum, frame):
        note("signal SIGINT")

    def on_term(signum, frame):
        note("signal SIGTERM")
        raise SystemExit(0)

    signal.signal(signal.SIGINT, on_int)
    signal.signal(signal.SIGTERM, on_term)
    emit(PASSED)
    time.sleep(30)
    """
)

STUB_HANG_EXITS_ON_SIGINT = stub(
    """
    def on_int(signum, frame):
        note("signal SIGINT")
        raise SystemExit(0)

    signal.signal(signal.SIGINT, on_int)
    emit(PASSED)
    time.sleep(30)
    """
)

STUB_HANG_ON_SIGKILL = stub(
    """
    signal.signal(signal.SIGINT, lambda signum, frame: note("signal SIGINT"))
    signal.signal(signal.SIGTERM, lambda signum, frame: note("signal SIGTERM"))
    emit(PASSED)
    time.sleep(30)
    """
)

STUB_FAILED_THEN_HANGS = stub(
    """
    def on_int(signum, frame):
        note("signal SIGINT")

    def on_term(signum, frame):
        note("signal SIGTERM")
        raise SystemExit(0)

    signal.signal(signal.SIGINT, on_int)
    signal.signal(signal.SIGTERM, on_term)
    emit(FAILED)
    time.sleep(30)
    """
)

STUB_PASS_IGNORES_SIGINT_EXITS_65 = stub(
    """
    def on_int(signum, frame):
        note("signal SIGINT")
        raise SystemExit(65)

    signal.signal(signal.SIGINT, on_int)
    emit(PASSED)
    time.sleep(30)
    """
)

STUB_PASS_THEN_FAILURE_MARKER = stub(
    """
    def on_int(signum, frame):
        note("signal SIGINT")

    def on_term(signum, frame):
        note("signal SIGTERM")
        raise SystemExit(0)

    signal.signal(signal.SIGINT, on_int)
    signal.signal(signal.SIGTERM, on_term)
    emit(PASSED)
    emit("Testing failed:\\n** TEST FAILED **\\n")
    time.sleep(30)
    """
)

STUB_TWO_BLOCKS = stub(
    """
    def on_int(signum, frame):
        note("signal SIGINT")

    def on_term(signum, frame):
        note("signal SIGTERM")
        raise SystemExit(0)

    signal.signal(signal.SIGINT, on_int)
    signal.signal(signal.SIGTERM, on_term)
    emit(PASSED)
    started = time.monotonic()
    while time.monotonic() - started < 1.2:
        pass
    emit(FAILED)
    # Stay alive long enough for the supervisor to observe the new block.
    finished = time.monotonic()
    while time.monotonic() - finished < 0.6:
        pass
    """
)

STUB_SUBSUITE_THEN_ALL_TESTS = stub(
    """
    emit(
        "Test Suite 'MTLSListenerTests' started at 2026-01-02 03:04:05.000.\\n"
        "Test Case '-[SidecarchyTests.MTLSListenerTests testLoopbackHandshake]' started.\\n"
        "Test Suite 'MTLSListenerTests' passed at 2026-01-02 03:04:05.100.\\n"
        "\\t Executed 14 tests, with 0 failures (0 unexpected) in 0.100 (0.120) seconds\\n"
    )
    time.sleep(0.4)
    emit(PASSED)
    """
)

STUB_NON_ADJACENT = stub(
    """
    emit("Test Suite 'All tests' passed at 2026-01-02 03:04:05.678.\\n")
    emit("worker running 3 of 8\\n")
    emit("\\t Executed 181 tests, with 0 failures (0 unexpected) in 12.3 (12.4) seconds\\n")
    """
)

STUB_EARLY_FAILURE = stub(
    """
    emit("error: No such scheme 'Sidecarchy'\\n")
    raise SystemExit(3)
    """
)

STUB_ZERO_TESTS = stub(
    """
    emit(
        "Test Suite 'All tests' passed at 2026-01-02 03:04:05.678.\\n"
        "\\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.000) seconds\\n"
    )
    """
)

STUB_ALL_SKIPPED = stub(
    """
    emit(
        "Test Suite 'All tests' passed at 2026-01-02 03:04:05.678.\\n"
        "\\t Executed 4 tests, with 4 tests skipped and 0 failures (0 unexpected) in 0.1 (0.1) seconds\\n"
    )
    """
)

STUB_GRANDCHILD = stub(
    """
    emit(PASSED)
    pid = os.fork()
    if pid == 0:
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        note("grandchild %d" % os.getpid())
        time.sleep(60)
        os._exit(0)
    note("leader %d" % os.getpid())
    sys.exit(0)
    """
)

STUB_CANCEL_EXITS_ON_SIGTERM = stub(
    """
    def on_term(signum, frame):
        note("signal SIGTERM")
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, on_term)
    emit(PASSED)
    note("ready")
    time.sleep(60)
    """
)

STUB_LOG_ERROR_HANG = stub(
    """
    note("pid %d" % os.getpid())
    emit(PASSED)
    time.sleep(60)
    """
)

STUB_PASS_THEN_QUIET = stub(
    """
    emit(PASSED)
    note("ready")
    time.sleep(60)
    """
)

STUB_SECOND_RUN_SELECTED = stub(
    """
    emit(PASSED)
    emit("Test Suite 'Selected tests' started at 2026-01-02 03:05:00.000.\\n")
    time.sleep(0.6)
    emit(
        "Test Suite 'Selected tests' failed at 2026-01-02 03:05:01.000.\\n"
        "\\t Executed 3 tests, with 1 failure (0 unexpected) in 0.1 (0.1) seconds\\n"
    )
    """
)

STUB_UNFINISHED_RUN = stub(
    """
    emit(PASSED)
    emit("Test Suite 'All tests' started at 2026-01-02 03:05:00.000.\\n")
    """
)

STUB_DETACHED_HOLDS_STDOUT = stub(
    """
    emit(
        "Test Suite 'All tests' passed at 2026-01-02 03:04:05.678.\\n"
        "\\t Executed 3 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\\n"
    )
    pid = os.fork()
    if pid == 0:
        os.setsid()  # escapes the runner's process group sweep
        time.sleep(5)
        os._exit(0)
    note("detached %d" % pid)
    note("leader %d" % os.getpid())
    sys.exit(0)
    """
)


class FailingWriter:
    """Stand-in for a log file that cannot be written (ENOSPC, EIO, ...)."""

    def __init__(self, allowed=0):
        self.allowed = allowed
        self.writes = 0

    def write(self, text):
        if self.writes >= self.allowed:
            raise OSError(28, "No space left on device")
        self.writes += 1

    def flush(self):
        pass

    def close(self):
        pass


def load_runner_module():
    spec = importlib.util.spec_from_file_location("sim_test_runner", RUNNER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def read_json(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def pid_state(pid):
    try:
        completed = subprocess.run(
            ["ps", "-o", "state=", "-p", str(pid)],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            check=False,
        )
    except OSError:
        return None
    return completed.stdout.strip() or None


def wait_pid_gone(pid, timeout=5.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        state = pid_state(pid)
        if not state or state.startswith("Z"):
            return True
        time.sleep(0.05)
    return False


class RunnerTestCase(unittest.TestCase):
    def setUp(self):
        self.tempdir = tempfile.TemporaryDirectory(prefix="sim-test-tests-")
        self.addCleanup(self.tempdir.cleanup)
        self.summary_path = os.path.join(self.tempdir.name, "summary.json")
        self.log_path = os.path.join(self.tempdir.name, "run.log")
        self.receipt = os.path.join(self.tempdir.name, "receipt.txt")

    # -- helpers ---------------------------------------------------------

    def runner_argv(self, args, stub_body=None, stub_args=()):
        argv = [sys.executable, RUNNER] + list(args)
        if stub_body is not None:
            argv += ["--cmd", sys.executable, "-c", stub_body] + list(stub_args)
        return argv

    def run_runner(self, args, stub_body=None, stub_args=(), timeout=90):
        return subprocess.run(
            self.runner_argv(args, stub_body, stub_args),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
        )

    def receipt_lines(self):
        if not os.path.exists(self.receipt):
            return []
        with open(self.receipt, encoding="utf-8") as handle:
            return [line.strip() for line in handle if line.strip()]

    def signals_seen(self):
        return [line.split()[-1] for line in self.receipt_lines() if line.startswith("signal ")]

    def receipt_pid(self, label):
        for line in self.receipt_lines():
            parts = line.split()
            if len(parts) == 2 and parts[0] == label:
                return int(parts[1])
        return None

    def read_summary(self):
        with open(self.summary_path, encoding="utf-8") as handle:
            return json.load(handle)

    def read_log(self):
        if not os.path.exists(self.log_path):
            return ""
        with open(self.log_path, encoding="utf-8") as handle:
            return handle.read()

    def last_line(self, text):
        lines = [line for line in text.splitlines() if line.strip()]
        return lines[-1] if lines else ""

    def standard_args(self, summary_grace="0.15"):
        return [
            "--summary-grace",
            summary_grace,
            "--sigint-grace",
            "0.15",
            "--sigterm-grace",
            "0.15",
            "--summary-json",
            self.summary_path,
        ]


class CleanRunTests(RunnerTestCase):
    def test_clean_pass_exits_zero_without_signals(self):
        completed = self.run_runner(self.standard_args(), STUB_CLEAN_PASS, [self.receipt])

        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["suite"], "All tests")
        self.assertEqual(summary["status"], "passed")
        self.assertEqual(summary["executed"], 181)
        self.assertEqual(summary["passed"], 181)
        self.assertEqual(summary["failed"], 0)
        self.assertEqual(summary["unexpected"], 0)
        self.assertEqual(summary["skipped"], 0)
        self.assertEqual(summary["exit_code"], 0)
        self.assertEqual(summary["raw_exit_code"], 0)
        self.assertFalse(summary["terminated_after_summary"])
        self.assertIsNone(summary["signal_used"])
        self.assertIsNone(summary["cancelled_by_signal"])
        self.assertIn("Executed 181 tests", summary["summary_line"])
        self.assertIsNone(summary["log_path"])
        self.assertEqual(self.signals_seen(), [])
        self.assertIn("watchdog none", self.last_line(completed.stdout))

    def test_passing_suite_with_nonzero_child_exit_fails_closed(self):
        completed = self.run_runner(self.standard_args(), STUB_PASS_THEN_BAD_EXIT, [self.receipt])

        self.assertEqual(completed.returncode, 3, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "passed")
        self.assertFalse(summary["terminated_after_summary"])
        self.assertEqual(summary["raw_exit_code"], 3)
        self.assertEqual(summary["exit_code"], 3)

    def test_ignored_sigint_then_child_exit_65_is_not_masked(self):
        completed = self.run_runner(
            self.standard_args(), STUB_PASS_IGNORES_SIGINT_EXITS_65, [self.receipt]
        )

        self.assertEqual(completed.returncode, 65, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "passed")
        self.assertEqual(summary["exit_code"], 65)
        self.assertEqual(summary["raw_exit_code"], 65)
        self.assertTrue(summary["terminated_after_summary"])
        self.assertEqual(summary["signal_used"], "SIGINT")
        self.assertIn("SIGINT", self.signals_seen())


class WatchdogTests(RunnerTestCase):
    def test_sigint_ignored_then_sigterm_ends_hung_run(self):
        args = self.standard_args() + ["--log", self.log_path]
        completed = self.run_runner(args, STUB_HANG_IGNORES_SIGINT, [self.receipt])

        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "passed")
        self.assertEqual(summary["executed"], 181)
        self.assertEqual(summary["failed"], 0)
        self.assertEqual(summary["exit_code"], 0)
        self.assertTrue(summary["terminated_after_summary"])
        self.assertEqual(summary["signal_used"], "SIGTERM")
        self.assertEqual(summary["log_path"], os.path.abspath(self.log_path))
        self.assertEqual(self.signals_seen(), ["SIGINT", "SIGTERM"])

        log = self.read_log()
        self.assertIn("Executed 181 tests", log)
        self.assertLess(
            log.index("sending SIGINT to process group"),
            log.index("sending SIGTERM to process group"),
        )
        self.assertIn("watchdog SIGTERM", self.last_line(completed.stdout))

    def test_sigint_alone_ends_hung_run(self):
        completed = self.run_runner(
            self.standard_args(), STUB_HANG_EXITS_ON_SIGINT, [self.receipt]
        )

        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertTrue(summary["terminated_after_summary"])
        self.assertEqual(summary["signal_used"], "SIGINT")
        self.assertEqual(summary["exit_code"], 0)
        self.assertEqual(self.signals_seen(), ["SIGINT"])

    def test_sigkill_escalation_when_both_signals_ignored(self):
        started = time.monotonic()
        completed = self.run_runner(self.standard_args(), STUB_HANG_ON_SIGKILL, [self.receipt])
        elapsed = time.monotonic() - started

        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "passed")
        self.assertEqual(summary["signal_used"], "SIGKILL")
        self.assertEqual(summary["raw_exit_code"], -9)
        self.assertEqual(summary["exit_code"], 0)
        self.assertEqual(self.signals_seen(), ["SIGINT", "SIGTERM"])
        self.assertLess(elapsed, 15, "SIGKILL escalation must stay bounded")

    def test_hang_after_failed_summary_still_fails(self):
        completed = self.run_runner(self.standard_args(), STUB_FAILED_THEN_HANGS, [self.receipt])

        self.assertEqual(completed.returncode, 1, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "failed")
        self.assertEqual(summary["executed"], 181)
        self.assertEqual(summary["failed"], 2)
        self.assertEqual(summary["unexpected"], 1)
        self.assertEqual(summary["passed"], 179)
        self.assertTrue(summary["terminated_after_summary"])
        self.assertEqual(summary["signal_used"], "SIGTERM")
        self.assertEqual(summary["exit_code"], 1)

    def test_subsuite_summary_never_arms_the_watchdog(self):
        started = time.monotonic()
        completed = self.run_runner(
            self.standard_args(), STUB_SUBSUITE_THEN_ALL_TESTS, [self.receipt]
        )
        elapsed = time.monotonic() - started

        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "passed")
        self.assertEqual(summary["executed"], 181)
        self.assertFalse(summary["terminated_after_summary"])
        self.assertIsNone(summary["signal_used"])
        self.assertEqual(self.signals_seen(), [])
        self.assertGreaterEqual(elapsed, 0.3)

    def kill_pid(self, pid):
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
        wait_pid_gone(pid, timeout=5)

    def test_detached_descendant_holding_stdout_fails_closed_fast(self):
        started = time.monotonic()
        completed = self.run_runner(
            self.standard_args(), STUB_DETACHED_HOLDS_STDOUT, [self.receipt], timeout=30
        )
        elapsed = time.monotonic() - started

        detached = self.receipt_pid("detached")
        self.assertIsNotNone(detached, "the detached helper never started")
        self.addCleanup(self.kill_pid, detached)

        self.assertNotEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "incomplete")
        self.assertNotEqual(summary["exit_code"], 0)
        self.assertLess(elapsed, 3, "a detached descendant must not stall the run")
        self.assertIn("reader did not finish", completed.stdout)

    def test_grandchild_survivor_is_killed_and_nothing_outlives_the_run(self):
        started = time.monotonic()
        completed = self.run_runner(self.standard_args(), STUB_GRANDCHILD, [self.receipt])
        elapsed = time.monotonic() - started

        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertFalse(summary["terminated_after_summary"])
        self.assertLess(elapsed, 5, "a surviving grandchild must not stall the run")

        leader = self.receipt_pid("leader")
        grandchild = self.receipt_pid("grandchild")
        self.assertIsNotNone(leader)
        self.assertIsNotNone(grandchild)
        self.assertTrue(wait_pid_gone(leader), "leader process was not reaped")
        self.assertTrue(wait_pid_gone(grandchild), "grandchild survived the group sweep")


class SummaryScanningTests(RunnerTestCase):
    def test_failure_marker_after_passing_summary_fails_the_run(self):
        completed = self.run_runner(
            self.standard_args(), STUB_PASS_THEN_FAILURE_MARKER, [self.receipt]
        )

        self.assertNotEqual(completed.returncode, 0)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "failed")
        self.assertEqual(summary["failed"], 0)
        self.assertEqual(summary["exit_code"], completed.returncode)

    def test_second_failing_block_fails_the_run(self):
        args = self.standard_args(summary_grace="2.5")
        completed = self.run_runner(args, STUB_TWO_BLOCKS, [self.receipt])

        self.assertEqual(completed.returncode, 1, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "failed")
        self.assertEqual(summary["failed"], 2)
        self.assertEqual(summary["unexpected"], 1)
        self.assertEqual(summary["executed"], 362)
        self.assertEqual(summary["exit_code"], 1)
        self.assertFalse(summary["terminated_after_summary"])
        self.assertIn("restarting the 2.50s post-summary grace", completed.stdout)

    def test_open_second_run_is_not_killed_before_its_summary(self):
        started = time.monotonic()
        completed = self.run_runner(self.standard_args(), STUB_SECOND_RUN_SELECTED, [self.receipt])
        elapsed = time.monotonic() - started

        # The second suite sleeps well past the 0.2s grace; only a disarmed
        # watchdog lets it reach its failing summary.
        self.assertEqual(completed.returncode, 1, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "failed")
        self.assertEqual(summary["executed"], 184)
        self.assertEqual(summary["failed"], 1)
        self.assertFalse(summary["terminated_after_summary"])
        self.assertIn("watchdog disarmed", completed.stdout)
        self.assertGreaterEqual(elapsed, 0.6)

    def test_run_started_but_never_summarised_fails_closed(self):
        completed = self.run_runner(self.standard_args(), STUB_UNFINISHED_RUN, [self.receipt])

        self.assertNotEqual(completed.returncode, 0)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "incomplete")
        self.assertNotEqual(summary["exit_code"], 0)
        self.assertEqual(self.signals_seen(), [])

    def test_non_adjacent_counts_line_is_rejected(self):
        completed = self.run_runner(self.standard_args(), STUB_NON_ADJACENT, [self.receipt])

        self.assertNotEqual(completed.returncode, 0)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "incomplete")
        self.assertEqual(summary["executed"], 0)
        self.assertIsNone(summary["summary_line"])
        self.assertNotEqual(summary["exit_code"], 0)


class CancellationTests(RunnerTestCase):
    def test_external_sigterm_publishes_143_everywhere(self):
        args = [
            "--summary-grace",
            "20",
            "--sigint-grace",
            "0.5",
            "--sigterm-grace",
            "0.5",
            "--summary-json",
            self.summary_path,
        ]
        process = subprocess.Popen(
            self.runner_argv(args, STUB_CANCEL_EXITS_ON_SIGTERM, [self.receipt]),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        try:
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline and "ready" not in self.receipt_lines():
                time.sleep(0.02)
            self.assertIn("ready", self.receipt_lines(), "stub never reached the hang")
            process.send_signal(signal.SIGTERM)
            output, _ = process.communicate(timeout=60)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()

        self.assertEqual(process.returncode, 143, output)
        summary = self.read_summary()
        self.assertEqual(summary["exit_code"], 143)
        self.assertEqual(summary["cancelled_by_signal"], "SIGTERM")
        self.assertFalse(summary["terminated_after_summary"])
        self.assertIsNone(summary["signal_used"])
        self.assertIn("cancelled by SIGTERM", self.last_line(output))
        self.assertTrue(self.last_line(output).endswith("exit 143"), self.last_line(output))
        self.assertIn("SIGTERM", self.signals_seen())


    def test_external_sigterm_after_the_watchdog_sigint_wins(self):
        args = [
            "--summary-grace",
            "0.2",
            "--sigint-grace",
            "20",
            "--sigterm-grace",
            "0.5",
            "--summary-json",
            self.summary_path,
        ]
        process = subprocess.Popen(
            self.runner_argv(args, STUB_HANG_IGNORES_SIGINT, [self.receipt]),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        try:
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline and "SIGINT" not in self.signals_seen():
                time.sleep(0.02)
            self.assertIn("SIGINT", self.signals_seen(), "the watchdog never fired")
            process.send_signal(signal.SIGTERM)
            output, _ = process.communicate(timeout=60)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()

        self.assertEqual(process.returncode, 143, output)
        summary = self.read_summary()
        self.assertEqual(summary["exit_code"], 143)
        self.assertEqual(summary["cancelled_by_signal"], "SIGTERM")
        self.assertFalse(summary["terminated_after_summary"])
        self.assertIsNone(summary["signal_used"])
        self.assertTrue(self.last_line(output).endswith("exit 143"), self.last_line(output))


class FailureTests(RunnerTestCase):
    def test_early_failure_without_summary_is_incomplete(self):
        completed = self.run_runner(self.standard_args(), STUB_EARLY_FAILURE, [self.receipt])

        self.assertEqual(completed.returncode, 3, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "incomplete")
        self.assertEqual(summary["executed"], 0)
        self.assertIsNone(summary["summary_line"])
        self.assertEqual(summary["exit_code"], 3)

    def test_zero_executed_tests_fails_closed(self):
        completed = self.run_runner(self.standard_args(), STUB_ZERO_TESTS, [self.receipt])

        self.assertNotEqual(completed.returncode, 0)
        summary = self.read_summary()
        self.assertEqual(summary["executed"], 0)
        self.assertNotEqual(summary["status"], "passed")
        self.assertNotEqual(summary["exit_code"], 0)

    def test_all_tests_skipped_fails_closed(self):
        completed = self.run_runner(self.standard_args(), STUB_ALL_SKIPPED, [self.receipt])

        self.assertNotEqual(completed.returncode, 0)
        summary = self.read_summary()
        self.assertEqual(summary["executed"], 4)
        self.assertEqual(summary["skipped"], 4)
        self.assertEqual(summary["passed"], 0)
        self.assertNotEqual(summary["status"], "passed")

    def test_missing_destination_is_a_usage_error(self):
        completed = self.run_runner(["--summary-json", self.summary_path])

        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("--udid", completed.stderr)
        self.assertFalse(os.path.exists(self.summary_path))

    def test_nan_and_inf_graces_are_rejected(self):
        for flag in ("--summary-grace", "--sigint-grace", "--sigterm-grace"):
            for bad in ("nan", "inf", "-inf", "-1"):
                with self.subTest(flag=flag, value=bad):
                    completed = self.run_runner(
                        [
                            "%s=%s" % (flag, bad),
                            "--udid",
                            "00000000-0000-0000-0000-000000000000",
                        ]
                    )
                    self.assertEqual(completed.returncode, 2, completed.stderr)
                    self.assertIn("seconds", completed.stderr)


class LoggingTests(RunnerTestCase):
    def test_log_and_summary_json_capture_everything(self):
        args = self.standard_args() + ["--log", self.log_path]
        completed = self.run_runner(args, STUB_CLEAN_PASS, [self.receipt])

        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        log = self.read_log()
        self.assertIn("Test Suite 'All tests' passed", log)
        self.assertIn("Executed 181 tests, with 0 failures (0 unexpected)", log)
        self.assertIn("sim-test: running:", log)

        summary = self.read_summary()
        self.assertEqual(set(summary), JSON_KEYS)
        leftovers = [
            name for name in os.listdir(self.tempdir.name) if name.startswith(".sim-test-")
        ]
        self.assertEqual(leftovers, [], "atomic write left a temp file behind")

    def test_simulator_shutdown_completes_before_the_final_line(self):
        module = load_runner_module()
        original = module.shutdown_simulator
        called = []

        def fake_shutdown(udid):
            called.append(udid)
            module.say("shutdown stub for the test")

        module.shutdown_simulator = fake_shutdown
        buffer = io.StringIO()
        try:
            with contextlib.redirect_stdout(buffer):
                code = module.main(
                    [
                        "--udid",
                        "00000000-0000-0000-0000-000000000000",
                        "--shutdown-sim",
                        "--summary-json",
                        self.summary_path,
                        "--cmd",
                        sys.executable,
                        "-c",
                        STUB_CLEAN_PASS,
                        self.receipt,
                    ]
                )
        finally:
            module.shutdown_simulator = original

        self.assertEqual(code, 0)
        self.assertEqual(called, ["00000000-0000-0000-0000-000000000000"])
        lines = [line for line in buffer.getvalue().splitlines() if line.strip()]
        self.assertIn("shutdown stub for the test", lines[-2])
        self.assertIn("exit 0", lines[-1])
        self.assertIn("watchdog none", lines[-1])

    def test_stale_passing_json_is_replaced_by_a_failure(self):
        with open(self.summary_path, "w", encoding="utf-8") as handle:
            json.dump({"status": "passed", "executed": 181, "failed": 0}, handle)

        completed = self.run_runner(self.standard_args(), STUB_EARLY_FAILURE, [self.receipt])

        self.assertNotEqual(completed.returncode, 0)
        summary = self.read_summary()
        self.assertEqual(set(summary), JSON_KEYS)
        self.assertEqual(summary["status"], "incomplete")
        self.assertNotEqual(summary["exit_code"], 0)

    def run_in_process(self, allowed_writes, args):
        module = load_runner_module()
        original = module.open_log
        module.open_log = lambda path: FailingWriter(allowed_writes)
        buffer = io.StringIO()
        started = time.monotonic()
        try:
            with contextlib.redirect_stdout(buffer):
                code = module.main(args)
        finally:
            module.open_log = original
        return code, time.monotonic() - started, buffer.getvalue()

    def base_in_process_args(self):
        return [
            "--sigint-grace",
            "0.15",
            "--sigterm-grace",
            "0.15",
            "--summary-json",
            self.summary_path,
            "--log",
            self.log_path,
        ]

    def test_unwritable_log_fails_before_launching_anything(self):
        args = self.base_in_process_args() + [
            "--cmd",
            sys.executable,
            "-c",
            STUB_LOG_ERROR_HANG,
            self.receipt,
        ]
        code, elapsed, output = self.run_in_process(0, args)

        self.assertNotEqual(code, 0)
        self.assertLess(elapsed, 5)
        self.assertIn("cannot write --log", output)
        self.assertEqual(self.receipt_lines(), [], "no child should be started")
        self.assertEqual(read_json(self.summary_path)["status"], "incomplete")

    def test_log_failure_mid_run_terminates_and_reaps_the_child(self):
        args = self.base_in_process_args() + [
            "--summary-grace",
            "10",
            "--cmd",
            sys.executable,
            "-c",
            STUB_LOG_ERROR_HANG,
            self.receipt,
        ]
        code, elapsed, output = self.run_in_process(2, args)

        self.assertNotEqual(code, 0)
        self.assertLess(elapsed, 10, "a failing log must not hang the runner")
        child = self.receipt_pid("pid")
        self.assertIsNotNone(child, "the stub never started")
        self.assertTrue(wait_pid_gone(child), "child outlived a log write failure")
        self.assertEqual(read_json(self.summary_path)["exit_code"], code)
        self.assertFalse(
            read_json(self.summary_path)["terminated_after_summary"],
            "a log failure is not a post-summary watchdog intervention",
        )
        self.assertIn("log error", self.last_line(output))

    def test_reader_drain_timeout_fails_closed(self):
        module = load_runner_module()
        original = module.drain_reader
        module.drain_reader = lambda *args, **kwargs: True
        buffer = io.StringIO()
        try:
            with contextlib.redirect_stdout(buffer):
                code = module.main(
                    [
                        "--summary-json",
                        self.summary_path,
                        "--cmd",
                        sys.executable,
                        "-c",
                        STUB_CLEAN_PASS,
                        self.receipt,
                    ]
                )
        finally:
            module.drain_reader = original

        self.assertNotEqual(code, 0)
        summary = read_json(self.summary_path)
        self.assertEqual(summary["status"], "incomplete")
        self.assertEqual(summary["exit_code"], code)
        self.assertIn("reader did not finish", buffer.getvalue())

    def test_unusable_log_path_still_publishes_incomplete_json(self):
        with open(self.summary_path, "w", encoding="utf-8") as handle:
            json.dump({"status": "passed", "executed": 181, "failed": 0}, handle)

        completed = self.run_runner(
            [
                "--udid",
                "00000000-0000-0000-0000-000000000000",
                "--summary-json",
                self.summary_path,
                "--log",
                self.tempdir.name,
            ]
        )

        self.assertEqual(completed.returncode, 2, completed.stderr)
        self.assertEqual(read_json(self.summary_path)["status"], "incomplete")

    def test_closed_stdout_pipe_still_exits_zero(self):
        process = subprocess.Popen(
            self.runner_argv(self.standard_args(), STUB_PASS_THEN_QUIET, [self.receipt]),
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        try:
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline and "ready" not in self.receipt_lines():
                time.sleep(0.02)
            self.assertIn("ready", self.receipt_lines())
            time.sleep(0.3)
            process.stdout.close()
            code = process.wait(timeout=60)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()

        self.assertEqual(code, 0, "a closed stdout must not change the verdict")
        summary = read_json(self.summary_path)
        self.assertEqual(summary["exit_code"], 0)
        self.assertEqual(summary["status"], "passed")


class ParserTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_runner_module()

    def make_parser(self):
        return self.module.SummaryParser()

    def test_subsuite_summary_does_not_arm(self):
        parser = self.make_parser()
        self.assertFalse(
            parser.feed("Test Suite 'MTLSListenerTests' passed at 2026-01-02 03:04:05 +0000.\n")
        )
        self.assertFalse(
            parser.feed("\t Executed 14 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n")
        )
        self.assertEqual(parser.summary_count, 0)

        self.assertFalse(parser.feed("Test Suite 'All tests' passed at 2026-01-02 03:04:06 +0000.\n"))
        self.assertTrue(
            parser.feed("\t Executed 181 tests, with 0 failures (0 unexpected) in 12.3 (12.4) seconds\n")
        )
        verdict = parser.verdict()
        self.assertEqual(verdict["executed"], 181)
        self.assertEqual(verdict["status"], "passed")

    def test_counts_line_must_follow_the_header_immediately(self):
        parser = self.make_parser()
        parser.feed("Test Suite 'All tests' passed at 2026-01-02 03:04:06 +0000.\n")
        parser.feed("worker running\n")
        self.assertFalse(
            parser.feed("\t Executed 181 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n")
        )
        verdict = parser.verdict()
        self.assertEqual(verdict["status"], "incomplete")
        self.assertEqual(verdict["rejected_headers"], 1)

    def test_skipped_cases_are_counted_when_the_counts_line_omits_them(self):
        parser = self.make_parser()
        parser.feed("Test Case '-[SidecarchyTests.AlphaTests testA]' skipped (0.001 seconds).\n")
        parser.feed("Test Case '-[SidecarchyTests.AlphaTests testB]' skipped (0.001 seconds).\n")
        parser.feed("Test Suite 'All tests' passed at 2026-01-02 03:04:06 +0000.\n")
        parser.feed("\t Executed 10 tests, with 0 failures (0 unexpected) in 0.5 (0.6) seconds\n")
        verdict = parser.verdict()
        self.assertEqual(verdict["skipped"], 2)
        self.assertEqual(verdict["passed"], 8)
        self.assertEqual(verdict["status"], "passed")

    def test_explicit_skipped_count_and_failure_status(self):
        parser = self.make_parser()
        parser.feed("Test Suite 'All tests' failed at 2026-01-02 03:04:06 +0000.\n")
        parser.feed(
            "\t Executed 181 tests, with 3 tests skipped and 2 failures (1 unexpected) in 9.0 (9.5) seconds\n"
        )
        verdict = parser.verdict()
        self.assertEqual(verdict["skipped"], 3)
        self.assertEqual(verdict["failed"], 2)
        self.assertEqual(verdict["unexpected"], 1)
        self.assertEqual(verdict["passed"], 176)
        self.assertEqual(verdict["status"], "failed")

    def test_selected_tests_header_is_accepted(self):
        parser = self.make_parser()
        parser.feed("Test Suite 'Selected tests' passed at 2026-01-02 03:04:06 +0000.\n")
        self.assertTrue(
            parser.feed("\t Executed 3 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n")
        )
        verdict = parser.verdict()
        self.assertEqual(verdict["suite"], "Selected tests")
        self.assertEqual(verdict["status"], "passed")

    def test_second_block_restarts_the_generation_and_sums_counts(self):
        parser = self.make_parser()
        parser.feed("Test Suite 'All tests' passed at 2026-01-02 03:04:06 +0000.\n")
        parser.feed("\t Executed 5 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n")
        generation = parser.generation
        parser.feed("Test Suite 'All tests' failed at 2026-01-02 03:05:06 +0000.\n")
        self.assertGreater(parser.generation, generation)
        parser.feed("\t Executed 5 tests, with 1 failure (0 unexpected) in 0.1 (0.1) seconds\n")
        verdict = parser.verdict()
        self.assertEqual(verdict["blocks"], 2)
        self.assertEqual(verdict["executed"], 10)
        self.assertEqual(verdict["failed"], 1)
        self.assertEqual(verdict["status"], "failed")

    def test_suite_started_after_a_summary_restarts_the_generation(self):
        parser = self.make_parser()
        parser.feed("Test Suite 'All tests' passed at 2026-01-02 03:04:06 +0000.\n")
        parser.feed("\t Executed 5 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n")
        generation = parser.generation
        parser.feed("Test Suite 'SecondTarget.xctest' started at 2026-01-02 03:05:00 +0000.\n")
        self.assertGreater(
            parser.generation, generation, "a new suite starting must restart the grace"
        )

    def test_failure_marker_fails_the_run(self):
        parser = self.make_parser()
        parser.feed("Test Suite 'All tests' passed at 2026-01-02 03:04:06 +0000.\n")
        parser.feed("\t Executed 5 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n")
        self.assertTrue(parser.verdict()["ok"])
        parser.feed("** TEST FAILED **\n")
        verdict = parser.verdict()
        self.assertFalse(verdict["ok"])
        self.assertEqual(verdict["status"], "failed")

    def test_nested_header_between_all_tests_header_and_counts_resets(self):
        parser = self.make_parser()
        parser.feed("Test Suite 'All tests' passed at 2026-01-02 03:04:06 +0000.\n")
        parser.feed("Test Suite 'SomeSuite' passed at 2026-01-02 03:04:06 +0000.\n")
        self.assertFalse(
            parser.feed("\t Executed 5 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n")
        )
        self.assertEqual(parser.summary_count, 0)


class ReaderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_runner_module()

    def test_broken_stdout_keeps_reading_and_parsing(self):
        module = self.module
        state = module.SummaryParser()
        done = [False]
        error = [None]

        class FakeProcess:
            def __init__(self, text):
                self.stdout = io.StringIO(text)

        class BrokenStdout:
            def write(self, text):
                raise BrokenPipeError(32, "Broken pipe")

            def flush(self):
                pass

        original = sys.stdout
        sys.stdout = BrokenStdout()
        try:
            module.stream_output(
                FakeProcess(PASSED_SUMMARY + "trailing noise\n"), state, None, done, error
            )
        finally:
            sys.stdout = original

        self.assertEqual(state.summary_count, 1, "parsing must survive a broken stdout")
        self.assertEqual(state.verdict()["executed"], 181)
        self.assertTrue(done[0])
        self.assertIsNone(error[0])

    def test_drain_reader_reports_a_stuck_reader(self):
        module = self.module
        stop = __import__("threading").Event()

        class FakeStream:
            def close(self):
                pass

        class FakeProcess:
            stdout = FakeStream()

        def spin():
            stop.wait(30)

        thread = __import__("threading").Thread(target=spin, daemon=True)
        thread.start()
        try:
            self.assertTrue(module.drain_reader(thread, FakeProcess(), [False]))
        finally:
            stop.set()
            thread.join(timeout=5)
        self.assertFalse(thread.is_alive())

    def test_log_sink_records_the_first_error_once(self):
        module = self.module
        sink = module.LogSink(FailingWriter(allowed=1))
        sink.write("first\n")
        self.assertIsNone(sink.error)
        sink.write("second\n")
        self.assertIsNotNone(sink.error)
        first = sink.error
        sink.write("third\n")
        self.assertIs(sink.error, first)
        sink.close()


class SimulatorShutdownTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_runner_module()

    def fake_run(self, returncode, output):
        def runner(argv, **kwargs):
            self.assertIn("simctl", argv)
            return subprocess.CompletedProcess(argv, returncode, output.encode("utf-8"))

        return runner

    def call_shutdown(self, returncode, output):
        original = self.module.subprocess.run
        self.module.subprocess.run = self.fake_run(returncode, output)
        buffer = io.StringIO()
        try:
            with contextlib.redirect_stdout(buffer):
                self.module.shutdown_simulator("00000000-0000-0000-0000-000000000000")
        finally:
            self.module.subprocess.run = original
        return buffer.getvalue()

    def test_already_shutdown_is_not_an_error(self):
        output = self.call_shutdown(
            149,
            "An error was encountered processing the command "
            "(domain=com.apple.CoreSimulator.SimError, code=405):\n"
            "Unable to shutdown device in current state: Shutdown",
        )
        self.assertIn("already shut down", output)
        self.assertNotIn("shutdown returned", output)

    def test_other_failures_are_reported_without_raising(self):
        output = self.call_shutdown(1, "Invalid device: nope")
        self.assertIn("shutdown returned 1", output)
        self.assertIn("Invalid device: nope", output)


if __name__ == "__main__":
    unittest.main()
