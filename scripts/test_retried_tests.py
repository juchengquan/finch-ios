#!/usr/bin/env python3
"""Tests for retried-tests.py. Run: python3 scripts/test_retried_tests.py"""
import contextlib
import importlib.util
import io
import os
import tempfile
import unittest

spec = importlib.util.spec_from_file_location(
    "retried_tests", os.path.join(os.path.dirname(os.path.abspath(__file__)), "retried-tests.py"))
script = importlib.util.module_from_spec(spec)
spec.loader.exec_module(script)

A, B = "AppTests.Ledger test_a", "AppTests.Ledger test_b"


def case(test, event):
    return f"Test Case '-[{test}]' {event}" + ("." if event == "started" else " (0.1 seconds).")


def error(test, text):
    return f"/x/Ledger.swift:61: error: -[{test}] : {text}"


class RetriedTests(unittest.TestCase):
    def found(self, *lines):
        return script.retried(lines)[0]

    def test_a_failure_then_a_pass_is_listed_with_its_first_error(self):
        self.assertEqual(self.found(
            case(A, "started"), error(A, "locked"), error(A, "second"), case(A, "failed"),
            case(A, "started"), case(A, "passed")), [(A, 1, "locked")])

    def test_two_failures_then_a_pass(self):
        self.assertEqual(self.found(
            case(A, "started"), error(A, "one"), case(A, "failed"),
            case(A, "started"), error(A, "two"), case(A, "failed"),
            case(A, "started"), case(A, "passed")), [(A, 2, "one")])

    def test_failing_every_attempt_is_not_listed(self):
        self.assertEqual(self.found(*[case(A, "started"), case(A, "failed")] * 3), [])

    def test_passing_again_when_the_whole_bundle_reruns_is_not_listed(self):
        self.assertEqual(self.found(*[case(A, "started"), case(A, "passed")] * 2), [])

    def test_a_crash_prints_no_result_and_is_listed(self):
        self.assertEqual(self.found(
            case(A, "started"), "Restarting after unexpected exit, crash, or test timeout",
            case(A, "started"), case(A, "passed")), [(A, 1, script.NO_RESULT)])

    def test_a_failed_line_cut_in_two_is_listed_with_its_error(self):
        self.assertEqual(self.found(
            case(A, "started"), error(A, "locked"),
            "Test Case '-[AppTests.Ledger te2026-12-24 12:50:43 App[1:2] noise", "st_a]' failed (0.1 seconds).",
            case(A, "started"), case(A, "passed")), [(A, 1, "locked")])

    def test_one_tests_failure_is_not_pinned_on_another(self):
        self.assertEqual(self.found(
            case(A, "started"), case(A, "failed"), case(B, "started"), case(B, "passed")), [])


class Report(unittest.TestCase):
    def report(self, *logs):
        """(run page, printed) for logs given as lists of lines; None = no file."""
        with tempfile.TemporaryDirectory() as d:
            paths = []
            for i, lines in enumerate(logs):
                paths.append(os.path.join(d, f"log{i}"))
                if lines is not None:
                    with open(paths[-1], "w", encoding="utf-8") as f:
                        f.write("\n".join(lines))
            page, printed = os.path.join(d, "page"), io.StringIO()
            old = os.environ.get("GITHUB_STEP_SUMMARY")
            os.environ["GITHUB_STEP_SUMMARY"] = page
            try:
                with contextlib.redirect_stdout(printed):
                    script.main(paths)
            finally:
                if old is None:
                    del os.environ["GITHUB_STEP_SUMMARY"]
                else:
                    os.environ["GITHUB_STEP_SUMMARY"] = old
            with open(page, encoding="utf-8") as f:
                return f.read(), printed.getvalue()

    GREEN = [case(A, "started"), case(A, "passed")]

    def test_none_only_when_every_log_was_read(self):
        self.assertIn("None.", self.report(self.GREEN)[0])
        for unread in (None, [], ["** BUILD FAILED **"]):
            page, _ = self.report(self.GREEN, unread)
            self.assertNotIn("None.", page)
            self.assertIn("no test results found in log1", page)

    def test_the_message_is_escaped_for_the_warning_and_the_page(self):
        page, printed = self.report(
            [case(A, "started"), error(A, "50% `x` <b>"), case(A, "failed"), *self.GREEN])
        self.assertIn("::warning title=Passed only on a retry::", printed)
        self.assertIn("50%25 `x` <b>", printed)
        self.assertIn("`50% 'x' <b>`", page)


if __name__ == "__main__":
    unittest.main()
