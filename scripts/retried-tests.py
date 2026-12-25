#!/usr/bin/env python3
"""Name the tests that failed and then passed on an automatic retry.

xcodebuild's `-retry-tests-on-failure` leaves the run green, so without this an
intermittent failure shows only deep in the log (#32). For each one, prints a GitHub
warning and adds a line to the run's summary page. Never fails the run: a test that
fails every attempt already does.

USAGE: python3 scripts/retried-tests.py <xcodebuild log> [<log> ...]
Tests: python3 scripts/test_retried_tests.py
"""
import os
import re
import sys

CASE = re.compile(r"Test Case '-\[(\S+ \S+)\]' (started|passed|failed|skipped)")
ERROR = re.compile(r"error: -\[(\S+ \S+)\] : (.*)")
NO_RESULT = "no result in the log: it crashed, or app logging cut the line in two"


def retried(lines):
    """([(test, failed attempts, first error)], number of results read).

    A test that starts again with no result since its last start counts as a failed
    attempt: a crash prints no `failed` line, and app logging can cut one in two.
    """
    attempt = {}    # test -> first error of the attempt now running, or None
    failures = {}   # test -> the error of each failed attempt so far
    found, results = [], 0
    for line in lines:
        if m := ERROR.search(line):
            test, error = m[1], m[2].strip()
            attempt[test] = attempt.get(test) or error
            continue
        if not (m := CASE.search(line)):
            continue
        test, event = m.groups()
        if event == "started":
            if test in attempt:
                failures.setdefault(test, []).append(attempt[test] or NO_RESULT)
            attempt[test] = None
            continue
        results += 1
        error = attempt.pop(test, None)
        if event == "failed":
            failures.setdefault(test, []).append(error or "no message in the log")
        elif event == "passed" and test in failures:
            errors = failures.pop(test)
            found.append((test, len(errors), errors[0]))
    return found, results


def main(paths):
    rows, unread = [], []
    for path in paths:
        found, results = [], 0
        if os.path.exists(path):
            with open(path, encoding="utf-8", errors="replace") as f:
                found, results = retried(f)
        rows += found
        if not results:
            unread.append(os.path.basename(path))

    summary = []
    for test, count, error in rows:
        text = f"{test} passed only on a retry (failed {count}x): {error}"
        # A workflow command ends at the line; % has to be escaped first.
        print("::warning title=Passed only on a retry::" + text.replace("%", "%25"))
        summary.append(f"- `{test}` failed {count}x: `{error.replace('`', chr(39))}`")
    for name in unread:
        text = f"no test results found in {name}, so any retries there are not listed"
        print(text)
        summary.append(f"- {text}")
    if not summary:
        print("no test passed only on a retry")
        summary.append("None.")

    page = os.environ.get("GITHUB_STEP_SUMMARY")
    if page:
        with open(page, "a", encoding="utf-8") as f:
            f.write("### Tests that passed only on a retry\n\n" + "\n".join(summary) + "\n")


if __name__ == "__main__":
    main(sys.argv[1:])
