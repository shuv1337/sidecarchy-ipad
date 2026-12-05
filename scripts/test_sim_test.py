#!/usr/bin/env python3
"""Unit tests for ``scripts/sim-test.py``.

Every test drives the real runner as a subprocess so that the process-group
signalling path is exercised for real, but the child is a tiny
``sys.executable -c`` stub passed through the ``--cmd`` hook: no Xcode, no
simulator, no builder lock. Graces are kept tiny (0.15s) so the whole file runs
in a couple of seconds.
"""

import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
RUNNER = os.path.join(HERE, "sim-test.py")

GRACE_ARGS = [
    "--summary-grace",
    "0.15",
    "--sigint-grace",
    "0.15",
    "--sigterm-grace",
    "0.15",
]

PASSED_SUMMARY = """\
Test Suite 'All tests' passed at 2026-01-02 03:04:05.678.
\t Executed 181 tests, with 0 failures (0 unexpected) in 12.345 (12.456) seconds
"""

FAILED_SUMMARY = """\
Test Suite 'All tests' failed at 2026-01-02 03:04:05.678.
\t Executed 181 tests, with 2 failures (1 unexpected) in 12.345 (12.456) seconds
"""

#: Prints a clean pass and exits immediately, well inside the summary grace.
STUB_CLEAN_PASS = """
import sys
sys.stdout.write(%r)
sys.stdout.flush()
""" % (
    PASSED_SUMMARY,
)

#: Prints a clean pass, then hangs. Ignores SIGINT and exits on SIGTERM: the
#: exact Xcode 27.2 beta post-summary hang.
STUB_HANG_IGNORES_SIGINT = """
import signal, sys, time
sys.stdout.write(%r)
sys.stdout.flush()

def on_int(signum, frame):
    print('stub: SIGINT received (ignored)', flush=True)

def on_term(signum, frame):
    print('stub: SIGTERM received', flush=True)
    raise SystemExit(0)

signal.signal(signal.SIGINT, on_int)
signal.signal(signal.SIGTERM, on_term)
time.sleep(30)
""" % (
    PASSED_SUMMARY,
)

#: Prints a clean pass, then hangs until SIGINT stops it.
STUB_HANG_EXITS_ON_SIGINT = """
import signal, sys, time
sys.stdout.write(%r)
sys.stdout.flush()

def on_int(signum, frame):
    print('stub: SIGINT received', flush=True)
    raise SystemExit(0)

def on_term(signum, frame):
    print('stub: SIGTERM received (unexpected)', flush=True)
    raise SystemExit(0)

signal.signal(signal.SIGINT, on_int)
signal.signal(signal.SIGTERM, on_term)
time.sleep(30)
""" % (
    PASSED_SUMMARY,
)

#: Failing suite whose process still hangs afterwards.
STUB_FAILED_THEN_HANGS = """
import signal, sys, time
sys.stdout.write(%r)
sys.stdout.flush()

def on_int(signum, frame):
    print('stub: SIGINT received (ignored)', flush=True)

def on_term(signum, frame):
    print('stub: SIGTERM received', flush=True)
    raise SystemExit(0)

signal.signal(signal.SIGINT, on_int)
signal.signal(signal.SIGTERM, on_term)
time.sleep(30)
""" % (
    FAILED_SUMMARY,
)

#: A sub-suite summary, a pause longer than the summary grace, then the real
#: top-level summary: the watchdog must not fire on the sub-suite.
STUB_SUBSUITE_THEN_ALL_TESTS = """
import sys, time
sys.stdout.write(
    "Test Suite 'MTLSListenerTests' started at 2026-01-02 03:04:05.000.\\n"
    "Test Case '-[SidecarchyTests.MTLSListenerTests testLoopbackHandshake]' started.\\n"
    "Test Suite 'MTLSListenerTests' passed at 2026-01-02 03:04:05.100.\\n"
    "\\t Executed 14 tests, with 0 failures (0 unexpected) in 0.100 (0.120) seconds\\n"
)
sys.stdout.flush()
time.sleep(0.5)
sys.stdout.write(%r)
sys.stdout.flush()
""" % (
    PASSED_SUMMARY,
)

#: Build failure: no ``All tests`` summary at all.
STUB_EARLY_FAILURE = """
import sys
sys.stdout.write("error: No such scheme 'Sidecarchy'\\n")
sys.stdout.flush()
raise SystemExit(3)
"""

#: Summary with zero executed tests: must fail closed.
STUB_ZERO_TESTS = """
import sys
sys.stdout.write(
    "Test Suite 'All tests' passed at 2026-01-02 03:04:05.678.\\n"
    "\\t Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.000) seconds\\n"
)
sys.stdout.flush()
"""

#: All tests pass, but the child still exits non-zero (post-test error).
STUB_PASS_THEN_BAD_EXIT = """
import sys
sys.stdout.write(%r)
sys.stdout.flush()
raise SystemExit(3)
""" % (
    PASSED_SUMMARY,
)


