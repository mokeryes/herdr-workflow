#!/usr/bin/env bash
# herdr-wave-start.sh — Batch Worktree + Herdr Tab + agy Worker launcher (Herdr Workflow v2.2)
# Usage:
#   herdr-wave-start.sh --manifest <wave_manifest.json> --state <wave_state.json>
#
# Manifest JSON schema:
# {
#   "repo": "/abs/path/to/repo",
#   "base_branch": "main",
#   "scratch_dir": "/abs/path/to/scratch/wave1",
#   "tasks": [
#     {
#       "slug": "auth-refactor",
#       "brief": "/abs/path/to/scratch/wave1/auth-refactor.brief.md",
#       "tier": "L2",                             # L1|L2|L3|L4 (used for defaults)
#       "model": "Gemini 4 Neon (Medium)",        # optional; derived from tier if omitted
#       "effort": "medium",                       # optional: low|medium|high
#       "mode": "auto",                           # optional: auto|plan|accept-edits
#       "timeout": "15m",                         # optional: print-timeout (6m/15m/25m/10m)
#       "launch_mode": "headless",                # headless (-p, default) | interactive (-i)
#       "no_worktree": false                      # true for read-only L4 reviews on repo directly
#     }
#   ]
# }
set -euo pipefail

MANIFEST=""
STATE_OUT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --manifest) MANIFEST="$2"; shift 2 ;;
    --state)    STATE_OUT="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,24p' "$0"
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 1. Pre-flight quota check (3p gate)
QUOTA_JSON=$("$SCRIPT_DIR/herdr-quota-check.sh" 2>/dev/null || echo '{"3p_zone":"red"}')
P3_ZONE=$(jq -r '.["3p_zone"] // "red"' <<< "$QUOTA_JSON")

REPO=$(jq -r '.repo' "$MANIFEST")
BASE_BRANCH=$(jq -r '.base_branch // "main"' "$MANIFEST")
SCRATCH_DIR=$(jq -r '.scratch_dir' "$MANIFEST")
mkdir -p "$SCRATCH_DIR"

if [[ -z "$STATE_OUT" ]]; then
  STATE_OUT="$SCRATCH_DIR/wave_state.json"
fi

REPO_NAME="$(basename "$REPO")"
REPO_PARENT="$(dirname "$REPO")"
WORKTREES_ROOT="$REPO_PARENT/.worktrees/$REPO_NAME"
mkdir -p "$WORKTREES_ROOT"

BASE_SHA=$(git -C "$REPO" rev-parse "$BASE_BRANCH")

# Validate 3p concurrency rules before mutating anything
python3 - "$MANIFEST" "$P3_ZONE" << 'PY'
import json, sys

m = json.load(open(sys.argv[1]))
zone = sys.argv[2]
p3_coding = 0
p3_readonly = 0
for t in m.get("tasks", []):
    model = (t.get("model") or "").lower()
    mode = (t.get("mode") or ("plan" if t.get("tier") == "L4" else "auto")).lower()
    is_3p = ("claude" in model)
    if not is_3p:
        continue
    if mode == "plan":
        p3_readonly += 1
    else:
        p3_coding += 1

if zone == "red" and (p3_coding > 0 or p3_readonly > 0):
    print(f"ERROR: 3p quota zone is RED; refusing to launch {p3_coding} coding + {p3_readonly} readonly 3p tasks. Switch to Gemini bucket.", file=sys.stderr)
    sys.exit(1)
if zone == "yellow" and p3_coding > 0:
    print(f"ERROR: 3p quota zone is YELLOW; 3p coding tasks are forbidden (found {p3_coding}). Switch coding workers to Gemini Neon.", file=sys.stderr)
    sys.exit(1)
if zone == "green" and p3_coding > 1:
    print(f"ERROR: 3p coding concurrency limit exceeded (max 1 per wave, found {p3_coding}).", file=sys.stderr)
    sys.exit(1)
PY

