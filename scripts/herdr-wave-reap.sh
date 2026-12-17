#!/usr/bin/env bash
# herdr-wave-reap.sh — Locked Wave merge (into _mission or validated base), Worker Tab close, Worktree/Branch/3p cleanup (Herdr Workflow v3.0)
# Usage:
#   herdr-wave-reap.sh --state <wave_state.json> [--slugs a,b] [--no-merge] [--keep-tabs]
#   herdr-wave-reap.sh --prune-stale-settings
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./herdr-lib.sh
source "$SCRIPT_DIR/herdr-lib.sh"

STATE_FILE=""
SLUGS_FILTER=""
NO_MERGE=0
KEEP_TABS=0
PRUNE_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --state)                STATE_FILE="$2"; shift 2 ;;
    --slugs)                SLUGS_FILTER="$2"; shift 2 ;;
    --no-merge)             NO_MERGE=1; shift 1 ;;
    --keep-tabs)            KEEP_TABS=1; shift 1 ;;
    --prune-stale-settings) PRUNE_ONLY=1; shift 1 ;;
    -h|--help)
      sed -n '2,5p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

trap herdr_release_all_locks EXIT

if [[ "$PRUNE_ONLY" -eq 1 ]]; then
  herdr_scrub_settings
  exit 0
fi

if [[ -z "$STATE_FILE" || ! -f "$STATE_FILE" ]]; then
  echo "ERROR: --state <wave_state.json> or --prune-stale-settings is required" >&2
  exit 2
fi

REPO=$(jq -r '.repo' "$STATE_FILE")
PRIMARY_REPO=$(jq -r '.primary_repo // empty' "$STATE_FILE")
[[ -z "$PRIMARY_REPO" ]] && PRIMARY_REPO=$(herdr_primary_repo "$REPO")
BASE_BRANCH=$(jq -r '.base_branch // empty' "$STATE_FILE")
MISSION_ID=$(jq -r '.mission_id // empty' "$STATE_FILE")
RUN_NS=$(jq -r '.run_ns // empty' "$STATE_FILE")
COUNT=$(jq '.workers | length' "$STATE_FILE")

SDIR=$(herdr_state_dir "$PRIMARY_REPO")
META_LOCK="$SDIR/locks/git-meta.lock"
LAND_LOCK="$SDIR/locks/land.lock"

# Detect if reaping directly into PRIMARY_REPO (standalone mode) vs isolated _mission worktree
NEED_LAND_LOCK=0
if [[ "$(cd "$REPO" && pwd -P)" == "$(cd "$PRIMARY_REPO" && pwd -P)" ]]; then
  NEED_LAND_LOCK=1
fi

match_slug() {
  local s="$1"
  [[ -z "$SLUGS_FILTER" ]] && return 0
  grep -Eq "(^|,)${s}(,|$)" <<< "$SLUGS_FILTER"
}

# Pre-merge safety checks (prevent wrong-branch silent merge & dirty overwrite!)
if [[ "$NO_MERGE" -eq 0 ]]; then
  if [[ "$NEED_LAND_LOCK" -eq 1 ]]; then
    herdr_lock_acquire "$LAND_LOCK" 30 120
  fi

  if [[ -n "$BASE_BRANCH" ]]; then
    CUR_HEAD_BRANCH=$(git -C "$REPO" branch --show-current 2>/dev/null || true)
    if [[ "$CUR_HEAD_BRANCH" != "$BASE_BRANCH" ]]; then
      echo "ERROR: Target worktree ($REPO) is on branch '${CUR_HEAD_BRANCH:-DETACHED}', expected '$BASE_BRANCH'. Refusing to merge." >&2
      exit 1
    fi
  fi

  if [[ -n "$(git -C "$REPO" status --porcelain 2>/dev/null || true)" ]]; then
    echo "ERROR: Target worktree ($REPO) has uncommitted changes. Clean or commit before reaping." >&2
    exit 1
  fi
fi

REMOVED_WTS=()
MERGED_SLUGS=()

