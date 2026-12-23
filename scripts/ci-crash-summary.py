#!/usr/bin/env python3
"""Print the stack of a test process that was killed by a signal.

    ci-crash-summary.py TEST_LOG

When a trap kills the test process, the log only says "unexpected signal code 5", and GitHub's macOS runners write no
crash report. So this runs the suite that was running at that moment again, under lldb, and prints the crashed thread.
It does nothing when the log shows no such exit.
"""
import re
import subprocess
import sys

BUNDLE = ".build/debug/SafarierPackageTests.xctest"
TIMEOUT = 420

with open(sys.argv[1], encoding="utf-8", errors="replace") as handle:
    log = handle.read()
if "unexpected signal code" not in log:
    print("the test process was not killed by a signal")
    sys.exit(0)

# Test output is buffered, so another line can be spliced into the middle of these. The last complete one is close enough.
started = re.findall(r"Test Case '-\[(\w+)\.(\w+) (\w+)\]' started", log)
if not started:
    print("the log names no running test")
    sys.exit(0)
target, suite, test = started[-1]
print(f"== {target}.{suite} again under lldb (last test: {test}; the runner writes no .ips report)", flush=True)

xctest = subprocess.run(["xcrun", "--find", "xctest"], check=True, capture_output=True, text=True).stdout.strip()
command = [
    "xcrun", "lldb", "--batch", "-o", "run", "-k", "thread backtrace --count 60", "-k", "quit",
    "--", xctest, "-XCTest", f"{target}.{suite}", BUNDLE,
]
try:
    text = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=TIMEOUT).stdout
except subprocess.TimeoutExpired as error:
    text = error.stdout or b""
    print(f"stopped after {TIMEOUT} seconds")

lines = text.decode("utf-8", "replace").splitlines()
stop = next((number for number, line in enumerate(lines) if "stop reason =" in line), None)
if stop is None:
    print("it did not crash this time; last lines:")
    print("\n".join(lines[-15:]))
else:
    print("\n".join(lines[max(0, stop - 3):stop + 70]))
