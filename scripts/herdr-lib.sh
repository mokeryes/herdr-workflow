#!/usr/bin/env bash
# herdr-lib.sh — Shared concurrency, locking, Git, Mission registry & settings helpers (Herdr Workflow v3.0)
# Sourced by all herdr-mission-*.sh and herdr-wave-*.sh scripts.

if [[ -n "${_HERDR_LIB_LOADED:-}" ]]; then
  return 0
fi
_HERDR_LIB_LOADED=1

HERDR_SETTINGS_JSON="${HERDR_SETTINGS_JSON:-$HOME/.gemini/antigravity-cli/settings.json}"
HERDR_GLOBAL_DIR="${HERDR_GLOBAL_DIR:-$HOME/.gemini/antigravity-cli}"
HERDR_SETTINGS_LOCK="$HERDR_GLOBAL_DIR/.herdr-settings.lock"
HERDR_QUOTA_LOCK="$HERDR_GLOBAL_DIR/.herdr-quota.lock"
HERDR_QUOTA_LEASES="$HERDR_GLOBAL_DIR/herdr-quota-leases.json"

_HERDR_HELD_LOCKS=()

# --- Path & Git Discovery ---

herdr_git_common_dir() {
  local dir="${1:-$PWD}"
  local raw=""
  raw=$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
  if [[ -n "$raw" && -d "$raw" ]]; then
    (cd "$raw" && pwd -P)
    return 0
  fi
  raw=$(git -C "$dir" rev-parse --git-common-dir 2>/dev/null || true)
  if [[ -z "$raw" ]]; then
    echo "ERROR: Not inside a Git repository: $dir" >&2
    return 1
  fi
  if [[ "$raw" == /* ]]; then
    (cd "$raw" && pwd -P)
  else
    (cd "$dir" && cd "$raw" && pwd -P)
  fi
}

herdr_primary_repo() {
  local dir="${1:-$PWD}"
  local first_wt
  first_wt=$(git -C "$dir" worktree list --porcelain 2>/dev/null | awk '/^worktree /{sub(/^worktree /,""); print; exit}')
  if [[ -n "$first_wt" && -d "$first_wt" ]]; then
    (cd "$first_wt" && pwd -P)
    return 0
  fi
  local gdir
  gdir=$(herdr_git_common_dir "$dir") || return 1
  if [[ "$(basename "$gdir")" == ".git" ]]; then
    dirname "$gdir"
  else
    git -C "$dir" rev-parse --show-toplevel
  fi
}

herdr_state_dir() {
  local repo="${1:-$PWD}"
  local gdir
  gdir=$(herdr_git_common_dir "$repo") || return 1
  local hdir="$gdir/herdr"
  mkdir -p "$hdir/locks" "$hdir/missions" "$hdir/archive" "$hdir/scratch"
  printf '%s\n' "$hdir"
}

herdr_repo_worktrees_root() {
  local primary_repo="$1"
  local repo_name repo_parent
  repo_name="$(basename "$primary_repo")"
  repo_parent="$(dirname "$primary_repo")"
  local root="$repo_parent/.worktrees/$repo_name"
  mkdir -p "$root"
  printf '%s\n' "$root"
}

herdr_slugify() {
  tr '[:upper:]' '[:lower:]' <<< "$1" | sed -E 's/[^a-z0-9_-]+/-/g; s/^-+//; s/-+$//'
}

herdr_short_id() {
  python3 -c 'import secrets; print(secrets.token_hex(2))'
}

herdr_now_iso() {
  date -u +"%Y-%m-%dT%H:%M:%SZ"
}

# --- Canonical Model Resolution & Effort / Orchestrator Helpers ---

herdr_normalize_model() {
  # Normalizes display labels (including legacy "Gemini 4 ..." names) to canonical `agy models` IDs.
  # Already-canonical IDs and custom/unknown model names are passed through unchanged.
  local raw="$1"
  local trimmed lower
  trimmed=$(printf '%s' "$raw" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
  if [[ -z "$trimmed" ]]; then
    printf '%s\n' ""
    return 0
  fi
  lower=$(tr '[:upper:]' '[:lower:]' <<< "$trimmed" | sed -E 's/[[:space:]]+/ /g')
  case "$lower" in
    "gemini neon (low)"|"gemini 4 neon (low)")               printf '%s\n' "gemini-4-neon-low" ;;
    "gemini neon (medium)"|"gemini 4 neon (medium)")         printf '%s\n' "gemini-4-neon-medium" ;;
    "gemini neon (high)"|"gemini 4 neon (high)")             printf '%s\n' "gemini-4-neon-high" ;;
    "gemini neon (xhigh)"|"gemini 4 neon (xhigh)"|"gemini neon (extra)"|"gemini 4 neon (extra)")
                                                             printf '%s\n' "gemini-4-neon-xhigh" ;;
    "gemini helium (low)"|"gemini 4 helium (low)")           printf '%s\n' "gemini-helium-low" ;;
    "gemini helium (medium)"|"gemini 4 helium (medium)")     printf '%s\n' "gemini-helium-medium" ;;
    "gemini helium (high)"|"gemini 4 helium (high)")         printf '%s\n' "gemini-helium-high" ;;
    "gemini helium (xhigh)"|"gemini 4 helium (xhigh)"|"gemini helium (extra)"|"gemini 4 helium (extra)")
                                                             printf '%s\n' "gemini-helium-xhigh" ;;
    "gemini helium")                                         printf '%s\n' "gemini-helium" ;;
    "gemini carbon (low)"|"gemini 4 carbon (low)")           printf '%s\n' "gemini-4-carbon-low" ;;
    "gemini carbon (medium)"|"gemini 4 carbon (medium)")     printf '%s\n' "gemini-4-carbon-medium" ;;
    "gemini carbon (high)"|"gemini 4 carbon (high)")         printf '%s\n' "gemini-4-carbon-high" ;;
    "gemini hydrogen (low)"|"gemini 4 hydrogen (low)")       printf '%s\n' "gemini-4-hydrogen-low" ;;
    "gemini hydrogen (medium)"|"gemini 4 hydrogen (medium)") printf '%s\n' "gemini-4-hydrogen-medium" ;;
    "gemini hydrogen (high)"|"gemini 4 hydrogen (high)")     printf '%s\n' "gemini-4-hydrogen-high" ;;
    "gemini hydrogen (xhigh)"|"gemini 4 hydrogen (xhigh)"|"gemini hydrogen (extra)"|"gemini 4 hydrogen (extra)")
                                                             printf '%s\n' "gemini-4-hydrogen-xhigh" ;;
    "orchestrator (neon)")                                   printf '%s\n' "gemini-pro-orchestrator-neon" ;;
    "orchestrator (carbon)")                                 printf '%s\n' "gemini-pro-orchestrator" ;;
    "claude opus 5.5 (low)")                                 printf '%s\n' "claude-opus-5-5-low" ;;
    "claude opus 5.5 (medium)")                              printf '%s\n' "claude-opus-5-5-medium" ;;
    "claude opus 5.5 (high)")                                printf '%s\n' "claude-opus-5-5-high" ;;
    "claude sonnet 5.5 (low)")                               printf '%s\n' "claude-sonnet-5-5-low" ;;
    "claude sonnet 5.5 (medium)")                            printf '%s\n' "claude-sonnet-5-5-medium" ;;
    "claude sonnet 5.5 (high)")                              printf '%s\n' "claude-sonnet-5-5-high" ;;
    *)                                                       printf '%s\n' "$trimmed" ;;
  esac
}

herdr_model_is_3p() {
  local model="${1:-}"
  grep -qiE '(claude|gpt|openai)' <<< "$model"
}

herdr_model_supports_effort() {
  # Returns 0 only if standalone --effort is safe to pass with this model (not Orchestrator, and no effort suffix).
  local model="${1:-}"
  [[ -z "$model" ]] && return 1
  if grep -qi 'orchestrator' <<< "$model"; then
    return 1
  fi
  if grep -qiE '\((low|medium|high|xhigh|extra|max)\)$|-(low|medium|high|xhigh|max)$' <<< "$model"; then
    return 1
  fi
  return 0
}

herdr_orchestrator_settings_json() {
  # For Orchestrator sessions, pair top-tier planner with Gemini Helium (High) as fast executor without mutating settings.json.
  local model="${1:-}"
  local executor="${2:-gemini-helium-high}"
  local lower
  lower=$(tr '[:upper:]' '[:lower:]' <<< "$model")
  case "$lower" in
    gemini-pro-orchestrator-neon|"orchestrator (neon)")
      printf '{"orchestrator":{"planner":"gemini-4-neon-high","executor":"%s"}}\n' "$executor"
      ;;
    gemini-pro-orchestrator|"orchestrator (carbon)")
      printf '{"orchestrator":{"planner":"gemini-4-carbon-high","executor":"%s"}}\n' "$executor"
      ;;
    *)
      printf '%s\n' ""
      ;;
  esac
}

# --- POSIX Atomic mkdir Locks (macOS + Linux safe, stale-PID recovery) ---

herdr_lock_acquire() {
  local lock_dir="$1"
  local timeout_sec="${2:-30}"
  local stale_sec="${3:-300}"
  mkdir -p "$(dirname "$lock_dir")"

  local start_ep now_ep
  start_ep=$(date +%s)

  while true; do
    if mkdir "$lock_dir" 2>/dev/null; then
      printf '{"pid":%d,"ts":%d,"cmd":"%s"}\n' "$$" "$(date +%s)" "$(basename "${0:-sh}")" > "$lock_dir/owner.json" 2>/dev/null || true
      _HERDR_HELD_LOCKS+=("$lock_dir")
      return 0
    fi

    # Check for stale lock
    if [[ -f "$lock_dir/owner.json" ]]; then
      local owner_pid owner_ts
      owner_pid=$(jq -r '.pid // empty' "$lock_dir/owner.json" 2>/dev/null || true)
      owner_ts=$(jq -r '.ts // 0' "$lock_dir/owner.json" 2>/dev/null || echo 0)
      now_ep=$(date +%s)
      local is_stale=0
      if [[ -n "$owner_pid" ]] && ! kill -0 "$owner_pid" 2>/dev/null; then
        is_stale=1
      elif [[ "$owner_ts" -gt 0 && $(( now_ep - owner_ts )) -ge "$stale_sec" ]]; then
        is_stale=1
      fi
      if [[ "$is_stale" -eq 1 ]]; then
        rm -rf "$lock_dir" 2>/dev/null || true
        continue
      fi
    else
      # Directory created without owner.json; wait briefly then check mtime
      local dir_age
      dir_age=$(python3 -c 'import os,sys,time; p=sys.argv[1]; print(int(time.time()-os.path.getmtime(p)) if os.path.exists(p) else 0)' "$lock_dir" 2>/dev/null || echo 0)
      if [[ "$dir_age" -ge 15 ]]; then
        rm -rf "$lock_dir" 2>/dev/null || true
        continue
      fi
    fi

    now_ep=$(date +%s)
    if [[ $(( now_ep - start_ep )) -ge "$timeout_sec" ]]; then
      echo "ERROR: Timed out (${timeout_sec}s) waiting for lock: $lock_dir" >&2
      return 1
    fi
    sleep 0.1
  done
}

herdr_lock_release() {
  local lock_dir="$1"
  if [[ -d "$lock_dir" ]]; then
    local owner_pid
    owner_pid=$(jq -r '.pid // empty' "$lock_dir/owner.json" 2>/dev/null || true)
    if [[ -z "$owner_pid" || "$owner_pid" == "$$" ]]; then
      rm -rf "$lock_dir" 2>/dev/null || true
    fi
  fi
  local kept=()
  local l
  if (( ${#_HERDR_HELD_LOCKS[@]} > 0 )); then
    for l in "${_HERDR_HELD_LOCKS[@]}"; do
      if [[ -n "$l" && "$l" != "$lock_dir" ]]; then
        kept+=("$l")
      fi
    done
  fi
  if (( ${#kept[@]} > 0 )); then
    _HERDR_HELD_LOCKS=("${kept[@]}")
  else
    _HERDR_HELD_LOCKS=()
  fi
  return 0
}

herdr_release_all_locks() {
  local l
  if (( ${#_HERDR_HELD_LOCKS[@]} > 0 )); then
    for l in "${_HERDR_HELD_LOCKS[@]}"; do
      if [[ -n "$l" ]]; then
        herdr_lock_release "$l" || true
      fi
    done
  fi
  return 0
}

# --- Locked settings.json Pre-Trust & Scrubbing ---

herdr_pretrust_worktree() {
  local wt_path="$1"
  [[ -z "$wt_path" || ! -f "$HERDR_SETTINGS_JSON" ]] && return 0
  herdr_lock_acquire "$HERDR_SETTINGS_LOCK" 15 60 || return 0
  python3 - "$HERDR_SETTINGS_JSON" "$wt_path" << 'PY' || true
import json, os, sys, tempfile

path, wt = sys.argv[1], sys.argv[2]
try:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(0)

tw = data.get("trustedWorkspaces")
if not isinstance(tw, list):
    tw = []
if wt in tw:
    sys.exit(0)

tw.append(wt)
data["trustedWorkspaces"] = tw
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
PY
  herdr_lock_release "$HERDR_SETTINGS_LOCK"
}

herdr_scrub_settings() {
  [[ ! -f "$HERDR_SETTINGS_JSON" ]] && return 0
  herdr_lock_acquire "$HERDR_SETTINGS_LOCK" 15 60 || return 0
  python3 - "$HERDR_SETTINGS_JSON" "$@" << 'PY' || true
import json, os, sys, tempfile

path = sys.argv[1]
explicit = set(a for a in sys.argv[2:] if a)

try:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(0)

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
  herdr_lock_release "$HERDR_SETTINGS_LOCK"
}

# --- Global 3p Coding Slot Leases (Cross-Mission / Cross-Repo) ---

herdr_quota_slot_prune_and_count() {
  # Prints count of active 3p coding slots across the machine after pruning dead tabs/expired slots
  mkdir -p "$HERDR_GLOBAL_DIR"
  herdr_lock_acquire "$HERDR_QUOTA_LOCK" 10 60 || { echo 0; return 0; }
  local live_tabs_json="{}"
  if [[ "${HERDR_ENV:-}" == "1" ]] && command -v herdr >/dev/null 2>&1; then
    live_tabs_json=$(herdr tab list 2>/dev/null || echo '{}')
  fi
  local count
  count=$(LIVE_TABS="$live_tabs_json" python3 - "$HERDR_QUOTA_LEASES" << 'PY'
import json, os, sys, time, tempfile

path = sys.argv[1]
now = int(time.time())
try:
    raw = json.load(open(path, "r", encoding="utf-8")) if os.path.exists(path) else {}
except Exception:
    raw = {}
slots = raw.get("slots", []) if isinstance(raw, dict) else []

live_tabs = set()
have_herdr = False
try:
    lt = json.loads(os.environ.get("LIVE_TABS", "{}") or "{}")
    tabs = lt.get("result", {}).get("tabs")
    if isinstance(tabs, list):
        have_herdr = True
        for t in tabs:
            tid = t.get("tab_id")
            if tid:
                live_tabs.add(tid)
except Exception:
    pass

kept = []
for s in slots:
    if not isinstance(s, dict):
        continue
    exp = int(s.get("expires_at", 0) or 0)
    if exp > 0 and now >= exp:
        continue
    tid = s.get("tab_id") or ""
    if have_herdr and tid and tid not in live_tabs:
        continue
    kept.append(s)

if kept != slots:
    d = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(prefix=".qleases.", suffix=".tmp", dir=d)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump({"slots": kept, "updated_at": now}, f, indent=2)
    os.replace(tmp, path)

print(len(kept))
PY
)
  herdr_lock_release "$HERDR_QUOTA_LOCK"
  printf '%s\n' "${count:-0}"
}

herdr_quota_slot_try_acquire() {
  # Args: slot_id tab_id owner_desc ttl_sec max_slots
  local slot_id="$1" tab_id="${2:-}" owner="${3:-}" ttl="${4:-1800}" max_slots="${5:-1}"
  mkdir -p "$HERDR_GLOBAL_DIR"
  herdr_lock_acquire "$HERDR_QUOTA_LOCK" 10 60 || return 1
  local live_tabs_json="{}"
  if [[ "${HERDR_ENV:-}" == "1" ]] && command -v herdr >/dev/null 2>&1; then
    live_tabs_json=$(herdr tab list 2>/dev/null || echo '{}')
  fi
  local rc=0
  LIVE_TABS="$live_tabs_json" python3 - "$HERDR_QUOTA_LEASES" "$slot_id" "$tab_id" "$owner" "$ttl" "$max_slots" << 'PY' || rc=$?
import json, os, sys, time, tempfile

path, slot_id, tab_id, owner, ttl, max_slots = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5]), int(sys.argv[6])
now = int(time.time())
try:
    raw = json.load(open(path, "r", encoding="utf-8")) if os.path.exists(path) else {}
except Exception:
    raw = {}
slots = raw.get("slots", []) if isinstance(raw, dict) else []

live_tabs = set()
have_herdr = False
try:
    lt = json.loads(os.environ.get("LIVE_TABS", "{}") or "{}")
    tabs = lt.get("result", {}).get("tabs")
    if isinstance(tabs, list):
        have_herdr = True
        for t in tabs:
            tid = t.get("tab_id")
            if tid:
                live_tabs.add(tid)
except Exception:
    pass

kept = []
for s in slots:
    if not isinstance(s, dict):
        continue
    if s.get("slot_id") == slot_id:
        continue
    exp = int(s.get("expires_at", 0) or 0)
    if exp > 0 and now >= exp:
        continue
    tid = s.get("tab_id") or ""
    if have_herdr and tid and tid not in live_tabs:
        continue
    kept.append(s)

if len(kept) >= max_slots:
    sys.exit(1)

kept.append({
    "slot_id": slot_id,
    "tab_id": tab_id,
    "owner": owner,
    "acquired_at": now,
    "expires_at": now + ttl,
})
d = os.path.dirname(path)
fd, tmp = tempfile.mkstemp(prefix=".qleases.", suffix=".tmp", dir=d)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump({"slots": kept, "updated_at": now}, f, indent=2)
os.replace(tmp, path)
sys.exit(0)
PY
  herdr_lock_release "$HERDR_QUOTA_LOCK"
  return "$rc"
}

herdr_quota_slot_release() {
  local slot_id="$1"
  [[ -z "$slot_id" || ! -f "$HERDR_QUOTA_LEASES" ]] && return 0
  herdr_lock_acquire "$HERDR_QUOTA_LOCK" 10 60 || return 0
  python3 - "$HERDR_QUOTA_LEASES" "$slot_id" << 'PY' || true
import json, os, sys, time, tempfile

path, slot_id = sys.argv[1], sys.argv[2]
try:
    raw = json.load(open(path, "r", encoding="utf-8"))
except Exception:
    sys.exit(0)
slots = [s for s in raw.get("slots", []) if isinstance(s, dict) and s.get("slot_id") != slot_id]
d = os.path.dirname(path)
fd, tmp = tempfile.mkstemp(prefix=".qleases.", suffix=".tmp", dir=d)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump({"slots": slots, "updated_at": int(time.time())}, f, indent=2)
os.replace(tmp, path)
PY
  herdr_lock_release "$HERDR_QUOTA_LOCK"
}

# --- Write-Set Leases (Repo-Scoped, Target-Branch-Aware) ---

herdr_leases_check_and_set() {
  # Args: state_dir mission_id slug target_branch write_set_csv mode(check|register|release)
  # Emits JSON overlap summary to stdout
  local sdir="$1" mid="$2" slug="${3:-}" target="${4:-}" ws_csv="${5:-}" mode="${6:-check}"
  local lfile="$sdir/leases.json"
  python3 - "$lfile" "$mid" "$slug" "$target" "$ws_csv" "$mode" << 'PY'
import fnmatch, json, os, sys, tempfile, time

lfile, mid, slug, target, ws_csv, mode = sys.argv[1:7]
try:
    data = json.load(open(lfile, "r", encoding="utf-8")) if os.path.exists(lfile) else {}
except Exception:
    data = {}
leases = data.get("leases", {}) if isinstance(data, dict) else {}

def parse_patterns(csv):
    return [p.strip().rstrip("/") for p in csv.split(",") if p.strip()]

def patterns_overlap(a, b):
    if not a or not b:
        return False
    if a == b:
        return True
    if fnmatch.fnmatch(a, b) or fnmatch.fnmatch(b, a):
        return True
    if a.startswith(b + "/") or b.startswith(a + "/"):
        return True
    # Compare prefix before glob wildcards
    pa = a.split("*")[0].rstrip("/")
    pb = b.split("*")[0].rstrip("/")
    if pa and pb and (pa == pb or pa.startswith(pb + "/") or pb.startswith(pa + "/")):
        return True
    return False

if mode == "release":
    if mid in leases:
        del leases[mid]
        d = os.path.dirname(lfile)
        fd, tmp = tempfile.mkstemp(prefix=".leases.", suffix=".tmp", dir=d)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump({"leases": leases, "updated_at": int(time.time())}, f, ensure_ascii=False, indent=2)
        os.replace(tmp, lfile)
    print(json.dumps({"released": mid}))
    sys.exit(0)

new_pats = parse_patterns(ws_csv)
same_target = []
other_target = []

for other_id, info in leases.items():
    if other_id == mid or not isinstance(info, dict):
        continue
    other_pats = info.get("write_set", []) or []
    hits = []
    for p1 in new_pats:
        for p2 in other_pats:
            if patterns_overlap(p1, p2):
                hits.append(f"{p1} <-> {p2}")
    if hits:
        rec = {
            "mission_id": other_id,
            "slug": info.get("slug", other_id),
            "target_branch": info.get("target_branch", ""),
            "overlaps": sorted(set(hits))[:8],
        }
        if info.get("target_branch") == target and target:
            same_target.append(rec)
        else:
            other_target.append(rec)

if mode == "register":
    leases[mid] = {
        "mission_id": mid,
        "slug": slug,
        "target_branch": target,
        "write_set": new_pats,
        "updated_at": int(time.time()),
    }
    d = os.path.dirname(lfile)
    fd, tmp = tempfile.mkstemp(prefix=".leases.", suffix=".tmp", dir=d)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump({"leases": leases, "updated_at": int(time.time())}, f, ensure_ascii=False, indent=2)
    os.replace(tmp, lfile)

print(json.dumps({
    "same_target_overlaps": same_target,
    "other_target_overlaps": other_target,
}, ensure_ascii=False))
PY
}

# --- Mission Lookup & Atomic JSON Update ---

herdr_find_mission_file() {
  # Resolves a mission_id or slug in $sdir/missions/
  local sdir="$1" query="$2"
  local exact="$sdir/missions/${query}.json"
  if [[ -f "$exact" ]]; then
    printf '%s\n' "$exact"
    return 0
  fi
  local f found=""
  for f in "$sdir/missions"/*.json; do
    [[ -f "$f" ]] || continue
    local mid slug
    mid=$(jq -r '.mission_id // empty' "$f" 2>/dev/null || true)
    slug=$(jq -r '.slug // empty' "$f" 2>/dev/null || true)
    if [[ "$mid" == "$query" || "$slug" == "$query" ]]; then
      found="$f"
      break
    fi
  done
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
}

herdr_atomic_write_json() {
  local target_file="$1"
  local content="$2"
  local d tmp
  d="$(dirname "$target_file")"
  mkdir -p "$d"
  tmp=$(mktemp "$d/.tmp.XXXXXX")
  printf '%s\n' "$content" > "$tmp"
  mv "$tmp" "$target_file"
}

herdr_notify() {
  local title="$1" body="${2:-}" sound="${3:-done}"
  if [[ "${HERDR_ENV:-}" == "1" ]] && command -v herdr >/dev/null 2>&1; then
    herdr notification show "$title" --body "$body" --sound "$sound" >/dev/null 2>&1 || true
  fi
}

# --- Lazy GC for Missions Whose Lead Tab Was Manually Closed ---

herdr_gc_closed_missions() {
  # Safe lazy garbage collector:
  # - landed mission whose lead_tab_id is no longer alive -> remove _mission WT, delete mission/* branch, scrub settings, archive JSON
  # - branch_ready mission whose lead_tab_id is no longer alive -> if WT clean, remove WT (KEEP deliverable branch!), scrub settings, archive JSON
  # - active mission whose lead_tab_id disappeared -> mark status=abandoned, release leases (DO NOT delete worktree or branch!)
  local repo="$1"
  [[ "${HERDR_ENV:-}" != "1" ]] && return 0
  command -v herdr >/dev/null 2>&1 || return 0

  local primary_repo sdir
  primary_repo=$(herdr_primary_repo "$repo" 2>/dev/null) || return 0
  sdir=$(herdr_state_dir "$primary_repo" 2>/dev/null) || return 0

  # Quick check if any missions exist
  local any_file=""
  for any_file in "$sdir/missions"/*.json; do
    [[ -f "$any_file" ]] && break
    any_file=""
  done
  [[ -z "$any_file" ]] && return 0

  local tabs_json
  tabs_json=$(herdr tab list 2>/dev/null || true)
  [[ -z "$tabs_json" ]] && return 0
  # Verify tabs_json actually has a tabs array
  if ! jq -e '.result.tabs | type == "array"' <<< "$tabs_json" >/dev/null 2>&1; then
    return 0
  fi

  local meta_lock="$sdir/locks/git-meta.lock"
  herdr_lock_acquire "$meta_lock" 15 120 || return 0

  local cleaned_wts=()
  local f
  for f in "$sdir/missions"/*.json; do
    [[ -f "$f" ]] || continue
    local mid slug status tab_id wt branch delivery
    mid=$(jq -r '.mission_id // empty' "$f" 2>/dev/null || true)
    slug=$(jq -r '.slug // empty' "$f" 2>/dev/null || true)
    status=$(jq -r '.status // empty' "$f" 2>/dev/null || true)
    tab_id=$(jq -r '.lead_tab_id // empty' "$f" 2>/dev/null || true)
    wt=$(jq -r '.worktree // empty' "$f" 2>/dev/null || true)
    branch=$(jq -r '.branch // empty' "$f" 2>/dev/null || true)
    delivery=$(jq -r '.delivery_mode // "merge"' "$f" 2>/dev/null || true)

    [[ -z "$tab_id" || "$tab_id" == "null" ]] && continue
    [[ "$status" == "queued" ]] && continue

    # Check if tab_id is alive
    if jq -e --arg tid "$tab_id" '.result.tabs[] | select(.tab_id == $tid)' <<< "$tabs_json" >/dev/null 2>&1; then
      continue
    fi

    # Tab is closed!
    if [[ "$status" == "landed" ]]; then
      if [[ -n "$wt" && -d "$wt" ]]; then
        git -C "$primary_repo" worktree remove "$wt" >/dev/null 2>&1 || git -C "$primary_repo" worktree remove --force "$wt" >/dev/null 2>&1 || rm -rf "$wt"
        cleaned_wts+=("$wt")
      fi
      # Clean up parent run folder if empty
      if [[ -n "$wt" ]]; then
        rmdir "$(dirname "$wt")" 2>/dev/null || true
      fi
      if [[ "$branch" == mission/* ]]; then
        git -C "$primary_repo" branch -D "$branch" >/dev/null 2>&1 || true
      fi
      herdr_leases_check_and_set "$sdir" "$mid" "" "" "" "release" >/dev/null 2>&1 || true
      local archived_json
      archived_json=$(jq --arg now "$(herdr_now_iso)" '.status = "cleaned" | .cleaned_at = $now | .cleaned_reason = "tab_closed_gc"' "$f")
      herdr_atomic_write_json "$sdir/archive/${mid}.json" "$archived_json"
      rm -f "$f"
    elif [[ "$status" == "branch_ready" ]]; then
      # Deliverable is the branch itself! Only remove worktree if clean; NEVER delete the branch!
      local wt_dirty=""
      if [[ -n "$wt" && -d "$wt" ]]; then
        wt_dirty=$(git -C "$wt" status --porcelain 2>/dev/null || true)
      fi
      if [[ -z "$wt_dirty" ]]; then
        if [[ -n "$wt" && -d "$wt" ]]; then
          git -C "$primary_repo" worktree remove "$wt" >/dev/null 2>&1 || true
          cleaned_wts+=("$wt")
          rmdir "$(dirname "$wt")" 2>/dev/null || true
        fi
        herdr_leases_check_and_set "$sdir" "$mid" "" "" "" "release" >/dev/null 2>&1 || true
        local archived_json
        archived_json=$(jq --arg now "$(herdr_now_iso)" '.status = "cleaned" | .cleaned_at = $now | .cleaned_reason = "branch_tab_closed_gc_kept_branch"' "$f")
        herdr_atomic_write_json "$sdir/archive/${mid}.json" "$archived_json"
        rm -f "$f"
      else
        local upd
        upd=$(jq --arg now "$(herdr_now_iso)" '.tab_closed = true | .updated_at = $now | .summary = "Lead Tab 已关闭但工作区有未提交改动（已保留现场）"' "$f")
        herdr_atomic_write_json "$f" "$upd"
      fi
    elif [[ "$status" != "abandoned" ]]; then
      # Active/blocked/ready_to_land tab disappeared unexpectedly: DO NOT delete worktree/branch, release leases
      herdr_leases_check_and_set "$sdir" "$mid" "" "" "" "release" >/dev/null 2>&1 || true
      local upd
      upd=$(jq --arg now "$(herdr_now_iso)" '.status = "abandoned" | .tab_closed = true | .updated_at = $now' "$f")
      herdr_atomic_write_json "$f" "$upd"
    fi
  done

  if (( ${#cleaned_wts[@]} > 0 )); then
    git -C "$primary_repo" worktree prune >/dev/null 2>&1 || true
  fi
  herdr_lock_release "$meta_lock"

  if (( ${#cleaned_wts[@]} > 0 )); then
    herdr_scrub_settings "${cleaned_wts[@]}" >/dev/null 2>&1 || true
  fi
}
