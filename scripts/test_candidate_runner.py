"""Verify that simulator recovery cannot hide a started/failed UI test."""
import os
import pathlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import run_candidate_ui_tests as runner


ACCESSIBILITY_STARTUP_FAILURE = (
    '[Default] Failed to initialize for UI testing: '
    'Error Domain=com.apple.dt.XCTest.XCTFuture Code=1000 '
    '"Timed out while loading Accessibility."\n'
    'Testing failed:\nRemoteAIMobileUITests-Runner encountered an error '
    '(The test runner failed to initialize for UI testing. '
    '(Underlying Error: Timed out while loading Accessibility.))\n'
)
AX_LOADED_STARTUP_FAILURE = (
    '[Default] Failed to initialize for UI testing: '
    'Error Domain=XCTDaemonErrorDomain Code=18 "Timed out waiting for AX loaded notification"\n'
    'Testing failed:\nRemoteAIMobileUITests-Runner encountered an error '
    '(The test runner failed to initialize for UI testing. '
    '(Underlying Error: Timed out waiting for AX loaded notification))\n'
)


class RecoveryGateTests(unittest.TestCase):
    def exercise(self, outcomes, expect_error=None):
        with tempfile.TemporaryDirectory() as directory:
            original = os.getcwd()
            os.chdir(directory)
            try:
                pathlib.Path("RemoteAIMobileUITests").mkdir()
                pathlib.Path("RemoteAIMobileUITests/Example.swift").write_text(
                    "final class Example: XCTestCase { func testExample() {} }")
                seen = []
                def fake_test(command, evidence):
                    state = outcomes[len(seen)]
                    seen.append(evidence)
                    log = (ACCESSIBILITY_STARTUP_FAILURE if state.startswith("accessibility") else
                           AX_LOADED_STARTUP_FAILURE if state.startswith("ax-loaded") else "")
                    if state in ("started", "accessibility-started", "ax-loaded-started"):
                        log += "Test Case '-[Example testExample]' started.\n"
                    if state in ("accessibility-assertion", "ax-loaded-assertion"):
                        log += "Example.swift:12: error: -[Example testExample] : XCTAssertTrue failed\n"
                    if state == "accessibility-swift-started":
                        log += "Test case 'Example.testExample()' started on 'iPhone'.\n"
                    if state == "ax-loaded-wrong-code":
                        log = log.replace("Code=18", "Code=17")
                    (evidence / "xcodebuild.log").write_text(log)
                    samples = '{"hostTime":1,"sampleComplete":true}\n'
                    if state in ("app", "accessibility-app", "ax-loaded-app"):
                        samples = '{"pid":42}\n' + samples
                    if state in ("accessibility-sampling-error", "ax-loaded-sampling-error",
                                 "sampling-error", "sampling-error-timeout"):
                        samples = '{"samplingError":"missing observation"}\n' + (
                            samples if state in ("accessibility-sampling-error", "ax-loaded-sampling-error") else "")
                    (evidence / "process.jsonl").write_text(samples)
                    if state in ("accessibility-empty-samples", "ax-loaded-empty-samples", "empty-samples"):
                        (evidence / "process.jsonl").write_text("")
                    if state in ("accessibility-missing-samples", "ax-loaded-missing-samples"):
                        (evidence / "process.jsonl").unlink()
                    if state in ("failed", "sampling-error") or state.startswith(("accessibility", "ax-loaded")):
                        raise subprocess.CalledProcessError(
                            70 if state in ("accessibility-other-exit", "ax-loaded-other-exit") else 65, command)
                    if state != "success":
                        raise subprocess.TimeoutExpired(command, 300)
                with patch("sys.argv", ["runner", "--udid", "00000000-0000-0000-0000-000000000000"]), \
                     patch.object(runner, "run") as commands, \
                     patch.object(runner, "boot_candidate"), \
                     patch.object(runner, "sample_app_process"), \
                     patch.object(runner, "preserve_evidence"), \
                     patch.object(runner, "run_test", side_effect=fake_test):
                    if expect_error:
                        with self.assertRaises(expect_error):
                            runner.main()
                    else:
                        runner.main()
                    recoveries = [c for c in commands.call_args_list if c.args[0][0] == "killall"]
                return seen, recoveries
            finally:
                os.chdir(original)

    def test_only_prelaunch_timeout_retries_once_with_distinct_evidence(self):
        seen, recoveries = self.exercise(["timeout", "success"])
        self.assertEqual(len(recoveries), 1)
        self.assertEqual(len(set(seen)), 2)

    def test_second_prelaunch_timeout_fails(self):
        seen, recoveries = self.exercise(["timeout", "timeout"], subprocess.TimeoutExpired)
        self.assertEqual(len(seen), 2)
        self.assertEqual(len(recoveries), 1)

    def test_started_test_timeout_never_retries(self):
        seen, recoveries = self.exercise(["started"], subprocess.TimeoutExpired)
        self.assertEqual(len(seen), 1)
        self.assertEqual(recoveries, [])

    def test_app_process_timeout_never_retries(self):
        seen, recoveries = self.exercise(["app"], subprocess.TimeoutExpired)
        self.assertEqual(len(seen), 1)
        self.assertEqual(recoveries, [])

    def test_assertion_failure_never_retries(self):
        seen, recoveries = self.exercise(["failed"], subprocess.CalledProcessError)
        self.assertEqual(len(seen), 1)
        self.assertEqual(recoveries, [])

    def test_xcode_accessibility_prelaunch_timeout_recovers_once(self):
        for state in ("accessibility", "accessibility-sampling-error"):
            with self.subTest(state=state):
                seen, recoveries = self.exercise([state, "success"])
                self.assertEqual(len(seen), 2)
                self.assertEqual(len(recoveries), 1)
                self.assertEqual(len(set(seen)), 2)

    def test_xctdaemon_ax_loaded_timeout_recovers_once(self):
        for state in ("ax-loaded", "ax-loaded-sampling-error"):
            with self.subTest(state=state):
                seen, recoveries = self.exercise([state, "success"])
                self.assertEqual(len(seen), 2)
                self.assertEqual(len(recoveries), 1)
                self.assertEqual(len(set(seen)), 2)

    def test_second_accessibility_startup_failure_is_not_hidden(self):
        seen, recoveries = self.exercise(["accessibility", "accessibility"], subprocess.CalledProcessError)
        self.assertEqual(len(seen), 2)
        self.assertEqual(len(recoveries), 1)

    def test_accessibility_signature_never_overrides_execution_or_missing_evidence(self):
        for state in ("accessibility-started", "accessibility-swift-started", "accessibility-app",
                      "accessibility-assertion", "accessibility-other-exit",
                      "accessibility-missing-samples", "accessibility-empty-samples"):
            with self.subTest(state=state):
                seen, recoveries = self.exercise([state], subprocess.CalledProcessError)
                self.assertEqual(len(seen), 1)
                self.assertEqual(recoveries, [])

    def test_ax_loaded_signature_never_overrides_execution_or_missing_evidence(self):
        for state in ("ax-loaded-started", "ax-loaded-assertion", "ax-loaded-app",
                      "ax-loaded-other-exit", "ax-loaded-wrong-code",
                      "ax-loaded-missing-samples", "ax-loaded-empty-samples"):
            with self.subTest(state=state):
                seen, recoveries = self.exercise([state], subprocess.CalledProcessError)
                self.assertEqual(len(seen), 1)
                self.assertEqual(recoveries, [])

    def test_sampling_error_without_explicit_accessibility_failure_never_retries(self):
        for state, error in (("sampling-error", subprocess.CalledProcessError),
                             ("sampling-error-timeout", subprocess.TimeoutExpired)):
            with self.subTest(state=state):
                seen, recoveries = self.exercise([state], error)
                self.assertEqual(len(seen), 1)
                self.assertEqual(recoveries, [])

    def test_empty_process_samples_never_prove_prelaunch_timeout(self):
        seen, recoveries = self.exercise(["empty-samples"], subprocess.TimeoutExpired)
        self.assertEqual(len(seen), 1)
        self.assertEqual(recoveries, [])

    def test_timeout_and_accessibility_failure_share_one_recovery_budget(self):
        for states, error in ((["timeout", "accessibility"], subprocess.CalledProcessError),
                              (["accessibility", "timeout"], subprocess.TimeoutExpired)):
            with self.subTest(states=states):
                seen, recoveries = self.exercise(states, error)
                self.assertEqual(len(seen), 2)
                self.assertEqual(len(recoveries), 1)


if __name__ == "__main__":
    unittest.main()
