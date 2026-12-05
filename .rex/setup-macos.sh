#!/bin/sh
set -eu
cd "$(dirname "$0")"

exec python3 - <<'PY'
import json
import subprocess

flags = {bool: "-bool", str: "-string", int: "-int", float: "-float"}
with open("settings.json") as f:
    settings = json.load(f)
for key, value in settings.items():
    subprocess.run(["defaults", "write", "com.superlogical.rex", key, flags[type(value)], str(value)], check=True)
PY
