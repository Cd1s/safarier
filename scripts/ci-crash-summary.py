#!/usr/bin/env python3
"""Print the crashed thread of every xctest / Safarier crash report on this machine.

CI runs this after a failed test step: when a Swift trap kills the test process, the log only says
"unexpected signal code 5", and the report in ~/Library/Logs/DiagnosticReports is the only place with the backtrace.
"""
import glob
import json
import os
import sys

FRAMES = 45
folder = os.path.expanduser("~/Library/Logs/DiagnosticReports")
reports = sorted(
    path for name in ("xctest*.ips", "Safarier*.ips", "swiftpm-xctest-helper*.ips")
    for path in glob.glob(os.path.join(folder, name))
)
if not reports:
    print("no crash reports in", folder)
    sys.exit(0)

for path in reports:
    with open(path, encoding="utf-8", errors="replace") as handle:
        handle.readline()  # first line is a separate JSON header
        try:
            body = json.loads(handle.read())
        except ValueError as error:
            print(f"== {os.path.basename(path)}: unreadable ({error})")
            continue
    print(f"== {os.path.basename(path)}")
    exception = body.get("exception", {})
    print("exception:", exception.get("type"), exception.get("signal"), exception.get("subtype", ""))
    print("termination:", (body.get("termination") or {}).get("indicator", ""))
    for image, messages in (body.get("asi") or {}).items():
        for message in messages:
            print(f"info [{image}]: {message}")
    images = body.get("usedImages", [])
    index = body.get("faultingThread", 0)
    threads = body.get("threads", [])
    if index >= len(threads):
        continue
    thread = threads[index]
    print(f"crashed thread {index}, queue: {thread.get('queue', '-')}, name: {thread.get('name', '-')}")
    for number, frame in enumerate(thread.get("frames", [])[:FRAMES]):
        image = images[frame["imageIndex"]].get("name", "?") if frame.get("imageIndex", -1) < len(images) else "?"
        where = f"{frame['sourceFile']}:{frame.get('sourceLine', '?')}" if frame.get("sourceFile") else ""
        print(f"{number:3} {image:32} {frame.get('symbol', hex(frame.get('imageOffset', 0)))} {where}")
