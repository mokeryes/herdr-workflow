#!/usr/bin/env bash
# herdr-quota-check.sh — Zero-token dual-bucket + global 3p slot quota checker (Herdr Workflow v3.0)
# Reads `agy usage --json` + global 3p coding slot leases and emits 3p zone (green/yellow/red) + routing.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./herdr-lib.sh
source "$SCRIPT_DIR/herdr-lib.sh"

PRETTY=0
if [[ "${1:-}" == "--pretty" ]]; then
  PRETTY=1
fi

RAW_JSON=$(agy usage --json 2>/dev/null || echo '{}')
ACTIVE_3P_SLOTS=$(herdr_quota_slot_prune_and_count 2>/dev/null || echo 0)

RAW_JSON="$RAW_JSON" python3 - "$PRETTY" "$ACTIVE_3P_SLOTS" << 'PY'
import json, os, sys

pretty = int(sys.argv[1]) == 1
active_slots = int(sys.argv[2])
raw = os.environ.get("RAW_JSON", "").strip()
try:
    data = json.loads(raw) if raw else {}
except Exception:
    data = {}

buckets = {}
for grp in data.get("command", {}).get("data", {}).get("groups", []):
    for b in grp.get("buckets", []):
        bid = b.get("id")
        rem = b.get("remaining_fraction")
        if bid is not None and isinstance(rem, (int, float)):
            buckets[bid] = round(float(rem), 4)

g5 = buckets.get("gemini-5h")
gw = buckets.get("gemini-weekly")
p5 = buckets.get("3p-5h")
pw = buckets.get("3p-weekly")

if p5 is None or pw is None:
    p3_zone = "red"
elif p5 >= 0.40 and pw >= 0.30:
    p3_zone = "green"
elif p5 >= 0.20 and pw >= 0.15:
    p3_zone = "yellow"
else:
    p3_zone = "red"

gemini_low = (g5 is not None and g5 < 0.15)
global_3p_max = 1 if p3_zone == "green" else 0
avail_3p_slots = max(0, global_3p_max - active_slots)

routing = {
    "L0_main_session": "gemini-4-neon-high",
    "L1_mission_lead": "gemini-4-neon-high",
    "L1_light": "gemini-helium-high",
    "L2_main": "claude-sonnet-5-5-high" if (gemini_low and avail_3p_slots > 0) else "gemini-helium-xhigh",
    "L3_hard": "gemini-4-neon-high",
    "L3_3p_override_allowed": (avail_3p_slots > 0),
    "L3_3p_max_concurrent": global_3p_max,
    "L3_3p_active_slots": active_slots,
    "L3_3p_available_slots": avail_3p_slots,
    "L4_expert": "claude-opus-5-5-medium" if p3_zone in ("green", "yellow") else "gemini-4-carbon-high",
    "L4_3p_readonly_allowed": p3_zone in ("green", "yellow"),
}

LABELS = {
    "gemini-4-neon-high": "Gemini Neon (High)",
    "gemini-4-neon-medium": "Gemini Neon (Medium)",
    "gemini-4-neon-xhigh": "Gemini Neon (XHigh)",
    "gemini-helium-high": "Gemini Helium (High)",
    "gemini-helium-xhigh": "Gemini Helium (XHigh)",
    "gemini-helium-medium": "Gemini Helium (Medium)",
    "gemini-4-carbon-high": "Gemini Carbon (High)",
    "gemini-4-carbon-medium": "Gemini Carbon (Medium)",
    "claude-sonnet-5-5-high": "Claude Sonnet 5.5 (High)",
    "claude-sonnet-5-5-medium": "Claude Sonnet 5.5 (Medium)",
    "claude-opus-5-5-medium": "Claude Opus 5.5 (Medium)",
    "claude-opus-5-5-high": "Claude Opus 5.5 (High)",
}

out = {
    "buckets": {
        "gemini_5h": g5,
        "gemini_weekly": gw,
        "3p_5h": p5,
        "3p_weekly": pw,
    },
    "3p_zone": p3_zone,
    "gemini_5h_critical": gemini_low,
    "global_3p_coding_slots": {
        "active": active_slots,
        "max": global_3p_max,
        "available": avail_3p_slots,
    },
    "routing": routing,
}

if pretty:
    def fmt(v): return f"{v*100:.1f}%" if isinstance(v, (int, float)) else "N/A"
    def disp(m): return f"{m} ({LABELS[m]})" if m in LABELS else m
    print(f"Gemini Bucket : 5H={fmt(g5)} | 7D={fmt(gw)}")
    print(f"3p (Claude)   : 5H={fmt(p5)} | 7D={fmt(pw)}  -> Zone: {p3_zone.upper()} (global coding slots: {active_slots}/{global_3p_max}, avail={avail_3p_slots})")
    print(f"Mission Lead  : {disp(routing['L1_mission_lead'])}")
    print(f"L1 Light      : {disp(routing['L1_light'])}")
    print(f"L2 Main Coding: {disp(routing['L2_main'])}")
    print(f"L3 Hard Coding: {disp(routing['L3_hard'])} (3p coding avail={avail_3p_slots})")
    print(f"L4 Expert plan: {disp(routing['L4_expert'])}")
else:
    print(json.dumps(out, ensure_ascii=False, indent=2))
PY
