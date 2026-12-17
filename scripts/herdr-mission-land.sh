#!/usr/bin/env bash
# herdr-mission-land.sh — Serial Zero-Touch Landing Gate for Mission Leads (Herdr Workflow v3.0)
# Usage:
#   herdr-mission-land.sh --mission <id-or-slug> [--repo <path>]
#     [--into <target_branch>] [--create-target] [--merge-style no-ff|ff]
#     [--verify-cmd "<cmd>"] [--skip-verify] [--max-retries 3]
#
# Exit codes:
#   0  = Landed successfully (Lead Tab renamed ✓<slug> and retained for hot review)
#   10 = DRIFT_CONFLICT (target moved and rebase conflicted; rebase aborted cleanly inside _mission for Lead to resolve)
#   11 = VERIFY_FAILED (integration verification command failed inside _mission after alignment)
#   12 = TARGET_DIRTY (target branch is checked out in a dirty worktree; refused to overwrite; marked ready_to_land)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./herdr-lib.sh
source "$SCRIPT_DIR/herdr-lib.sh"

MISSION_QUERY="${HERDR_MISSION_ID:-}"
REPO="${HERDR_REPO:-$PWD}"
INTO_BRANCH=""
CREATE_TARGET=0
MERGE_STYLE=""
VERIFY_CMD=""
SKIP_VERIFY=0
MAX_RETRIES=3

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mission)       MISSION_QUERY="$2"; shift 2 ;;
    --repo)          REPO="$2"; shift 2 ;;
    --into)          INTO_BRANCH="$2"; shift 2 ;;
    --create-target) CREATE_TARGET=1; shift 1 ;;
    --merge-style)   MERGE_STYLE="$2"; shift 2 ;;
    --verify-cmd)    VERIFY_CMD="$2"; shift 2 ;;
    --skip-verify)   SKIP_VERIFY=1; shift 1 ;;
    --max-retries)   MAX_RETRIES="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,12p' "$0"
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
LAND_LOCK="$SDIR/locks/land.lock"
META_LOCK="$SDIR/locks/git-meta.lock"
trap herdr_release_all_locks EXIT

MISSION_FILE=$(herdr_find_mission_file "$SDIR" "$MISSION_QUERY" || true)
if [[ -z "$MISSION_FILE" || ! -f "$MISSION_FILE" ]]; then
  echo "ERROR: Mission not found: $MISSION_QUERY" >&2
  exit 1
fi

MID=$(jq -r '.mission_id' "$MISSION_FILE")
SLUG=$(jq -r '.slug' "$MISSION_FILE")
MISSION_WT=$(jq -r '.worktree' "$MISSION_FILE")
MISSION_BRANCH=$(jq -r '.branch' "$MISSION_FILE")
TAB_ID=$(jq -r '.lead_tab_id // empty' "$MISSION_FILE")
STORED_TARGET=$(jq -r '.target_branch // "main"' "$MISSION_FILE")
STORED_STYLE=$(jq -r '.merge_style // "no-ff"' "$MISSION_FILE")
STORED_VCMD=$(jq -r '.verify_cmd // empty' "$MISSION_FILE")

TARGET_BRANCH="${INTO_BRANCH:-$STORED_TARGET}"
MERGE_STYLE="${MERGE_STYLE:-$STORED_STYLE}"
VERIFY_CMD="${VERIFY_CMD:-$STORED_VCMD}"

if [[ "$MERGE_STYLE" != "no-ff" && "$MERGE_STYLE" != "ff" ]]; then
  echo "ERROR: --merge-style must be 'no-ff' or 'ff'" >&2
  exit 2
fi

if [[ -z "$MISSION_WT" || ! -d "$MISSION_WT" ]]; then
  echo "ERROR: Mission worktree missing: $MISSION_WT" >&2
  exit 1
fi

# Ensure _mission worktree is completely clean before landing
if [[ -n "$(git -C "$MISSION_WT" status --porcelain 2>/dev/null || true)" ]]; then
  echo "ERROR: Mission worktree is dirty ($MISSION_WT). Commit or clean changes before landing." >&2
  exit 1