WORKERS_JSON="[]"
TASK_COUNT=$(jq '.tasks | length' "$MANIFEST")
CREATED_INTERACTIVE=()

for (( i=0; i<TASK_COUNT; i++ )); do
  TASK=$(jq -c ".tasks[$i]" "$MANIFEST")
  SLUG=$(jq -r '.slug' <<< "$TASK")
  BRIEF=$(jq -r '.brief' <<< "$TASK")
  TIER=$(jq -r '.tier // "L2"' <<< "$TASK")
  LAUNCH_MODE=$(jq -r '.launch_mode // "headless"' <<< "$TASK")
  NO_WT=$(jq -r '.no_worktree // false' <<< "$TASK")

  # Defaults by tier
  case "$TIER" in
    L1) DEF_MODEL="Gemini 4 Hydrogen (Medium)"; DEF_EFFORT="low";    DEF_MODE="auto"; DEF_TIMEOUT="6m"  ;;
    L2) DEF_MODEL="Gemini 4 Neon (Medium)";     DEF_EFFORT="medium"; DEF_MODE="auto"; DEF_TIMEOUT="15m" ;;
    L3) DEF_MODEL="Gemini 4 Neon (High)";       DEF_EFFORT="high";   DEF_MODE="auto"; DEF_TIMEOUT="25m" ;;
    L4) DEF_MODEL="Gemini 4 Carbon (Medium)";   DEF_EFFORT="medium"; DEF_MODE="plan"; DEF_TIMEOUT="10m" ;;
    *)  DEF_MODEL="Gemini 4 Neon (Medium)";     DEF_EFFORT="medium"; DEF_MODE="auto"; DEF_TIMEOUT="15m" ;;
  esac

  MODEL=$(jq -r --arg d "$DEF_MODEL" '.model // $d' <<< "$TASK")
  EFFORT=$(jq -r --arg d "$DEF_EFFORT" '.effort // $d' <<< "$TASK")
  MODE=$(jq -r --arg d "$DEF_MODE" '.mode // $d' <<< "$TASK")
  TIMEOUT=$(jq -r --arg d "$DEF_TIMEOUT" '.timeout // $d' <<< "$TASK")

  if [[ ! -f "$BRIEF" ]]; then
    echo "ERROR: Brief file missing for task $SLUG: $BRIEF" >&2
    exit 1
  fi

  BUCKET="gemini"
  if grep -qi "claude" <<< "$MODEL"; then
    BUCKET="3p"
  fi

  if [[ "$NO_WT" == "true" ]]; then
    WT_PATH="$REPO"
    BRANCH="$BASE_BRANCH"
  else
    WT_PATH="$WORKTREES_ROOT/$SLUG"
    BRANCH="feat/$SLUG"
    if [[ -d "$WT_PATH" ]]; then
      echo "ERROR: Worktree path already exists: $WT_PATH" >&2
      exit 1
    fi
    git -C "$REPO" worktree add -b "$BRANCH" "$WT_PATH" "$BASE_BRANCH" >/dev/null
  fi

  TAB_JSON=$(herdr tab create --workspace "$HERDR_WORKSPACE_ID" --cwd "$WT_PATH" --label "$SLUG" --no-focus)
  TAB_ID=$(jq -r '.result.tab.tab_id' <<< "$TAB_JSON")
  PANE_ID=$(jq -r '.result.root_pane.pane_id' <<< "$TAB_JSON")

  DONE_FILE="$SCRATCH_DIR/${SLUG}.done.json"
  RESULT_FILE="$SCRATCH_DIR/${SLUG}.result.json"
  ERR_FILE="$SCRATCH_DIR/${SLUG}.err.log"
  EXIT_FILE="$SCRATCH_DIR/${SLUG}.exit"
  RUN_SCRIPT="$SCRATCH_DIR/${SLUG}.run.sh"
  rm -f "$DONE_FILE" "$RESULT_FILE" "$ERR_FILE" "$EXIT_FILE"

  AGENT_NAME=""
  if [[ "$LAUNCH_MODE" == "interactive" ]]; then
    AGENT_NAME="w-${SLUG//[^a-zA-Z0-9_-]/-}"
    AGENT_NAME="${AGENT_NAME:0:32}"
    # Short 8s timeout prevents serial deadlock on Trust prompt while keeping agent handle registered
    herdr agent start "$AGENT_NAME" --kind agy --pane "$PANE_ID" --timeout 8000 -- \
      --model "$MODEL" --mode "$MODE" --effort "$EFFORT" \
      -i "请立即读取 ${BRIEF} 并严格按其中要求完成任务；完成后在最后一步将结果写入 ${DONE_FILE}。" >/dev/null || true
    CREATED_INTERACTIVE+=("$AGENT_NAME|$WT_PATH")
  else
    # Headless -p mode: deterministic exit code, zero TUI polling ambiguity
    cat > "$RUN_SCRIPT" <<EOF
