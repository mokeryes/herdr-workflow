#!/usr/bin/env bash
# herdr-wave-start.sh — Concurrency-safe Batch Worktree + Explicit Herdr agy Tab launcher (Herdr Workflow v3.0)
# Usage:
#   herdr-wave-start.sh --manifest <wave_manifest.json> --state <wave_state.json> [--allow-dirty]
#
# Manifest JSON schema:
# {
#   "repo": "/abs/path/to/_mission_or_repo",
#   "base_branch": "mission/a1b2-auth",
#   "mission_id": "m-a1b2-auth",               # optional; defaults to $HERDR_MISSION_ID
#   "scratch_dir": "/abs/path/to/scratch/wave1",
#   "tasks": [
#     {
#       "slug": "auth-api",
#       "brief": "/abs/path/to/auth-api.brief.md",
#       "tier": "L2",                          # L1|L2|L3|L4
#       "model": "gemini-helium-xhigh",        # optional (canonical ID or display label)
#       "effort": "high",                      # optional (ignored if model encodes effort or is Orchestrator)
#       "mode": "auto",                        # auto|plan|accept-edits
#       "timeout": "15m",                      # optional
#       "launch_mode": "interactive",          # interactive (default) | headless
#       "no_worktree": false                   # true -> lightweight detached-HEAD read-only snapshot worktree
#     }
#   ]
# }
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./herdr-lib.sh
source "$SCRIPT_DIR/herdr-lib.sh"

MANIFEST=""
STATE_OUT=""
ALLOW_DIRTY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --manifest)    MANIFEST="$2"; shift 2 ;;
    --state)       STATE_OUT="$2"; shift 2 ;;
    --allow-dirty) ALLOW_DIRTY=1; shift 1 ;;
    -h|--help)
      sed -n '2,25p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$MANIFEST" || ! -f "$MANIFEST" ]]; then
  echo "ERROR: --manifest <file> is required and must exist" >&2
  exit 2
fi
if [[ "${HERDR_ENV:-}" != "1" || -z "${HERDR_WORKSPACE_ID:-}" ]]; then
  echo "ERROR: Must run inside a Herdr-managed terminal (HERDR_ENV=1)" >&2
  exit 1
fi

parse_duration_sec() {
  local raw="${1:-15m}"
  if [[ "$raw" =~ ^([0-9]+)h$ ]]; then
    echo $(( BASH_REMATCH[1] * 3600 ))
  elif [[ "$raw" =~ ^([0-9]+)m$ ]]; then
    echo $(( BASH_REMATCH[1] * 60 ))
  elif [[ "$raw" =~ ^([0-9]+)s?$ ]]; then
    echo "${BASH_REMATCH[1]}"
  else
    echo 900
  fi
}

# 1. Pre-flight quota check (3p gate + global slots)
QUOTA_JSON=$("$SCRIPT_DIR/herdr-quota-check.sh" 2>/dev/null || echo '{"3p_zone":"red"}')
P3_ZONE=$(jq -r '.["3p_zone"] // "red"' <<< "$QUOTA_JSON")

REPO=$(jq -r '.repo' "$MANIFEST")
BASE_BRANCH=$(jq -r '.base_branch // empty' "$MANIFEST")
SCRATCH_DIR=$(jq -r '.scratch_dir' "$MANIFEST")
MANIFEST_MID=$(jq -r '.mission_id // empty' "$MANIFEST")
MISSION_ID="${MANIFEST_MID:-${HERDR_MISSION_ID:-}}"

mkdir -p "$SCRATCH_DIR"
[[ -z "$STATE_OUT" ]] && STATE_OUT="$SCRATCH_DIR/wave_state.json"

PRIMARY_REPO=$(herdr_primary_repo "$REPO")
SDIR=$(herdr_state_dir "$PRIMARY_REPO")
WORKTREES_ROOT=$(herdr_repo_worktrees_root "$PRIMARY_REPO")
META_LOCK="$SDIR/locks/git-meta.lock"