def load_runner_module():
    spec = importlib.util.spec_from_file_location("sim_test_runner", RUNNER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class RunnerTestCase(unittest.TestCase):
    def setUp(self):
        self.tempdir = tempfile.TemporaryDirectory(prefix="sim-test-tests-")
        self.addCleanup(self.tempdir.cleanup)
        self.summary_path = os.path.join(self.tempdir.name, "summary.json")
        self.log_path = os.path.join(self.tempdir.name, "run.log")

    def run_runner(self, args, stub=None, timeout=60):
        argv = [sys.executable, RUNNER] + args
        if stub is not None:
            argv += ["--cmd", sys.executable, "-c", stub]
        return subprocess.run(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
        )

    def read_summary(self):
        with open(self.summary_path, encoding="utf-8") as stream:
            return json.load(stream)

    def read_log(self):
        if not os.path.exists(self.log_path):
            return ""
        with open(self.log_path, encoding="utf-8") as stream:
            return stream.read()

    def standard_args(self):
        return GRACE_ARGS + ["--summary-json", self.summary_path]


class CleanRunTests(RunnerTestCase):
    def test_clean_pass_exits_zero_without_signals(self):
        completed = self.run_runner(self.standard_args(), STUB_CLEAN_PASS)

        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["suite"], "All tests")
        self.assertEqual(summary["status"], "passed")
        self.assertEqual(summary["executed"], 181)
        self.assertEqual(summary["failed"], 0)
        self.assertEqual(summary["unexpected"], 0)
        self.assertEqual(summary["skipped"], 0)
        self.assertEqual(summary["passed"], 181)
        self.assertEqual(summary["exit_code"], 0)
        self.assertEqual(summary["raw_exit_code"], 0)
        self.assertFalse(summary["terminated_after_summary"])
        self.assertIsNone(summary["signal_used"])
        self.assertIn("Executed 181 tests", summary["summary_line"])
        self.assertIsNone(summary["log_path"])

    def test_passing_suite_with_nonzero_child_exit_fails_closed(self):
        completed = self.run_runner(self.standard_args(), STUB_PASS_THEN_BAD_EXIT)

        self.assertEqual(completed.returncode, 3, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "passed")
        self.assertFalse(summary["terminated_after_summary"])
        self.assertEqual(summary["raw_exit_code"], 3)
        self.assertEqual(summary["exit_code"], 3)


class WatchdogTests(RunnerTestCase):
    def test_sigint_ignored_then_sigterm_ends_hung_run(self):
        args = self.standard_args() + ["--log", self.log_path]
        completed = self.run_runner(args, STUB_HANG_IGNORES_SIGINT)

        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "passed")
        self.assertEqual(summary["executed"], 181)
        self.assertEqual(summary["failed"], 0)
        self.assertEqual(summary["exit_code"], 0)
        self.assertTrue(summary["terminated_after_summary"])
        self.assertEqual(summary["signal_used"], "SIGTERM")
        self.assertEqual(summary["log_path"], os.path.abspath(self.log_path))

        log = self.read_log()
        self.assertIn("Executed 181 tests", log)
        self.assertIn("SIGINT received (ignored)", log)
        self.assertIn("SIGTERM received", log)
        # SIGINT must be delivered first and escalated afterwards.
        self.assertLess(
            log.index("sending SIGINT to process group"),
            log.index("sending SIGTERM to process group"),
        )
        self.assertLess(
            log.index("SIGINT received (ignored)"),
            log.index("SIGTERM received"),
        )
        self.assertIn("watchdog SIGTERM", completed.stdout)

    def test_sigint_alone_ends_hung_run(self):
        completed = self.run_runner(self.standard_args(), STUB_HANG_EXITS_ON_SIGINT)

        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "passed")
        self.assertEqual(summary["executed"], 181)
        self.assertTrue(summary["terminated_after_summary"])
        self.assertEqual(summary["signal_used"], "SIGINT")
        self.assertEqual(summary["exit_code"], 0)
        self.assertNotIn("sending SIGTERM to process group", completed.stdout)

    def test_hang_after_failed_summary_still_fails(self):
        args = self.standard_args() + ["--log", self.log_path]
        completed = self.run_runner(args, STUB_FAILED_THEN_HANGS)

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
        completed = self.run_runner(self.standard_args(), STUB_SUBSUITE_THEN_ALL_TESTS)
        elapsed = time.monotonic() - started

        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "passed")
        self.assertEqual(summary["executed"], 181)
        self.assertFalse(summary["terminated_after_summary"])
        self.assertIsNone(summary["signal_used"])
        self.assertNotIn("sending SIGINT to process group", completed.stdout)
        # The stub sleeps 0.5s past a 0.15s grace: a premature kill would be
        # far too fast and would also fail the run.
        self.assertGreaterEqual(elapsed, 0.4)


