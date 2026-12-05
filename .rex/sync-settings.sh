#!/bin/sh
set -eu
cd "$(dirname "$0")"

tmp=$(mktemp settings.json.XXXXXX)
trap 'rm -f "$tmp"' EXIT
python3 - > "$tmp" <<'PY'
import json
import plistlib
import subprocess

prefs = plistlib.loads(subprocess.check_output(["defaults", "export", "com.superlogical.rex", "-"]))
# The snapshot's keys select portable preferences, not session or server state.
with open("settings.json") as f:
    settings = {key: prefs[key] for key in json.load(f)}
print(json.dumps(settings, indent=2, sort_keys=True, ensure_ascii=False))
PY
mv "$tmp" settings.json
