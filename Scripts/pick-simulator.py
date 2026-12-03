#!/usr/bin/env python3
"""挑一个可用的 iPhone 模拟器，打印其 UDID（按 runtime 从新到旧）。"""
import json
import subprocess
import sys

raw = subprocess.run(
    ["xcrun", "simctl", "list", "devices", "available", "-j"],
    capture_output=True, text=True, check=True,
).stdout
data = json.loads(raw)["devices"]

candidates = []
for runtime, items in data.items():
    if "iOS" not in runtime:
        continue
    for item in items:
        if item.get("isAvailable") and "iPhone" in item["name"]:
            candidates.append((runtime, item["name"], item["udid"]))

candidates.sort()
if candidates:
    runtime, name, udid = candidates[-1]
    sys.stderr.write(f"{runtime} / {name}\n")
    print(udid)
