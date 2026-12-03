#!/usr/bin/env python3
"""打印当前已启动的模拟器 UDID，没有则退出码 1。"""
import json
import subprocess
import sys

raw = subprocess.run(
    ["xcrun", "simctl", "list", "devices", "booted", "-j"],
    capture_output=True, text=True, check=True,
).stdout
data = json.loads(raw)["devices"]

for _runtime, items in data.items():
    for item in items:
        if item.get("state") == "Booted":
            print(item["udid"])
            raise SystemExit(0)

raise SystemExit(1)
