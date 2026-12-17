#!/usr/bin/env bash
# herdr-mission-clean.sh — Post-review Mission cleanup & lazy GC (Herdr Workflow v3.0)
# Usage:
#   herdr-mission-clean.sh [--repo <path>] <id-or-slug> [--keep-branch] [--force]
#   herdr-mission-clean.sh [--repo <path>] --all-landed
#   herdr-mission-clean.sh [--repo <path>] --gc
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./herdr-lib.sh
source "$SCRIPT_DIR/herdr-lib.sh"

REPO="${HERDR_REPO:-$PWD}"
TARGET_QUERY=""
ALL_LANDED=0
GC_ONLY=0
KEEP_BRANCH=0
FORCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)        REPO="$2"; shift 2 ;;
    --mission)     TARGET_QUERY="$2"; shift 2 ;;
    --all-landed)  ALL_LANDED=1; shift 1 ;;
    --gc)          GC_ONLY=1; shift 1 ;;
    --keep-branch) KEEP_BRANCH=1; shift 1 ;;
    --force)       FORCE=1; shift 1 ;;
    -h|--help)
      sed -n '2,6p' "$0"
      exit 0
      ;;
    -*) echo "Unknown arg: $1" >&2; exit 2 ;;
    *)
      if [[ -z "$TARGET_QUERY" ]]; then
        TARGET_QUERY="$1"; shift 1
      else
        echo "Unexpected arg: $1" >&2; exit 2
      fi
      ;;
  esac
done

PRIMARY_REPO=$(herdr_primary_repo "$REPO")
SDIR=$(herdr_state_dir "$PRIMARY_REPO")
META_LOCK="$SDIR/locks/git-meta.lock"
trap herdr_release_all_locks EXIT

# Always run safe lazy GC first
herdr_gc_closed_missions "$PRIMARY_REPO" || true

if [[ "$GC_ONLY" -eq 1 ]]; then
  echo "GC complete."
  exit 0
fi

if [[ "$ALL_LANDED" -eq 0 && -z "$TARGET_QUERY" ]]; then
  echo "ERROR: Specify <mission-id-or-slug>, --all-landed, or --gc" >&2
  exit 2
fi

clean_one() {
  local mfile="$1"
  local mid slug status tab_id wt branch delivery
  mid=$(jq -r '.mission_id' "$mfile")
  slug=$(jq -r '.slug' "$mfile")
  status=$(jq -r '.status' "$mfile")
  tab_id=$(jq -r '.lead_tab_id // empty' "$mfile")
  wt=$(jq -r '.worktree // empty' "$mfile")
  branch=$(jq -r '.branch // empty' "$mfile")
  delivery=$(jq -r '.delivery_mode // "merge"' "$mfile")

  if [[ "$FORCE" -eq 0 && "$status" != "landed" && "$status" != "branch_ready" && "$status" != "abandoned" && "$status" != "queued" ]]; then
    echo "SKIP [$slug]: status=$status is still active; pass --force to abort and clean" >&2
    return 0
  fi

  # For branch_ready, preserve deliverable branch by default unless explicitly --force without --keep-branch
  local del_branch=1
  if [[ "$KEEP_BRANCH" -eq 1 ]]; then
    del_branch=0
  elif [[ "$delivery" == "branch" && "$status" != "landed" && "$FORCE" -eq 0 ]]; then
    del_branch=0
  fi

  # Check dirty worktree if not forced
  if [[ "$FORCE" -eq 0 && -n "$wt" && -d "$wt" && -n "$(git -C "$wt" status --porcelain 2>/dev/null || true)" ]]; then
    echo "SKIP [$slug]: worktree has uncommitted changes ($wt); commit or pass --force" >&2
    return 0
  fi

  local self_tab=0
  if [[ -n "$tab_id" && "$tab_id" != "null" && "$tab_id" == "${HERDR_TAB_ID:-}" ]]; then
    self_tab=1
  fi

  # Close Lead Tab first (if not self) so shell exits cleanly before removing cwd
  if [[ "$self_tab" -eq 0 && -n "$tab_id" && "$tab_id" != "null" && "${HERDR_ENV:-}" == "1" ]] && command -v herdr >/dev/null 2>&1; then
    herdr tab close "$tab_id" >/dev/null 2>&1 || true
    echo "CLOSED_LEAD_TAB [$slug]: $tab_id"
  fi

  herdr_lock_acquire "$META_LOCK" 20 120
  local removed_wt=""
  if [[ -n "$wt" && -d "$wt" ]]; then
    if [[ "$FORCE" -eq 1 ]]; then
      git -C "$PRIMARY_REPO" worktree remove --force "$wt" >/dev/null 2>&1 || rm -rf "$wt"
    else
      git -C "$PRIMARY_REPO" worktree remove "$wt" >/dev/null 2>&1 || git -C "$PRIMARY_REPO" worktree remove --force "$wt" >/dev/null 2>&1
    fi
    removed_wt="$wt"
    rmdir "$(dirname "$wt")" 2>/dev/null || true
  fi

  if [[ "$del_branch" -eq 1 && -n "$branch" ]]; then
    git -C "$PRIMARY_REPO" branch -D "$branch" >/dev/null 2>&1 || true
  fi

  herdr_leases_check_and_set "$SDIR" "$mid" "" "" "" "release" >/dev/null 2>&1 || true

  local archived_json
  archived_json=$(jq --arg now "$(herdr_now_iso)" --argjson kb "$( [[ "$del_branch" -eq 0 ]] && echo true || echo false )" \
    '.status = "cleaned" | .cleaned_at = $now | .cleaned_reason = "explicit_clean" | .branch_kept = $kb' "$mfile")
  herdr_atomic_write_json "$SDIR/archive/${mid}.json" "$archived_json"
  rm -f "$mfile"
  git -C "$PRIMARY_REPO" worktree prune >/dev/null 2>&1 || true
  herdr_lock_release "$META_LOCK"

  if [[ -n "$removed_wt" ]]; then
    herdr_scrub_settings "$removed_wt" >/dev/null 2>&1 || true
  else
    herdr_scrub_settings >/dev/null 2>&1 || true
  fi

  echo "CLEANED [$slug] (id=$mid, branch_kept=$( [[ "$del_branch" -eq 0 ]] && echo true || echo false ))"

  if [[ "$self_tab" -eq 1 && "${HERDR_ENV:-}" == "1" ]] && command -v herdr >/dev/null 2>&1; then
    (sleep 1; herdr tab close "$tab_id" >/dev/null 2>&1 || true) >/dev/null 2>&1 &
  fi
}

if [[ "$ALL_LANDED" -eq 1 ]]; then
  FOUND=0
  for f in "$SDIR/missions"/*.json; do
    [[ -f "$f" ]] || continue
    ST=$(jq -r '.status // empty' "$f" 2>/dev/null || true)
    if [[ "$ST" == "landed" ]]; then
      FOUND=1
      clean_one "$f"
    fi
  done
  if [[ "$FOUND" -eq 0 ]]; then
    echo "No landed missions pending cleanup."
  fi
else
  MF=$(herdr_find_mission_file "$SDIR" "$TARGET_QUERY" || true)
  if [[ -z "$MF" || ! -f "$MF" ]]; then
    echo "ERROR: Active mission not found: $TARGET_QUERY" >&2
    exit 1
  fi
  clean_one "$MF"
fi