fi

# Verify target branch exists (or create it if requested)
if ! git -C "$PRIMARY_REPO" show-ref --verify --quiet "refs/heads/$TARGET_BRANCH"; then
  if [[ "$CREATE_TARGET" -eq 1 ]]; then
    git -C "$PRIMARY_REPO" branch "$TARGET_BRANCH" "$MISSION_BRANCH" >/dev/null
  else
    echo "ERROR: Target branch does not exist: $TARGET_BRANCH" >&2
    exit 1
  fi
fi

# Helper: find if refs/heads/$TARGET_BRANCH is checked out in ANY worktree
find_checked_out_wt() {
  local target_ref="refs/heads/$1"
  git -C "$PRIMARY_REPO" worktree list --porcelain | awk -v ref="$target_ref" '
    /^worktree / { wt = substr($0, 10); next }
    /^branch /   { if (substr($0, 8) == ref) { print wt; exit } }
  '
}

# Mark landing in progress
"$SCRIPT_DIR/herdr-mission-update.sh" --mission "$MID" --repo "$PRIMARY_REPO" \
  --status landing --phase "aligning_${TARGET_BRANCH}" --target "$TARGET_BRANCH" \
  --summary "正在对齐 ${TARGET_BRANCH} 并准备合入" >/dev/null 2>&1 || true

VERIFIED_SHA=""
ATTEMPT=0
LAND_SHA=""