#!/usr/bin/env bash
set -uo pipefail
cd $(printf '%q' "$WT_PATH")
agy --model $(printf '%q' "$MODEL") \
    --mode $(printf '%q' "$MODE") \
    --effort $(printf '%q' "$EFFORT") \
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
    --arg bucket "$BUCKET" \
    --arg launch_mode "$LAUNCH_MODE" \
    --arg branch "$BRANCH" \
    --arg worktree "$WT_PATH" \
    --argjson no_worktree "$NO_WT" \
    --arg base_sha "$BASE_SHA" \
    --arg tab_id "$TAB_ID" \
    --arg pane_id "$PANE_ID" \
    --arg agent_name "$AGENT_NAME" \
    --arg brief "$BRIEF" \
    --arg done_file "$DONE_FILE" \
    --arg result_file "$RESULT_FILE" \
    --arg err_file "$ERR_FILE" \
    --arg exit_file "$EXIT_FILE" \
    '{
      slug: $slug, tier: $tier, model: $model, effort: $effort, mode: $mode,
      timeout: $timeout, bucket: $bucket, launch_mode: $launch_mode,
      branch: $branch, worktree: $worktree, no_worktree: $no_worktree,
      base_sha: $base_sha, tab_id: $tab_id, pane_id: $pane_id,
      agent_name: $agent_name, brief: $brief, done_file: $done_file,
      result_file: $result_file, err_file: $err_file, exit_file: $exit_file,
      status: "running", failover_count: 0, idle_strikes: 0
    }')
  WORKERS_JSON=$(jq -c --argjson e "$ENTRY" '. + [$e]' <<< "$WORKERS_JSON")
done

# Safe Trust-prompt unlock ONLY for newly created interactive worktrees with EXACT literal match
if [[ ${#CREATED_INTERACTIVE[@]} -gt 0 ]]; then
  sleep 3
  for item in "${CREATED_INTERACTIVE[@]}"; do
    ANAME="${item%%|*}"
    VIS=$(herdr agent read "$ANAME" --source visible --lines 15 2>/dev/null || true)
    if grep -Fq "Do you trust the contents of this project?" <<< "$VIS"; then
      herdr agent send-keys "$ANAME" enter >/dev/null || true
    fi
  done
fi

jq -n \
  --arg repo "$REPO" \
  --arg base_branch "$BASE_BRANCH" \
  --arg base_sha "$BASE_SHA" \
  --arg scratch_dir "$SCRATCH_DIR" \
  --arg p3_zone "$P3_ZONE" \
  --arg started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --argjson workers "$WORKERS_JSON" \
  '{
    repo: $repo, base_branch: $base_branch, base_sha: $base_sha,
    scratch_dir: $scratch_dir, p3_zone_at_start: $p3_zone,
    started_at: $started_at, workers: $workers
  }' > "$STATE_OUT"

jq -c '{state_file: $sf, p3_zone: .p3_zone_at_start, started: [.workers[] | {slug, tier, model, launch_mode, tab_id, pane_id}]}' --arg sf "$STATE_OUT" "$STATE_OUT"
