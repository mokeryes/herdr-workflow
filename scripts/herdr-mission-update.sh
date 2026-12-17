#!/usr/bin/env bash
# herdr-mission-update.sh — Update live Mission archive, leases & Lead Tab badge (Herdr Workflow v3.0)
# Usage:
#   herdr-mission-update.sh --mission <id-or-slug> [--repo <path>]
#     [--status <planning|running|blocked|landing|ready_to_land|branch_ready|landed|failed>]
#     [--phase <text>] [--summary <text>] [--write-set <csv>]
#     [--workers-json <json>] [--target <branch>] [--notify <text>] [--sound <done|request|none>]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./herdr-lib.sh
source "$SCRIPT_DIR/herdr-lib.sh"

MISSION_QUERY="${HERDR_MISSION_ID:-}"
REPO="${HERDR_REPO:-$PWD}"
STATUS=""
PHASE=""
SUMMARY=""
WRITE_SET=""
HAS_WRITE_SET=0
WORKERS_JSON=""
TARGET_BRANCH=""
NOTIFY_BODY=""
NOTIFY_SOUND="done"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mission)      MISSION_QUERY="$2"; shift 2 ;;
    --repo)         REPO="$2"; shift 2 ;;
    --status)       STATUS="$2"; shift 2 ;;
    --phase)        PHASE="$2"; shift 2 ;;
    --summary)      SUMMARY="$2"; shift 2 ;;
    --write-set)    WRITE_SET="$2"; HAS_WRITE_SET=1; shift 2 ;;
    --workers-json) WORKERS_JSON="$2"; shift 2 ;;
    --target)       TARGET_BRANCH="$2"; shift 2 ;;
    --notify)       NOTIFY_BODY="$2"; shift 2 ;;
    --sound)        NOTIFY_SOUND="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,8p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$MISSION_QUERY" ]]; then
  echo "ERROR: --mission <id-or-slug> (or HERDR_MISSION_ID env) is required" >&2
  exit 2
fi

PRIMARY_REPO=$(herdr_primary_repo "$REPO")
SDIR=$(herdr_state_dir "$PRIMARY_REPO")
META_LOCK="$SDIR/locks/git-meta.lock"
trap herdr_release_all_locks EXIT

herdr_lock_acquire "$META_LOCK" 15 120

MISSION_FILE=$(herdr_find_mission_file "$SDIR" "$MISSION_QUERY" || true)
if [[ -z "$MISSION_FILE" || ! -f "$MISSION_FILE" ]]; then
  echo "ERROR: Mission not found: $MISSION_QUERY" >&2
  exit 1
fi

MID=$(jq -r '.mission_id' "$MISSION_FILE")
SLUG=$(jq -r '.slug' "$MISSION_FILE")
TAB_ID=$(jq -r '.lead_tab_id // empty' "$MISSION_FILE")
CUR_TARGET=$(jq -r '.target_branch // "main"' "$MISSION_FILE")
CUR_DELIVERY=$(jq -r '.delivery_mode // "merge"' "$MISSION_FILE")
CUR_BRANCH=$(jq -r '.branch // empty' "$MISSION_FILE")
NEW_TARGET="${TARGET_BRANCH:-$CUR_TARGET}"

NOW_ISO=$(herdr_now_iso)

UPDATED=$(python3 - "$MISSION_FILE" "$STATUS" "$PHASE" "$SUMMARY" "$HAS_WRITE_SET" "$WRITE_SET" "$WORKERS_JSON" "$TARGET_BRANCH" "$NOW_ISO" << 'PY'
import json, sys

mfile, status, phase, summary, has_ws, ws_csv, wjson, target, now = sys.argv[1:10]
data = json.load(open(mfile, "r", encoding="utf-8"))

if status:
    data["status"] = status
if phase:
    data["phase"] = phase
if summary:
    data["summary"] = summary
if int(has_ws) == 1:
    data["write_set"] = [p.strip() for p in ws_csv.split(",") if p.strip()]
if wjson:
    try:
        data["active_workers"] = json.loads(wjson)
    except Exception:
        pass
if target:
    data["target_branch"] = target

# Derive clean Tab label prefix
slug = data.get("slug", "")
st = data.get("status", "planning")
if st == "landed":
    data["tab_label"] = f"✓{slug}"
elif st == "branch_ready":
    data["tab_label"] = f"⚑{slug}"
elif st in ("blocked", "failed", "ready_to_land"):
    data["tab_label"] = f"⚠{slug}"
else:
    data["tab_label"] = f"◆{slug}"

data["updated_at"] = now
print(json.dumps(data, ensure_ascii=False, indent=2))
PY
)
herdr_atomic_write_json "$MISSION_FILE" "$UPDATED"

# Update or release write-set leases based on lifecycle state
EFF_STATUS=$(jq -r '.status' "$MISSION_FILE")
NEW_LABEL=$(jq -r '.tab_label' "$MISSION_FILE")

if [[ "$EFF_STATUS" == "landed" || "$EFF_STATUS" == "branch_ready" || "$EFF_STATUS" == "failed" ]]; then
  herdr_leases_check_and_set "$SDIR" "$MID" "" "" "" "release" >/dev/null 2>&1 || true
elif [[ "$HAS_WRITE_SET" -eq 1 || -n "$TARGET_BRANCH" ]]; then
  CUR_WS_CSV=$(jq -r '(.write_set // []) | join(",")' "$MISSION_FILE")
  LEASE_TARGET="$NEW_TARGET"
  [[ "$CUR_DELIVERY" == "branch" ]] && LEASE_TARGET="$CUR_BRANCH"
  herdr_leases_check_and_set "$SDIR" "$MID" "$SLUG" "$LEASE_TARGET" "$CUR_WS_CSV" "register" >/dev/null 2>&1 || true
fi

herdr_lock_release "$META_LOCK"

# Sync Herdr Tab label live (non-focus-stealing)
if [[ -n "$TAB_ID" && "$TAB_ID" != "null" && "${HERDR_ENV:-}" == "1" ]] && command -v herdr >/dev/null 2>&1; then
  herdr tab rename "$TAB_ID" "$NEW_LABEL" >/dev/null 2>&1 || true
fi

# Fire notification when requested or when entering blocked state
if [[ -n "$NOTIFY_BODY" ]]; then
  [[ "$EFF_STATUS" == "blocked" || "$EFF_STATUS" == "ready_to_land" ]] && NOTIFY_SOUND="request"
  herdr_notify "${NEW_LABEL}" "$NOTIFY_BODY" "$NOTIFY_SOUND"
elif [[ "$EFF_STATUS" == "blocked" ]]; then
  herdr_notify "⚠ ${SLUG} 需要介入" "${SUMMARY:-请切入 Tab 查看阻塞原因}" "request"
fi

jq -c '{mission_id, slug, status, phase, tab_label, target_branch, summary, active_workers_count: (.active_workers | length)}' "$MISSION_FILE"