while (( ATTEMPT < MAX_RETRIES )); do
  ATTEMPT=$((ATTEMPT + 1))

  TARGET_SHA=$(git -C "$PRIMARY_REPO" rev-parse "refs/heads/$TARGET_BRANCH")
  MISSION_SHA=$(git -C "$MISSION_WT" rev-parse HEAD)

  # Phase 1 (LOCK-FREE): Align with latest target_branch via rebase inside isolated _mission WT
  if ! git -C "$MISSION_WT" merge-base --is-ancestor "$TARGET_SHA" "$MISSION_SHA"; then
    REBASE_OUT=""
    if ! REBASE_OUT=$(git -C "$MISSION_WT" rebase "$TARGET_BRANCH" 2>&1); then
      CONFLICT_FILES=$(git -C "$MISSION_WT" diff --name-only --diff-filter=U 2>/dev/null | tr '\n' ',' | sed 's/,$//')
      git -C "$MISSION_WT" rebase --abort >/dev/null 2>&1 || true
      "$SCRIPT_DIR/herdr-mission-update.sh" --mission "$MID" --repo "$PRIMARY_REPO" \
        --status blocked --phase "drift_conflict" \
        --summary "目标分支 ${TARGET_BRANCH} 已推进并在 [${CONFLICT_FILES:-unknown}] 发生冲突，需在 _mission 内解冲突" >/dev/null 2>&1 || true
      jq -n \
        --arg status "drift_conflict" \
        --arg mission_id "$MID" \
        --arg target_branch "$TARGET_BRANCH" \
        --arg target_sha "$TARGET_SHA" \
        --arg conflicts "$CONFLICT_FILES" \
        --arg detail "${REBASE_OUT:0:500}" \
        '{status:$status, mission_id:$mission_id, target_branch:$target_branch, target_sha:$target_sha, conflict_files:$conflicts, detail:$detail}'
      exit 10
    fi
    MISSION_SHA=$(git -C "$MISSION_WT" rev-parse HEAD)
    VERIFIED_SHA=""
  fi

  # Run integration verification gate inside _mission WT (lock-free!)
  if [[ "$SKIP_VERIFY" -eq 0 && -n "$VERIFY_CMD" && "$VERIFIED_SHA" != "$MISSION_SHA" ]]; then
    V_LOG="$SDIR/scratch/${MID}/land_verify.log"
    mkdir -p "$(dirname "$V_LOG")"
    if ! (cd "$MISSION_WT" && bash -lc "$VERIFY_CMD") > "$V_LOG" 2>&1; then
      ERR_TAIL=$(tail -n 20 "$V_LOG" | tr '\n' ' ' | head -c 400)
      "$SCRIPT_DIR/herdr-mission-update.sh" --mission "$MID" --repo "$PRIMARY_REPO" \
        --status blocked --phase "verify_failed" \
        --summary "对齐 ${TARGET_BRANCH} 后集成验证失败，请修复后重试 land" >/dev/null 2>&1 || true
      jq -n \
        --arg status "verify_failed" \
        --arg mission_id "$MID" \
        --arg verify_cmd "$VERIFY_CMD" \
        --arg log_file "$V_LOG" \
        --arg tail "$ERR_TAIL" \
        '{status:$status, mission_id:$mission_id, verify_cmd:$verify_cmd, log_file:$log_file, err_tail:$tail}'
      exit 11
    fi
    VERIFIED_SHA="$MISSION_SHA"
  fi

  # Phase 2 (SHORT SERIALIZED LOCK): Re-check drift and atomically advance target_branch
  herdr_lock_acquire "$LAND_LOCK" 30 120

  CUR_TARGET_SHA=$(git -C "$PRIMARY_REPO" rev-parse "refs/heads/$TARGET_BRANCH")
  MISSION_SHA=$(git -C "$MISSION_WT" rev-parse HEAD)

  if ! git -C "$MISSION_WT" merge-base --is-ancestor "$CUR_TARGET_SHA" "$MISSION_SHA"; then
    # Another Mission landed while we were verifying — release lock immediately and retry alignment!
    herdr_lock_release "$LAND_LOCK"
    continue
  fi

  # Construct landing commit without touching any working tree
  if [[ "$MISSION_SHA" == "$CUR_TARGET_SHA" ]]; then
    LAND_SHA="$MISSION_SHA"
  elif [[ "$MERGE_STYLE" == "ff" ]]; then
    LAND_SHA="$MISSION_SHA"
  else
    # Atomic --no-ff merge commit whose tree is byte-for-byte identical to the verified MISSION_SHA tree
    LAND_SHA=$(git -C "$PRIMARY_REPO" commit-tree "${MISSION_SHA}^{tree}" \
      -p "$CUR_TARGET_SHA" -p "$MISSION_SHA" \
      -m "merge(mission): ${SLUG} (${MID})")
  fi

  CHECKED_OUT_WT=$(find_checked_out_wt "$TARGET_BRANCH" || true)

  if [[ -z "$CHECKED_OUT_WT" ]]; then
    # Case A: Target branch is NOT checked out anywhere -> kernel-level atomic CAS update-ref (ZERO touch to $REPO!)
    if ! git -C "$PRIMARY_REPO" update-ref "refs/heads/$TARGET_BRANCH" "$LAND_SHA" "$CUR_TARGET_SHA"; then
      herdr_lock_release "$LAND_LOCK"
      continue
    fi
  else
    # Case B: Target branch IS checked out in a worktree (e.g. primary $REPO)
    if [[ -n "$(git -C "$CHECKED_OUT_WT" status --porcelain 2>/dev/null || true)" ]]; then
      herdr_lock_release "$LAND_LOCK"
      "$SCRIPT_DIR/herdr-mission-update.sh" --mission "$MID" --repo "$PRIMARY_REPO" \
        --status ready_to_land --phase "target_dirty" --target "$TARGET_BRANCH" \
        --summary "代码已验证就绪，但 ${CHECKED_OUT_WT} 有未提交改动，清理后重试 land 即可秒合" \
        --notify "待合入 ${SLUG}：工作区 ${CHECKED_OUT_WT} 有未提交改动，已暂停合入保护现场" --sound request >/dev/null 2>&1 || true
      jq -n \
        --arg status "target_dirty" \
        --arg mission_id "$MID" \
        --arg target_branch "$TARGET_BRANCH" \
        --arg dirty_wt "$CHECKED_OUT_WT" \
        --arg ready_sha "$MISSION_SHA" \
        '{status:$status, mission_id:$mission_id, target_branch:$target_branch, dirty_worktree:$dirty_wt, ready_sha:$ready_sha}'
      exit 12
    fi
    # Clean worktree + already verified ancestor => guaranteed zero-conflict fast-forward!
    git -C "$CHECKED_OUT_WT" merge --ff-only "$LAND_SHA" >/dev/null
  fi

  herdr_lock_release "$LAND_LOCK"
  break