# Resolve mission slug & namespace
MISSION_SLUG=""
if [[ -n "$MISSION_ID" ]]; then
  MFILE=$(herdr_find_mission_file "$SDIR" "$MISSION_ID" || true)
  if [[ -n "$MFILE" && -f "$MFILE" ]]; then
    MISSION_SLUG=$(jq -r '.slug // empty' "$MFILE")
    if [[ -z "$BASE_BRANCH" ]]; then
      BASE_BRANCH=$(jq -r '.branch // empty' "$MFILE")
    fi
  fi
fi

if [[ -z "$BASE_BRANCH" ]]; then
  BASE_BRANCH=$(git -C "$REPO" branch --show-current 2>/dev/null || echo "main")
fi

# Baseline hygiene check: verify target repo/worktree is clean when launching coding tasks
HAS_CODING=$(jq '[.tasks[] | ((.mode // (if .tier == "L4" then "plan" else "auto" end)) != "plan")] | any' "$MANIFEST")
if [[ "$HAS_CODING" == "true" && "$ALLOW_DIRTY" -eq 0 ]]; then
  if [[ -n "$(git -C "$REPO" status --porcelain 2>/dev/null || true)" ]]; then
    echo "ERROR: Base repo/worktree has uncommitted changes ($REPO). Commit changes first or pass --allow-dirty." >&2
    exit 1
  fi
fi

RUN_SHORT=$(herdr_short_id)
if [[ -n "$MISSION_SLUG" ]]; then
  RUN_NS="${MISSION_SLUG}-${RUN_SHORT}"
else
  RUN_NS="w-${RUN_SHORT}"
fi

BASE_SHA=$(git -C "$REPO" rev-parse "$BASE_BRANCH")

# Validate 3p zone rules (hard errors on red/yellow violations or >1 coding in manifest)
python3 - "$MANIFEST" "$P3_ZONE" << 'PY'
import json, sys

m = json.load(open(sys.argv[1]))
zone = sys.argv[2]
p3_coding = 0
p3_readonly = 0
for t in m.get("tasks", []):
    model = (t.get("model") or "").lower()
    mode = (t.get("mode") or ("plan" if t.get("tier") == "L4" else "auto")).lower()
    if not any(k in model for k in ("claude", "gpt", "openai")):
        continue
    if mode == "plan":
        p3_readonly += 1
    else:
        p3_coding += 1

if zone == "red" and (p3_coding > 0 or p3_readonly > 0):
    print(f"ERROR: 3p quota zone is RED; refusing {p3_coding} coding + {p3_readonly} readonly 3p tasks. Switch to Gemini bucket.", file=sys.stderr)
    sys.exit(1)
if zone == "yellow" and p3_coding > 0:
    print(f"ERROR: 3p quota zone is YELLOW; 3p coding tasks are forbidden (found {p3_coding}). Switch coding workers to gemini-4-neon-high or gemini-helium-xhigh.", file=sys.stderr)
    sys.exit(1)
if zone == "green" and p3_coding > 1:
    print(f"ERROR: 3p coding concurrency limit exceeded (max 1 per wave, found {p3_coding}).", file=sys.stderr)
    sys.exit(1)
PY

# Transactional rollback tracking
RB_TABS=()
RB_WTS=()
RB_BRANCHES=()
RB_SLOTS=()
COMMITTED=0

rollback_wave_start() {
  local ec=$?
  if [[ "$COMMITTED" -eq 0 && "$ec" -ne 0 ]]; then
    local x
    for x in "${RB_TABS[@]:-}"; do
      [[ -n "$x" ]] && herdr tab close "$x" >/dev/null 2>&1 || true
    done
    for x in "${RB_WTS[@]:-}"; do
      if [[ -n "$x" && -d "$x" ]]; then
        git -C "$PRIMARY_REPO" worktree remove --force "$x" >/dev/null 2>&1 || rm -rf "$x"
      fi
    done
    rmdir "$WORKTREES_ROOT/$RUN_NS" 2>/dev/null || true
    for x in "${RB_BRANCHES[@]:-}"; do
      [[ -n "$x" ]] && git -C "$PRIMARY_REPO" branch -D "$x" >/dev/null 2>&1 || true
    done
    for x in "${RB_SLOTS[@]:-}"; do
      [[ -n "$x" ]] && herdr_quota_slot_release "$x" >/dev/null 2>&1 || true
    done
  fi
  herdr_release_all_locks
  return "$ec"
}
trap rollback_wave_start EXIT