class FailureTests(RunnerTestCase):
    def test_early_failure_without_summary_is_incomplete(self):
        completed = self.run_runner(self.standard_args(), STUB_EARLY_FAILURE)

        self.assertNotEqual(completed.returncode, 0)
        self.assertEqual(completed.returncode, 3)
        summary = self.read_summary()
        self.assertEqual(summary["status"], "incomplete")
        self.assertEqual(summary["executed"], 0)
        self.assertIsNone(summary["summary_line"])
        self.assertFalse(summary["terminated_after_summary"])
        self.assertNotEqual(summary["exit_code"], 0)

    def test_zero_executed_tests_fails_closed(self):
        completed = self.run_runner(self.standard_args(), STUB_ZERO_TESTS)

        self.assertNotEqual(completed.returncode, 0)
        summary = self.read_summary()
        self.assertEqual(summary["executed"], 0)
        self.assertNotEqual(summary["status"], "passed")
        self.assertNotEqual(summary["exit_code"], 0)

    def test_missing_destination_is_a_usage_error(self):
        completed = self.run_runner(["--summary-json", self.summary_path])

        self.assertNotEqual(completed.returncode, 0)
        self.assertIn("--udid", completed.stderr)
        self.assertFalse(os.path.exists(self.summary_path))


class LoggingTests(RunnerTestCase):
    def test_log_and_summary_json_capture_everything(self):
        args = self.standard_args() + ["--log", self.log_path]
        completed = self.run_runner(args, STUB_CLEAN_PASS)

        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        log = self.read_log()
        self.assertIn("Test Suite 'All tests' passed", log)
        self.assertIn("Executed 181 tests, with 0 failures (0 unexpected)", log)
        self.assertIn("sim-test: running:", log)

        with open(self.summary_path, encoding="utf-8") as stream:
            raw = stream.read()
        summary = json.loads(raw)
        self.assertEqual(
            set(summary),
            {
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
                "summary_line",
                "log_path",
            },
        )
        # Atomic write: no temp files left behind next to the summary.
        leftovers = [
            name
            for name in os.listdir(self.tempdir.name)
            if name.startswith(".sim-test-")
        ]
        self.assertEqual(leftovers, [])


class ParserTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.module = load_runner_module()

    def make_parser(self):
        return self.module.SummaryParser()

    def test_subsuit_summary_does_not_arm(self):
        parser = self.make_parser()
        self.assertFalse(parser.feed("Test Suite 'MTLSListenerTests' passed at 2026-01-02 03:04:05 +0000.\n"))
        self.assertFalse(
            parser.feed("\t Executed 14 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n")
        )
        self.assertFalse(parser.armed)
        self.assertEqual(parser.status, "incomplete")

        self.assertFalse(parser.feed("Test Suite 'All tests' passed at 2026-01-02 03:04:06 +0000.\n"))
        self.assertTrue(
            parser.feed("\t Executed 181 tests, with 0 failures (0 unexpected) in 12.3 (12.4) seconds\n")
        )
        self.assertTrue(parser.armed)
        self.assertEqual(parser.executed, 181)
        self.assertEqual(parser.status, "passed")

    def test_skipped_cases_are_counted_when_the_counts_line_omits_them(self):
        parser = self.make_parser()
        parser.feed("Test Suite 'All tests' passed at 2026-01-02 03:04:06 +0000.\n")
        parser.feed("Test Case '-[SidecarchyTests.AlphaTests testA]' skipped (0.001 seconds).\n")
        parser.feed("Test Case '-[SidecarchyTests.AlphaTests testB]' skipped (0.001 seconds).\n")
        parser.feed("\t Executed 10 tests, with 0 failures (0 unexpected) in 0.5 (0.6) seconds\n")
        self.assertEqual(parser.skipped, 2)
        self.assertEqual(parser.passed, 8)
        self.assertEqual(parser.status, "passed")

    def test_explicit_skipped_count_and_failure_status(self):
        parser = self.make_parser()
        parser.feed("Test Suite 'All tests' failed at 2026-01-02 03:04:06 +0000.\n")
        parser.feed(
            "\t Executed 181 tests, with 3 tests skipped and 2 failures (1 unexpected) in 9.0 (9.5) seconds\n"
        )
        self.assertEqual(parser.skipped, 3)
        self.assertEqual(parser.failed, 2)
        self.assertEqual(parser.unexpected, 1)
        self.assertEqual(parser.passed, 176)
        self.assertEqual(parser.status, "failed")

    def test_nested_header_between_all_tests_header_and_counts_resets(self):
        parser = self.make_parser()
        parser.feed("Test Suite 'All tests' started at 2026-01-02 03:04:06 +0000.\n")
        parser.feed("Test Suite 'All tests' passed at 2026-01-02 03:04:06 +0000.\n")
        parser.feed("Test Suite 'SomeSuite' passed at 2026-01-02 03:04:06 +0000.\n")
        self.assertFalse(
            parser.feed("\t Executed 5 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n")
        )
        self.assertFalse(parser.armed)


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