done

if [[ -z "$LAND_SHA" ]]; then
  echo "ERROR: Exhausted $MAX_RETRIES retries landing into $TARGET_BRANCH due to continuous concurrent updates" >&2
  exit 1
fi

# Keep _mission worktree synchronized with LAND_SHA? Leave _mission branch untouched (identical tree) so user/Lead can inspect or follow-up cleanly!
# Release leases, mark landed, rename Lead Tab ✓<slug>, keep Tab & _mission WT alive for hot review!
herdr_lock_acquire "$META_LOCK" 15 120
herdr_leases_check_and_set "$SDIR" "$MID" "" "" "" "release" >/dev/null 2>&1 || true
NOW_ISO=$(herdr_now_iso)
LANDED_JSON=$(jq \
  --arg sha "$LAND_SHA" \
  --arg tb "$TARGET_BRANCH" \
  --arg now "$NOW_ISO" \
  --arg lbl "✓${SLUG}" \
  '.status = "landed"
   | .phase = "hot_review"
   | .target_branch = $tb
   | .landed_branch = $tb
   | .landed_sha = $sha
   | .landed_at = $now
   | .tab_label = $lbl
   | .active_workers = []
   | .summary = ("已合入 " + $tb + " (" + ($sha[0:8]) + ")，保留 Lead Tab 供验收")
   | .updated_at = $now' \
  "$MISSION_FILE")
herdr_atomic_write_json "$MISSION_FILE" "$LANDED_JSON"
herdr_lock_release "$META_LOCK"

if [[ -n "$TAB_ID" && "$TAB_ID" != "null" && "${HERDR_ENV:-}" == "1" ]] && command -v herdr >/dev/null 2>&1; then
  herdr tab rename "$TAB_ID" "✓${SLUG}" >/dev/null 2>&1 || true
fi

herdr_notify "✓ ${SLUG} 已合入 ${TARGET_BRANCH}" "Commit ${LAND_SHA:0:8} · 已保留 Lead Tab 供验收" "done"

# Event-driven trigger: wake any queued missions waiting --after this mission!
TRIGGERED=()
for qf in "$SDIR/missions"/*.json; do
  [[ -f "$qf" ]] || continue
  Q_STATUS=$(jq -r '.status // empty' "$qf" 2>/dev/null || true)
  Q_AFTER=$(jq -r '.after_mission // empty' "$qf" 2>/dev/null || true)
  if [[ "$Q_STATUS" == "queued" && "$Q_AFTER" == "$MID" ]]; then
    Q_MID=$(jq -r '.mission_id' "$qf")
    if [[ "${HERDR_ENV:-}" == "1" ]]; then
      "$SCRIPT_DIR/herdr-mission-spawn.sh" --repo "$PRIMARY_REPO" --launch-queued "$Q_MID" >/dev/null 2>&1 && TRIGGERED+=("$Q_MID") || true
    fi
  fi
done

TRIG_JSON=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "${TRIGGERED[@]:-}")

jq -n \
  --arg status "landed" \
  --arg mid "$MID" \
  --arg slug "$SLUG" \
  --arg target "$TARGET_BRANCH" \
  --arg sha "$LAND_SHA" \
  --arg tab_id "$TAB_ID" \
  --arg wt "$MISSION_WT" \
  --argjson triggered "$TRIG_JSON" \
  '{
    status: $status, mission_id: $mid, slug: $slug,
    target_branch: $target, landed_sha: $sha,
    tab_label: ("✓" + $slug), lead_tab_id: $tab_id, worktree_retained: $wt,
    auto_triggered_queued: $triggered
  }'
