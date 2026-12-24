#!/usr/bin/env python3
"""Name the tests that failed and then passed on an automatic retry.

xcodebuild's `-retry-tests-on-failure` leaves the run green, so without this an
intermittent failure shows only deep in the log (#32). For each one, prints a GitHub
warning and adds a line to the run's summary page. Never fails the run: a test that
fails every attempt already does.

USAGE: python3 scripts/retried-tests.py <xcodebuild log> [<log> ...]
"""
import os
import re
import sys

CASE = re.compile(r"Test Case '-\[(\S+ \S+)\]' (passed|failed)")
ERROR = re.compile(r"error: -\[(\S+ \S+)\] : (.*)")


def retried(lines):
    """(test, failed attempts, first error) for each test that failed and later passed."""
    failures, errors, found = {}, {}, []
    for line in lines:
        if m := ERROR.search(line):
            errors.setdefault(m[1], m[2].strip())
        elif m := CASE.search(line):
            test, result = m.groups()
            if result == "failed":
                failures[test] = failures.get(test, 0) + 1
            elif test in failures:
                found.append((test, failures.pop(test), errors.get(test, "no message in the log")))
    return found


def main(paths):
    rows = []
    for path in paths:
        if not os.path.exists(path):
            print(f"{path}: no log, that step did not run")
            continue
        with open(path, encoding="utf-8", errors="replace") as f:
            rows += retried(f)
    for test, count, error in rows:
        text = f"{test} passed only on a retry (failed {count}x): {error}"
        # A workflow command ends at the line; % has to be escaped first.
        print("::warning title=Passed only on a retry::" + text.replace("%", "%25"))
    if not rows:
        print("no test needed a retry")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as f:
            f.write("### Tests that passed only on a retry\n\n")
            if not rows:
                f.write("None.\n")
            for test, count, error in rows:
                f.write(f"- `{test}` failed {count}x: {error.replace('`', chr(39))}\n")


if __name__ == "__main__":
    main(sys.argv[1:])
