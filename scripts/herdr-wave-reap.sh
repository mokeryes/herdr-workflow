#!/usr/bin/env bash
# herdr-wave-reap.sh — Atomic merge, Tab close, Worktree/Branch cleanup & settings.json scrubber (v2.3)
# Usage:
#   herdr-wave-reap.sh --state <wave_state.json> [--slugs a,b] [--no-merge] [--keep-tabs]
#   herdr-wave-reap.sh --prune-stale-settings
set -euo pipefail

STATE_FILE=""
SLUGS_FILTER=""
NO_MERGE=0
KEEP_TABS=0
PRUNE_ONLY=0
SETTINGS_JSON="$HOME/.gemini/antigravity-cli/settings.json"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --state)                STATE_FILE="$2"; shift 2 ;;
    --slugs)                SLUGS_FILTER="$2"; shift 2 ;;
    --no-merge)             NO_MERGE=1; shift 1 ;;
    --keep-tabs)            KEEP_TABS=1; shift 1 ;;
    --prune-stale-settings) PRUNE_ONLY=1; shift 1 ;;
    -h|--help)
      sed -n '2,6p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

scrub_settings() {
  local extra_remove=("$@")
  [[ ! -f "$SETTINGS_JSON" ]] && return 0

  python3 - "$SETTINGS_JSON" "${extra_remove[@]}" << 'PY'
import json, os, sys, tempfile

path = sys.argv[1]
explicit = set(sys.argv[2:])

with open(path, "r", encoding="utf-8") as f:
    data = json.load(f)

tw = data.get("trustedWorkspaces")
if not isinstance(tw, list):
    print("trustedWorkspaces: not present")
    sys.exit(0)

kept = []
removed = []
for entry in tw:
    if entry in explicit:
        removed.append(entry)
    elif "/.worktrees/" in entry and not os.path.exists(entry):
        removed.append(entry)
    else:
        kept.append(entry)

if removed:
    data["trustedWorkspaces"] = kept
    d = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(prefix=".settings.", suffix=".tmp", dir=d)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as out:
            json.dump(data, out, ensure_ascii=False, indent=2)
            out.write("\n")
        os.replace(tmp, path)
    except Exception:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise

print(f"settings.json scrubbed: removed={len(removed)}, remaining={len(kept)}")
PY
}

if [[ "$PRUNE_ONLY" -eq 1 ]]; then
  scrub_settings
  exit 0
fi

if [[ -z "$STATE_FILE" || ! -f "$STATE_FILE" ]]; then
  echo "ERROR: --state <wave_state.json> or --prune-stale-settings is required" >&2
  exit 2
fi

REPO=$(jq -r '.repo' "$STATE_FILE")
COUNT=$(jq '.workers | length' "$STATE_FILE")
REMOVED_WTS=()

match_slug() {
  local s="$1"
  [[ -z "$SLUGS_FILTER" ]] && return 0
  grep -Eq "(^|,)${s}(,|$)" <<< "$SLUGS_FILTER"
}

for (( i=0; i<COUNT; i++ )); do
  SLUG=$(jq -r ".workers[$i].slug" "$STATE_FILE")
  match_slug "$SLUG" || continue

  BRANCH=$(jq -r ".workers[$i].branch" "$STATE_FILE")
  WT=$(jq -r ".workers[$i].worktree" "$STATE_FILE")
  NO_WT=$(jq -r ".workers[$i].no_worktree" "$STATE_FILE")
  TAB_ID=$(jq -r ".workers[$i].tab_id" "$STATE_FILE")

  if [[ "$NO_MERGE" -eq 0 && "$NO_WT" != "true" ]]; then
    if [[ -n "$(git -C "$WT" status -s 2>/dev/null || true)" ]]; then
      echo "SKIP [$SLUG]: worktree is dirty ($WT); resolve or use --no-merge" >&2
      continue
    fi
    if ! git -C "$REPO" merge --no-ff "$BRANCH" -m "merge: $BRANCH"; then
      echo "CONFLICT [$SLUG]: merge failed; aborting merge and keeping Tab $TAB_ID / Worktree $WT intact" >&2
      git -C "$REPO" merge --abort >/dev/null 2>&1 || true
      continue
    fi
    echo "MERGED [$SLUG] <- $BRANCH"
  fi

  if [[ "$KEEP_TABS" -eq 1 ]]; then
    echo "KEPT_TAB [$SLUG]: $TAB_ID (worktree $WT preserved for inspection; run with --no-merge later to clean up)"
    continue
  fi

  if [[ -n "$TAB_ID" && "$TAB_ID" != "null" ]]; then
    herdr tab close "$TAB_ID" >/dev/null 2>&1 || true
    echo "CLOSED_TAB [$SLUG]: $TAB_ID"
  fi

  if [[ "$NO_WT" != "true" ]]; then
    if [[ -d "$WT" ]]; then
      if [[ "$NO_MERGE" -eq 1 ]]; then
        git -C "$REPO" worktree remove --force "$WT" >/dev/null 2>&1 || rm -rf "$WT"
      else
        git -C "$REPO" worktree remove "$WT" >/dev/null 2>&1 || git -C "$REPO" worktree remove --force "$WT" >/dev/null 2>&1
      fi
    fi
    if [[ "$NO_MERGE" -eq 1 ]]; then
      git -C "$REPO" branch -D "$BRANCH" >/dev/null 2>&1 || true
    else
      git -C "$REPO" branch -d "$BRANCH" >/dev/null 2>&1 || true
    fi
    REMOVED_WTS+=("$WT")
    echo "CLEANED [$SLUG]: worktree & branch $BRANCH"
  fi
done

git -C "$REPO" worktree prune >/dev/null 2>&1 || true
if (( ${#REMOVED_WTS[@]} > 0 )); then
  scrub_settings "${REMOVED_WTS[@]}"
else
  scrub_settings
fi