WORKERS_JSON="[]"
TASK_COUNT=$(jq '.tasks | length' "$MANIFEST")
CREATED_INTERACTIVE=()

for (( i=0; i<TASK_COUNT; i++ )); do
  TASK=$(jq -c ".tasks[$i]" "$MANIFEST")
  RAW_SLUG=$(jq -r '.slug' <<< "$TASK")
  SLUG=$(herdr_slugify "$RAW_SLUG")
  [[ -z "$SLUG" ]] && SLUG="task-$i"
  BRIEF=$(jq -r '.brief' <<< "$TASK")
  TIER=$(jq -r '.tier // "L2"' <<< "$TASK")
  LAUNCH_MODE=$(jq -r '.launch_mode // "interactive"' <<< "$TASK")
  NO_WT=$(jq -r '.no_worktree // false' <<< "$TASK")

  case "$TIER" in
    L1) DEF_MODEL="gemini-helium-high";   DEF_EFFORT=""; DEF_MODE="auto"; DEF_TIMEOUT="8m"  ;;
    L2) DEF_MODEL="gemini-helium-xhigh";  DEF_EFFORT=""; DEF_MODE="auto"; DEF_TIMEOUT="15m" ;;
    L3) DEF_MODEL="gemini-4-neon-high";   DEF_EFFORT=""; DEF_MODE="auto"; DEF_TIMEOUT="25m" ;;
    L4) DEF_MODEL="gemini-4-carbon-high"; DEF_EFFORT=""; DEF_MODE="plan"; DEF_TIMEOUT="10m" ;;
    *)  DEF_MODEL="gemini-helium-xhigh";  DEF_EFFORT=""; DEF_MODE="auto"; DEF_TIMEOUT="15m" ;;
  esac

  RAW_MODEL=$(jq -r --arg d "$DEF_MODEL" '.model // $d' <<< "$TASK")
  MODEL=$(herdr_normalize_model "$RAW_MODEL")
  EFFORT=$(jq -r --arg d "$DEF_EFFORT" '.effort // $d' <<< "$TASK")
  MODE=$(jq -r --arg d "$DEF_MODE" '.mode // $d' <<< "$TASK")
  TIMEOUT=$(jq -r --arg d "$DEF_TIMEOUT" '.timeout // $d' <<< "$TASK")
  TIMEOUT_SEC=$(parse_duration_sec "$TIMEOUT")

  if [[ ! -f "$BRIEF" ]]; then
    echo "ERROR: Brief file missing for task $SLUG: $BRIEF" >&2
    exit 1
  fi

  BUCKET="gemini"
  QUOTA_SLOT_ID=""
  DOWNGRADED_REASON=""
  if herdr_model_is_3p "$MODEL"; then
    BUCKET="3p"
  fi

  # Namespaced Worktree & Branch (zero cross-mission collision)
  WT_PATH="$WORKTREES_ROOT/${RUN_NS}/${SLUG}"
  DETACHED_SNAPSHOT="false"
  if [[ "$NO_WT" == "true" ]]; then
    # v3.0 fix: detached-HEAD read-only snapshot worktree eliminates torn reads during concurrent merges!
    DETACHED_SNAPSHOT="true"
    BRANCH=""
    herdr_lock_acquire "$META_LOCK" 30 180
    mkdir -p "$(dirname "$WT_PATH")"
    if [[ -d "$WT_PATH" ]]; then
      echo "ERROR: Snapshot worktree path already exists: $WT_PATH" >&2
      exit 1
    fi
    git -C "$PRIMARY_REPO" worktree add --detach "$WT_PATH" "$BASE_SHA" >/dev/null
    RB_WTS+=("$WT_PATH")
    herdr_lock_release "$META_LOCK"
  else
    BRANCH="herdr/${RUN_NS}/${SLUG}"
    herdr_lock_acquire "$META_LOCK" 30 180
    mkdir -p "$(dirname "$WT_PATH")"
    if [[ -d "$WT_PATH" ]]; then
      echo "ERROR: Worktree path already exists: $WT_PATH" >&2
      exit 1
    fi
    git -C "$PRIMARY_REPO" worktree add -b "$BRANCH" "$WT_PATH" "$BASE_SHA" >/dev/null
    RB_WTS+=("$WT_PATH")
    RB_BRANCHES+=("$BRANCH")
    herdr_lock_release "$META_LOCK"
  fi

  herdr_pretrust_worktree "$WT_PATH"

  # Tab label: <mission_slug>/<worker_slug> inside Mission for instant visual grouping
  if [[ -n "$MISSION_SLUG" ]]; then
    TAB_LABEL="${MISSION_SLUG}/${SLUG}"
  else
    TAB_LABEL="${SLUG}"
  fi

  TAB_JSON=$(herdr tab create \
    --workspace "$HERDR_WORKSPACE_ID" \
    --cwd "$WT_PATH" \
    --label "$TAB_LABEL" \
    --env "HERDR_ROLE=wave_worker" \
    --env "HERDR_MISSION_ID=${MISSION_ID}" \
    --env "HERDR_REPO=${PRIMARY_REPO}" \
    --no-focus)
  TAB_ID=$(jq -r '.result.tab.tab_id' <<< "$TAB_JSON")
  PANE_ID=$(jq -r '.result.root_pane.pane_id' <<< "$TAB_JSON")
  RB_TABS+=("$TAB_ID")

  # Global 3p coding slot enforcement across ALL concurrent Missions!
  if [[ "$BUCKET" == "3p" && "$MODE" != "plan" ]]; then
    SLOT_CANDIDATE="${RUN_NS}:${SLUG}"
    if herdr_quota_slot_try_acquire "$SLOT_CANDIDATE" "$TAB_ID" "${MISSION_ID:-standalone}/${SLUG}" "$(( TIMEOUT_SEC + 300 ))" 1; then
      QUOTA_SLOT_ID="$SLOT_CANDIDATE"
      RB_SLOTS+=("$QUOTA_SLOT_ID")
    else
      # Another Mission already holds the global 3p coding slot: gracefully fall back to Gemini Neon High!
      MODEL="gemini-4-neon-high"
      BUCKET="gemini"
      DOWNGRADED_REASON="global_3p_slot_busy"
    fi
  fi

  DONE_FILE="$SCRATCH_DIR/${SLUG}.done.json"
  RESULT_FILE="$SCRATCH_DIR/${SLUG}.result.json"
  ERR_FILE="$SCRATCH_DIR/${SLUG}.err.log"
  EXIT_FILE="$SCRATCH_DIR/${SLUG}.exit"
  RUN_SCRIPT="$SCRATCH_DIR/${SLUG}.run.sh"
  rm -f "$DONE_FILE" "$RESULT_FILE" "$ERR_FILE" "$EXIT_FILE"

  AGENT_NAME=""
  EFFORT_ARGS=()
  if [[ -n "$EFFORT" && "$EFFORT" != "none" ]] && herdr_model_supports_effort "$MODEL"; then
    EFFORT_ARGS=(--effort "$EFFORT")
  fi
  ORCH_SETTINGS=$(herdr_orchestrator_settings_json "$MODEL")
  SETTINGS_ARGS=()
  if [[ -n "$ORCH_SETTINGS" ]]; then
    SETTINGS_ARGS=(--settings "$ORCH_SETTINGS")
  fi

  STARTED_EPOCH="$(date +%s)"

  if [[ "$LAUNCH_MODE" == "interactive" ]]; then
    # Globally unique agent name across projects/missions (<= 32 chars)
    AGENT_NAME="w-${RUN_SHORT}-${SLUG}"
    AGENT_NAME="${AGENT_NAME:0:27}"
    if herdr agent get "$AGENT_NAME" >/dev/null 2>&1; then
      PANE_SUFFIX=$(herdr_slugify "${PANE_ID##*:}")
      AGENT_NAME="${AGENT_NAME:0:23}-${PANE_SUFFIX:0:4}"
    fi

    if [[ "$MODE" == "plan" ]]; then
      INIT_PROMPT="请立即读取 ${BRIEF} 并严格按其中全部要求完成只读分析/评审（当前为只读 --mode plan，请勿修改或写入任何文件）。完成后直接在对话中输出完整结构化 Markdown 报告，并在报告末尾单独一行输出字面标记：[HERDR_PLAN_DONE]"
    else
      INIT_PROMPT="请立即读取 ${BRIEF} 并严格按其中全部要求完成任务；所有开发、自测与 git commit 完成且工作区干净后，最后一步务必将结构化完工信标写入 ${DONE_FILE}。"
    fi

    herdr agent start "$AGENT_NAME" --kind agy --pane "$PANE_ID" --timeout 10000 -- \
      --model "$MODEL" --mode "$MODE" ${EFFORT_ARGS[@]+"${EFFORT_ARGS[@]}"} ${SETTINGS_ARGS[@]+"${SETTINGS_ARGS[@]}"} \
      -i "$INIT_PROMPT" >/dev/null || true
    CREATED_INTERACTIVE+=("$AGENT_NAME|$PANE_ID")
  else
    EFFORT_CLI=""
    if (( ${#EFFORT_ARGS[@]} > 0 )); then
      EFFORT_CLI=" --effort $(printf '%q' "$EFFORT")"
    fi
    SETTINGS_CLI=""
    if (( ${#SETTINGS_ARGS[@]} > 0 )); then
      SETTINGS_CLI=" --settings $(printf '%q' "$ORCH_SETTINGS")"
    fi
    cat > "$RUN_SCRIPT" <<EOF
#!/usr/bin/env bash
set -uo pipefail
cd $(printf '%q' "$WT_PATH")
agy --model $(printf '%q' "$MODEL") \
    --mode $(printf '%q' "$MODE")${EFFORT_CLI}${SETTINGS_CLI} \
    --print-timeout $(printf '%q' "$TIMEOUT") \
    -p $(printf '%q' "请立即读取 ${BRIEF} 并严格按其中全部要求完成任务。最后一步将结构化总结写入 ${DONE_FILE}（若为只读 --mode plan 则直接输出完整 Markdown 报告到 stdout）。") \
    --output-format json > $(printf '%q' "$RESULT_FILE") 2> $(printf '%q' "$ERR_FILE")
EC=\$?
printf '%s\n' "\$EC" > $(printf '%q' "$EXIT_FILE")
exit "\$EC"
EOF
    chmod +x "$RUN_SCRIPT"
    herdr pane run "$PANE_ID" "bash $(printf '%q' "$RUN_SCRIPT")" >/dev/null
  fi

  ENTRY=$(jq -n \
    --arg slug "$SLUG" \
    --arg tier "$TIER" \
    --arg model "$MODEL" \
    --arg effort "$EFFORT" \
    --arg mode "$MODE" \
    --arg timeout "$TIMEOUT" \
    --argjson timeout_sec "$TIMEOUT_SEC" \
    --argjson started_epoch "$STARTED_EPOCH" \
    --arg bucket "$BUCKET" \
    --arg quota_slot "$QUOTA_SLOT_ID" \
    --arg downgraded "$DOWNGRADED_REASON" \
    --arg launch_mode "$LAUNCH_MODE" \
    --arg branch "$BRANCH" \
    --arg worktree "$WT_PATH" \
    --argjson no_worktree "$NO_WT" \
    --argjson detached_snapshot "$DETACHED_SNAPSHOT" \
    --arg base_sha "$BASE_SHA" \
    --arg tab_id "$TAB_ID" \
    --arg tab_label "$TAB_LABEL" \
    --arg pane_id "$PANE_ID" \
    --arg agent_name "$AGENT_NAME" \
    --arg brief "$BRIEF" \
    --arg done_file "$DONE_FILE" \
    --arg result_file "$RESULT_FILE" \
    --arg err_file "$ERR_FILE" \
    --arg exit_file "$EXIT_FILE" \
    '{
      slug: $slug, tier: $tier, model: $model, effort: $effort, mode: $mode,
      timeout: $timeout, timeout_sec: $timeout_sec, started_epoch: $started_epoch,
      bucket: $bucket, quota_slot_id: $quota_slot, downgraded_reason: $downgraded,
      launch_mode: $launch_mode,
      branch: $branch, worktree: $worktree, no_worktree: $no_worktree, detached_snapshot: $detached_snapshot,
      base_sha: $base_sha, tab_id: $tab_id, tab_label: $tab_label, pane_id: $pane_id,
      agent_name: $agent_name, brief: $brief, done_file: $done_file,
      result_file: $result_file, err_file: $err_file, exit_file: $exit_file,
      status: "running", failover_count: 0, idle_strikes: 0, last_vis_hash: ""
    }')
  WORKERS_JSON=$(jq -c --argjson e "$ENTRY" '. + [$e]' <<< "$WORKERS_JSON")
done

if [[ ${#CREATED_INTERACTIVE[@]} -gt 0 ]]; then
  sleep 1
  for item in "${CREATED_INTERACTIVE[@]}"; do
    ANAME="${item%%|*}"
    PID="${item#*|}"
    VIS=$(herdr agent read "$ANAME" --source visible --lines 15 2>/dev/null || herdr pane read "$PID" --source visible --lines 15 2>/dev/null || true)
    if grep -Fq "Do you trust the contents of this project?" <<< "$VIS"; then
      herdr agent send-keys "$ANAME" enter >/dev/null 2>&1 || true
    fi
  done
fi

STATE_PAYLOAD=$(jq -n \
  --arg repo "$REPO" \
  --arg primary_repo "$PRIMARY_REPO" \
  --arg mission_id "$MISSION_ID" \
  --arg mission_slug "$MISSION_SLUG" \
  --arg run_ns "$RUN_NS" \
  --arg base_branch "$BASE_BRANCH" \
  --arg base_sha "$BASE_SHA" \
  --arg scratch_dir "$SCRATCH_DIR" \
  --arg p3_zone "$P3_ZONE" \
  --arg started_at "$(herdr_now_iso)" \
  --argjson workers "$WORKERS_JSON" \
  '{
    repo: $repo, primary_repo: $primary_repo,
    mission_id: $mission_id, mission_slug: $mission_slug, run_ns: $run_ns,
    base_branch: $base_branch, base_sha: $base_sha,
    scratch_dir: $scratch_dir, p3_zone_at_start: $p3_zone,
    started_at: $started_at, workers: $workers
  }')
herdr_atomic_write_json "$STATE_OUT" "$STATE_PAYLOAD"
COMMITTED=1

# Sync active workers to parent Mission archive (persistent awareness for main-session!)
if [[ -n "$MISSION_ID" ]]; then
  ACTIVE_BRIEF_JSON=$(jq -c '[.workers[] | {slug, status, tier, model, tab_id, tab_label}]' "$STATE_OUT")
  W_NAMES=$(jq -r '[.workers[].slug] | join(", ")' "$STATE_OUT")
  "$SCRIPT_DIR/herdr-mission-update.sh" --mission "$MISSION_ID" --repo "$PRIMARY_REPO" \
    --status running --phase "wave_running" \
    --summary "正在并行执行 ${TASK_COUNT} 个 Worker: ${W_NAMES}" \
    --workers-json "$ACTIVE_BRIEF_JSON" >/dev/null 2>&1 || true
fi

jq -c '{state_file: $sf, run_ns, mission_id, p3_zone: .p3_zone_at_start, started: [.workers[] | {slug, tier, model, downgraded_reason, launch_mode, agent_name, tab_id, tab_label, pane_id}]}' --arg sf "$STATE_OUT" "$STATE_OUT"
