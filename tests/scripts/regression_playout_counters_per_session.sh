#!/bin/bash
# regression_playout_counters_per_session.sh - guard per-session playout counters

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HEADER="$ROOT_DIR/mod_audio_inject.h"
SRC="$ROOT_DIR/lws_glue.cpp"

python3 - "$HEADER" "$SRC" <<'PY'
import re
import sys
from pathlib import Path

header = Path(sys.argv[1]).read_text()
src = Path(sys.argv[2]).read_text()

required_fields = ["playout_call_count", "playout_underrun_count"]
for field in required_fields:
    if not re.search(r"uint32_t\s+" + re.escape(field) + r"\s*;", header):
        print(f"FAIL: private_data must include uint32_t {field};")
        sys.exit(1)

match = re.search(r"switch_bool_t dub_speech_frame\([^)]*\) \{(?P<body>.*?)\n\}", src, re.S)
if not match:
    print("FAIL: dub_speech_frame() not found")
    sys.exit(1)

body = match.group("body")
if re.search(r"static\s+uint32_t\s+(call_count|underrun_count)", body):
    print("FAIL: dub_speech_frame() must not use static global playout counters")
    sys.exit(1)

checks = [
    "tech_pvt->playout_call_count++",
    "tech_pvt->playout_call_count % 50",
    "tech_pvt->playout_underrun_count++",
    "tech_pvt->playout_underrun_count",
    "tech_pvt->sessionId",
]
for text in checks:
    if text not in body:
        print(f"FAIL: dub_speech_frame() must use per-session counter expression: {text}")
        sys.exit(1)

print("PASS: playout counters are stored per session in private_t")
PY