for (( i=0; i<COUNT; i++ )); do
  SLUG=$(jq -r ".workers[$i].slug" "$STATE_FILE")
  match_slug "$SLUG" || continue

  BRANCH=$(jq -r ".workers[$i].branch // empty" "$STATE_FILE")
  WT=$(jq -r ".workers[$i].worktree // empty" "$STATE_FILE")
  NO_WT=$(jq -r ".workers[$i].no_worktree // false" "$STATE_FILE")
  DETACHED=$(jq -r ".workers[$i].detached_snapshot // false" "$STATE_FILE")
  TAB_ID=$(jq -r ".workers[$i].tab_id // empty" "$STATE_FILE")
  QSLOT=$(jq -r ".workers[$i].quota_slot_id // empty" "$STATE_FILE")

  # Always free global 3p slot on reap
  if [[ -n "$QSLOT" ]]; then
    herdr_quota_slot_release "$QSLOT" >/dev/null 2>&1 || true
  fi

  if [[ "$NO_MERGE" -eq 0 && "$NO_WT" != "true" && "$DETACHED" != "true" && -n "$BRANCH" ]]; then
    if [[ -n "$(git -C "$WT" status --porcelain 2>/dev/null || true)" ]]; then
      echo "SKIP [$SLUG]: worktree is dirty ($WT); resolve or use --no-merge" >&2
      continue
    fi
    if ! git -C "$REPO" merge --no-ff "$BRANCH" -m "merge(wave): $BRANCH"; then
      echo "CONFLICT [$SLUG]: merge failed; aborting merge and keeping Tab $TAB_ID / Worktree $WT intact" >&2
      git -C "$REPO" merge --abort >/dev/null 2>&1 || true
      continue
    fi
    MERGED_SLUGS+=("$SLUG")
    echo "MERGED [$SLUG] <- $BRANCH"
  fi

  if [[ "$KEEP_TABS" -eq 1 ]]; then
    echo "KEPT_TAB [$SLUG]: $TAB_ID (worktree $WT preserved; run with --no-merge later to clean up)"
    continue
  fi

  # Auto-close Worker Tab strictly by its registered tab_id
  if [[ -n "$TAB_ID" && "$TAB_ID" != "null" && "${HERDR_ENV:-}" == "1" ]] && command -v herdr >/dev/null 2>&1; then
    herdr tab close "$TAB_ID" >/dev/null 2>&1 || true
    echo "CLOSED_TAB [$SLUG]: $TAB_ID"
  fi

  if [[ -n "$WT" && "$WT" != "$REPO" && "$WT" != "$PRIMARY_REPO" ]]; then
    herdr_lock_acquire "$META_LOCK" 20 120
    if [[ -d "$WT" ]]; then
      if [[ "$NO_MERGE" -eq 1 || "$DETACHED" == "true" ]]; then
        git -C "$PRIMARY_REPO" worktree remove --force "$WT" >/dev/null 2>&1 || rm -rf "$WT"
      else
        git -C "$PRIMARY_REPO" worktree remove "$WT" >/dev/null 2>&1 || git -C "$PRIMARY_REPO" worktree remove --force "$WT" >/dev/null 2>&1
      fi
    fi
    if [[ -n "$BRANCH" && "$DETACHED" != "true" ]]; then
      if [[ "$NO_MERGE" -eq 1 ]]; then
        git -C "$PRIMARY_REPO" branch -D "$BRANCH" >/dev/null 2>&1 || true
      else
        git -C "$PRIMARY_REPO" branch -d "$BRANCH" >/dev/null 2>&1 || git -C "$PRIMARY_REPO" branch -D "$BRANCH" >/dev/null 2>&1 || true
      fi
    fi
    REMOVED_WTS+=("$WT")
    herdr_lock_release "$META_LOCK"
    echo "CLEANED [$SLUG]: worktree & branch ${BRANCH:-detached}"
  fi
done

if [[ "$NEED_LAND_LOCK" -eq 1 && "$NO_MERGE" -eq 0 ]]; then
  herdr_lock_release "$LAND_LOCK"
fi

herdr_lock_acquire "$META_LOCK" 20 120
git -C "$PRIMARY_REPO" worktree prune >/dev/null 2>&1 || true
if [[ -n "$RUN_NS" ]]; then
  WORKTREES_ROOT=$(herdr_repo_worktrees_root "$PRIMARY_REPO")
  rmdir "$WORKTREES_ROOT/$RUN_NS" 2>/dev/null || true
fi
herdr_lock_release "$META_LOCK"

if (( ${#REMOVED_WTS[@]} > 0 )); then
  herdr_scrub_settings "${REMOVED_WTS[@]}"
else
  herdr_scrub_settings
fi

# Update parent Mission archive (clear closed workers so main-session stays accurate)
if [[ -n "$MISSION_ID" ]]; then
  MS_STR=$(IFS=,; echo "${MERGED_SLUGS[*]:-}")
  SUMM="Wave 已收割并关闭全部 Worker Tab"
  [[ -n "$MS_STR" ]] && SUMM="Wave 已合入 _mission (${MS_STR}) 并自动关闭 Worker Tab"
  "$SCRIPT_DIR/herdr-mission-update.sh" --mission "$MISSION_ID" --repo "$PRIMARY_REPO" \
    --status running --phase "wave_reaped" \
    --summary "$SUMM" --workers-json "[]" >/dev/null 2>&1 || true
fi
