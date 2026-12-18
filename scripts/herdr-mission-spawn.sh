#!/usr/bin/env bash
# herdr-mission-spawn.sh — Non-blocking Mission Lead dispatcher for main-session (Herdr Workflow v3.0)
# Usage:
#   herdr-mission-spawn.sh --repo <path> --slug <name> --brief <file.md> [options]
#
# Options:
#   --repo <path>             Repo path (default: $PWD)
#   --slug <name>             Short mission name (e.g. auth-login, export-csv)
#   --brief <file>            Path to mission specification markdown
#   --goal <text>             Concise 1-line goal for persistent status board
#   --target <branch>         Target branch to land into (default: current branch of --repo)
#   --create-target           Create --target branch from --base if it does not exist
#   --base <ref>              Base ref to branch from (default: target_branch or HEAD)
#   --delivery <merge|branch> Delivery mode: merge into target (default) | branch-only for manual testing
#   --branch <name>           Custom mission branch name (default: mission/<id>-<slug> or feat/<slug> for branch mode)
#   --write-set <csv>         Comma-separated expected files/dirs/globs (e.g. "src/auth/*,src/routes.ts")
#   --verify-cmd <cmd>        Integration verification command run before landing
#   --merge-style <no-ff|ff>  Landing commit style (default: no-ff)
#   --after <id-or-slug>      Queue this mission until the referenced mission lands, then auto-start
#   --model <name>            Lead model (default: "gemini-4-neon-high")
#   --effort <level>          Optional reasoning effort
#   --launch-queued <id>      Internal: materialize a previously queued mission
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./herdr-lib.sh
source "$SCRIPT_DIR/herdr-lib.sh"

REPO="$PWD"
SLUG=""
BRIEF=""
GOAL=""
TARGET_BRANCH=""
CREATE_TARGET=0
BASE_REF=""
DELIVERY_MODE="merge"
CUSTOM_BRANCH=""
WRITE_SET=""
VERIFY_CMD=""
MERGE_STYLE="no-ff"
AFTER_QUERY=""
MODEL="gemini-4-neon-high"
EFFORT=""
LAUNCH_QUEUED=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)          REPO="$2"; shift 2 ;;
    --slug)          SLUG="$2"; shift 2 ;;
    --brief)         BRIEF="$2"; shift 2 ;;
    --goal)          GOAL="$2"; shift 2 ;;
    --target)        TARGET_BRANCH="$2"; shift 2 ;;
    --create-target) CREATE_TARGET=1; shift 1 ;;
    --base)          BASE_REF="$2"; shift 2 ;;
    --delivery)      DELIVERY_MODE="$2"; shift 2 ;;
    --branch)        CUSTOM_BRANCH="$2"; shift 2 ;;
    --write-set)     WRITE_SET="$2"; shift 2 ;;
    --verify-cmd)    VERIFY_CMD="$2"; shift 2 ;;
    --merge-style)   MERGE_STYLE="$2"; shift 2 ;;
    --after)         AFTER_QUERY="$2"; shift 2 ;;
    --model)         MODEL="$2"; shift 2 ;;
    --effort)        EFFORT="$2"; shift 2 ;;
    --launch-queued) LAUNCH_QUEUED="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,22p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [[ "${HERDR_ENV:-}" != "1" || -z "${HERDR_WORKSPACE_ID:-}" ]]; then
  echo "ERROR: Must run inside a Herdr-managed terminal (HERDR_ENV=1)" >&2
  exit 1
fi

PRIMARY_REPO=$(herdr_primary_repo "$REPO")
SDIR=$(herdr_state_dir "$PRIMARY_REPO")
WORKTREES_ROOT=$(herdr_repo_worktrees_root "$PRIMARY_REPO")
META_LOCK="$SDIR/locks/git-meta.lock"

# Lazy-GC any previously landed tabs the user manually closed
herdr_gc_closed_missions "$PRIMARY_REPO" || true

# Rollback tracking on failure
CREATED_WT=""
CREATED_BRANCH=""
CREATED_TAB=""
REGISTERED_MID=""

rollback_on_error() {
  local ec=$?
  if [[ "$ec" -ne 0 ]]; then
    if [[ -n "$CREATED_TAB" ]]; then
      herdr tab close "$CREATED_TAB" >/dev/null 2>&1 || true
    fi
    if [[ -n "$CREATED_WT" && -d "$CREATED_WT" ]]; then
      git -C "$PRIMARY_REPO" worktree remove --force "$CREATED_WT" >/dev/null 2>&1 || rm -rf "$CREATED_WT"
      rmdir "$(dirname "$CREATED_WT")" 2>/dev/null || true
    fi
    if [[ -n "$CREATED_BRANCH" ]]; then
      git -C "$PRIMARY_REPO" branch -D "$CREATED_BRANCH" >/dev/null 2>&1 || true
    fi
    if [[ -n "$REGISTERED_MID" ]]; then
      rm -f "$SDIR/missions/${REGISTERED_MID}.json"
      herdr_leases_check_and_set "$SDIR" "$REGISTERED_MID" "" "" "" "release" >/dev/null 2>&1 || true
    fi
  fi
  herdr_release_all_locks
  return "$ec"
}
trap rollback_on_error EXIT

# --- Mode A: Materialize a queued mission (triggered by herdr-mission-land.sh) ---
MISSION_ID=""
SHORT_ID=""
MISSION_FILE=""

if [[ -n "$LAUNCH_QUEUED" ]]; then
  MISSION_FILE=$(herdr_find_mission_file "$SDIR" "$LAUNCH_QUEUED" || true)
  if [[ -z "$MISSION_FILE" || ! -f "$MISSION_FILE" ]]; then
    echo "ERROR: Queued mission not found: $LAUNCH_QUEUED" >&2
    exit 1
  fi
  MISSION_ID=$(jq -r '.mission_id' "$MISSION_FILE")
  SHORT_ID=$(jq -r '.short_id' "$MISSION_FILE")
  SLUG=$(jq -r '.slug' "$MISSION_FILE")
  BRIEF=$(jq -r '.brief' "$MISSION_FILE")
  GOAL=$(jq -r '.goal' "$MISSION_FILE")
  TARGET_BRANCH=$(jq -r '.target_branch' "$MISSION_FILE")
  CREATE_TARGET=$(jq -r 'if .create_target then 1 else 0 end' "$MISSION_FILE")
  BASE_REF=$(jq -r '.base_ref // empty' "$MISSION_FILE")
  DELIVERY_MODE=$(jq -r '.delivery_mode // "merge"' "$MISSION_FILE")
  CUSTOM_BRANCH=$(jq -r '.custom_branch // empty' "$MISSION_FILE")
  WRITE_SET=$(jq -r '(.write_set // []) | join(",")' "$MISSION_FILE")
  VERIFY_CMD=$(jq -r '.verify_cmd // empty' "$MISSION_FILE")
  MERGE_STYLE=$(jq -r '.merge_style // "no-ff"' "$MISSION_FILE")
  MODEL=$(jq -r '.model // "gemini-4-neon-high"' "$MISSION_FILE")
  MODEL=$(herdr_normalize_model "$MODEL")
  EFFORT=$(jq -r '.effort // empty' "$MISSION_FILE")
else
  if [[ -z "$SLUG" || -z "$BRIEF" || ! -f "$BRIEF" ]]; then
    echo "ERROR: --slug <name> and an existing --brief <file> are required" >&2
    exit 2
  fi
  if [[ "$DELIVERY_MODE" != "merge" && "$DELIVERY_MODE" != "branch" ]]; then
    echo "ERROR: --delivery must be 'merge' or 'branch'" >&2
    exit 2
  fi
  if [[ "$MERGE_STYLE" != "no-ff" && "$MERGE_STYLE" != "ff" ]]; then
    echo "ERROR: --merge-style must be 'no-ff' or 'ff'" >&2
    exit 2
  fi

  MODEL=$(herdr_normalize_model "$MODEL")
  CLEAN_SLUG=$(herdr_slugify "$SLUG")
  [[ -z "$CLEAN_SLUG" ]] && CLEAN_SLUG="mission"
  SLUG="$CLEAN_SLUG"
  SHORT_ID=$(herdr_short_id)
  MISSION_ID="m-${SHORT_ID}-${SLUG}"
  MISSION_FILE="$SDIR/missions/${MISSION_ID}.json"

  if [[ -z "$TARGET_BRANCH" ]]; then
    TARGET_BRANCH=$(git -C "$PRIMARY_REPO" branch --show-current 2>/dev/null || true)
    [[ -z "$TARGET_BRANCH" ]] && TARGET_BRANCH="main"
  fi
  if [[ -z "$GOAL" ]]; then
    GOAL=$(grep -m1 -E '[^[:space:]]' "$BRIEF" | sed -E 's/^[#>*[:space:]-]+//' | head -c 140 || echo "$SLUG")
  fi

  # Persist brief inside shared scratch dir
  MISSION_SCRATCH="$SDIR/scratch/${MISSION_ID}"
  mkdir -p "$MISSION_SCRATCH"
  cp "$BRIEF" "$MISSION_SCRATCH/mission.brief.md"
  BRIEF="$MISSION_SCRATCH/mission.brief.md"

  # Handle --after dependency queueing
  if [[ -n "$AFTER_QUERY" ]]; then
    DEP_FILE=$(herdr_find_mission_file "$SDIR" "$AFTER_QUERY" || true)
    if [[ -n "$DEP_FILE" && -f "$DEP_FILE" ]]; then
      DEP_ID=$(jq -r '.mission_id' "$DEP_FILE")
      DEP_STATUS=$(jq -r '.status' "$DEP_FILE")
      if [[ "$DEP_STATUS" != "landed" && "$DEP_STATUS" != "cleaned" ]]; then
        NOW_ISO=$(herdr_now_iso)
        WS_JSON=$(python3 -c 'import json,sys; print(json.dumps([p.strip() for p in sys.argv[1].split(",") if p.strip()]))' "$WRITE_SET")
        QUEUED_JSON=$(jq -n \
          --arg mid "$MISSION_ID" \
          --arg sid "$SHORT_ID" \
          --arg slug "$SLUG" \
          --arg goal "$GOAL" \
          --arg brief "$BRIEF" \
          --arg repo "$PRIMARY_REPO" \
          --arg target "$TARGET_BRANCH" \
          --argjson create_target "$( [[ "$CREATE_TARGET" -eq 1 ]] && echo true || echo false )" \
          --arg base "$BASE_REF" \
          --arg delivery "$DELIVERY_MODE" \
          --arg cbranch "$CUSTOM_BRANCH" \
          --argjson ws "$WS_JSON" \
          --arg vcmd "$VERIFY_CMD" \
          --arg mstyle "$MERGE_STYLE" \
          --arg after "$DEP_ID" \
          --arg model "$MODEL" \
          --arg effort "$EFFORT" \
          --arg ws_id "$HERDR_WORKSPACE_ID" \
          --arg now "$NOW_ISO" \
          '{
            mission_id: $mid, short_id: $sid, slug: $slug, goal: $goal, brief: $brief,
            repo: $repo, target_branch: $target, create_target: $create_target, base_ref: $base,
            delivery_mode: $delivery, custom_branch: $cbranch, branch: "", worktree: "",
            write_set: $ws, verify_cmd: $vcmd, merge_style: $mstyle,
            after_mission: $after, model: $model, effort: $effort,
            workspace_id: $ws_id, lead_tab_id: "", lead_pane_id: "", lead_agent_name: "",
            status: "queued", phase: "waiting_after", summary: ("排队等待 " + $after + " 合入后自动启动"),
            active_workers: [], created_at: $now, updated_at: $now
          }')
        herdr_atomic_write_json "$MISSION_FILE" "$QUEUED_JSON"
        jq -c '{mission_id, slug, status, after_mission, target_branch, delivery_mode}' "$MISSION_FILE"
        exit 0
      fi
    fi
  fi
fi

MISSION_SCRATCH="$SDIR/scratch/${MISSION_ID}"
mkdir -p "$MISSION_SCRATCH"

# Determine branch name
if [[ -n "$CUSTOM_BRANCH" ]]; then
  MISSION_BRANCH="$CUSTOM_BRANCH"
elif [[ "$DELIVERY_MODE" == "branch" ]]; then
  MISSION_BRANCH="feat/${SLUG}"
else
  MISSION_BRANCH="mission/${SHORT_ID}-${SLUG}"
fi

MISSION_WT="$WORKTREES_ROOT/${SHORT_ID}-${SLUG}/_mission"

# Critical section: Git branch/worktree setup + lease registration
herdr_lock_acquire "$META_LOCK" 30 180

# Ensure target branch exists if --create-target was requested
if ! git -C "$PRIMARY_REPO" show-ref --verify --quiet "refs/heads/$TARGET_BRANCH"; then
  if [[ "$CREATE_TARGET" -eq 1 ]]; then
    CREATE_FROM="${BASE_REF:-HEAD}"
    git -C "$PRIMARY_REPO" branch "$TARGET_BRANCH" "$CREATE_FROM" >/dev/null
  elif [[ "$DELIVERY_MODE" == "merge" ]]; then
    echo "ERROR: Target branch '$TARGET_BRANCH' does not exist (pass --create-target to create it)" >&2
    exit 1
  fi
fi

# Resolve base ref
if [[ -z "$BASE_REF" ]]; then
  if git -C "$PRIMARY_REPO" show-ref --verify --quiet "refs/heads/$TARGET_BRANCH"; then
    BASE_REF="$TARGET_BRANCH"
  else
    BASE_REF="HEAD"
  fi
fi
BASE_SHA=$(git -C "$PRIMARY_REPO" rev-parse "$BASE_REF")

# Check branch collision
if git -C "$PRIMARY_REPO" show-ref --verify --quiet "refs/heads/$MISSION_BRANCH"; then
  if [[ "$DELIVERY_MODE" == "branch" && -z "$CUSTOM_BRANCH" ]]; then
    MISSION_BRANCH="feat/${SLUG}-${SHORT_ID}"
  else
    echo "ERROR: Mission branch already exists: $MISSION_BRANCH" >&2
    exit 1
  fi
fi

if [[ -d "$MISSION_WT" ]]; then
  echo "ERROR: Mission worktree path already exists: $MISSION_WT" >&2
  exit 1
fi

mkdir -p "$(dirname "$MISSION_WT")"
git -C "$PRIMARY_REPO" worktree add -b "$MISSION_BRANCH" "$MISSION_WT" "$BASE_SHA" >/dev/null
CREATED_WT="$MISSION_WT"
CREATED_BRANCH="$MISSION_BRANCH"

# Check & register write-set leases
LEASE_TARGET="$TARGET_BRANCH"
[[ "$DELIVERY_MODE" == "branch" ]] && LEASE_TARGET="$MISSION_BRANCH"
OVERLAP_JSON=$(herdr_leases_check_and_set "$SDIR" "$MISSION_ID" "$SLUG" "$LEASE_TARGET" "$WRITE_SET" "register")

NOW_ISO=$(herdr_now_iso)
WS_JSON=$(python3 -c 'import json,sys; print(json.dumps([p.strip() for p in sys.argv[1].split(",") if p.strip()]))' "$WRITE_SET")

INIT_JSON=$(jq -n \
  --arg mid "$MISSION_ID" \
  --arg sid "$SHORT_ID" \
  --arg slug "$SLUG" \
  --arg goal "$GOAL" \
  --arg brief "$BRIEF" \
  --arg repo "$PRIMARY_REPO" \
  --arg target "$TARGET_BRANCH" \
  --arg base_ref "$BASE_REF" \
  --arg base_sha "$BASE_SHA" \
  --arg delivery "$DELIVERY_MODE" \
  --arg branch "$MISSION_BRANCH" \
  --arg wt "$MISSION_WT" \
  --arg scratch "$MISSION_SCRATCH" \
  --argjson ws "$WS_JSON" \
  --arg vcmd "$VERIFY_CMD" \
  --arg mstyle "$MERGE_STYLE" \
  --arg model "$MODEL" \
  --arg effort "$EFFORT" \
  --arg ws_id "$HERDR_WORKSPACE_ID" \
  --arg now "$NOW_ISO" \
  --argjson overlaps "$OVERLAP_JSON" \
  '{
    mission_id: $mid, short_id: $sid, slug: $slug, goal: $goal, brief: $brief,
    repo: $repo, target_branch: $target, base_ref: $base_ref, base_sha: $base_sha,
    delivery_mode: $delivery, branch: $branch, worktree: $wt, scratch_dir: $scratch,
    write_set: $ws, verify_cmd: $vcmd, merge_style: $mstyle,
    model: $model, effort: $effort, workspace_id: $ws_id,
    lead_tab_id: "", lead_pane_id: "", lead_agent_name: "", tab_label: ("◆" + $slug),
    status: "planning", phase: "bootstrapping", summary: "已启动 Mission Lead，准备制定计划与拆解 Wave",
    active_workers: [], overlaps_at_spawn: $overlaps,
    created_at: $now, updated_at: $now
  }')
herdr_atomic_write_json "$MISSION_FILE" "$INIT_JSON"
REGISTERED_MID="$MISSION_ID"

herdr_lock_release "$META_LOCK"

# Pre-trust _mission worktree under settings.lock
herdr_pretrust_worktree "$MISSION_WT"

# Build Lead Bootstrap Instructions
LEAD_BOOTSTRAP="$MISSION_SCRATCH/lead_bootstrap.md"
if [[ "$DELIVERY_MODE" == "branch" ]]; then
  FINISH_RULE="全部 Wave 合并到当前分支 \`${MISSION_BRANCH}\` 并自测全绿后（工作区必须干净）：
   - 执行：\`\"${SCRIPT_DIR}/herdr-mission-update.sh\" --mission \"${MISSION_ID}\" --status branch_ready --phase \"awaiting_manual_test\" --summary \"<精简成果与验收说明>\" --notify \"分支 ${MISSION_BRANCH} 已就绪，可前往 Tab ⚑${SLUG} 手测\"\`
   - **不要自动合入 \`${TARGET_BRANCH}\`**！保留当前 Tab 与工作区，输出精简《交付验收单》（分支名、工作区路径、变更摘要、本地启测命令），等待用户手测或后续指令（用户测完说合入时再调用 \`herdr-mission-land.sh --mission ${MISSION_ID} --into <目标分支>\`）。"
else
  VERIFY_FLAG=""
  [[ -n "$VERIFY_CMD" ]] && VERIFY_FLAG=" --verify-cmd $(printf '%q' "$VERIFY_CMD")"
  FINISH_RULE="全部 Wave 合并到当前分支 \`${MISSION_BRANCH}\` 并通过验收后（工作区必须干净）：
   - 调用终局串行合入网关：
     \`\"${SCRIPT_DIR}/herdr-mission-land.sh\" --mission \"${MISSION_ID}\" --into \"${TARGET_BRANCH}\" --merge-style \"${MERGE_STYLE}\"${VERIFY_FLAG}\`
   - 若返回退出码 10（目标分支已推进且 Rebase 冲突）或 11（对齐后集成测试失败）：请**就在当前 \`${MISSION_WT}\` 目录内**执行 \`git rebase ${TARGET_BRANCH}\` 精准解决冲突并重跑验收测试，全绿后再次调用 \`herdr-mission-land.sh\`；若存在业务语义二义性无法自行裁决，调用 \`herdr-mission-update.sh --status blocked --summary \"...\" --notify \"...\"\` 通知用户介入。
   - 合入成功后 Tab 会自动改名为 \`✓${SLUG}\` 并保留供用户验收：请输出精简《交付验收单》（合入 SHA、改动摘要、验证结果），随后结束 Turn 保持待命，等待用户验收或追问补改。"
fi

cat > "$LEAD_BOOTSTRAP" <<EOF
# Mission Lead 任务指令（${MISSION_ID}）

你是需求 **\`${SLUG}\`** 的专属 **Mission Lead（L1 需求负责人）**，运行在独立隔离的 \`_mission\` Worktree 中。

## 你的环境契约
- **Mission ID**: \`${MISSION_ID}\`（环境变量 \`HERDR_MISSION_ID\` 已注入）
- **你的专属工作目录（_mission）**: \`${MISSION_WT}\`
- **你的专属分支**: \`${MISSION_BRANCH}\`（基线 \`${BASE_REF}\` @ \`${BASE_SHA:0:8}\`）
- **交付模式**: \`${DELIVERY_MODE}\`（目标分支：\`${TARGET_BRANCH}\`，合入风格：\`${MERGE_STYLE}\`）
- **脚本目录**: \`${SCRIPT_DIR}\`
- **你的 Scratch 目录**: \`${MISSION_SCRATCH}\`
- **需求规格书**: 请立即读取 \`${BRIEF}\`

## 执行流程（严格遵循 Herdr Workflow v3.0）
1. **读需求 & 摸底**：读取 \`${BRIEF}\` 与 \`~/.gemini/config/skills/herdr-workflow/SKILL.md\`；大范围摸底委托只读 \`research\` 子代理。
2. **上报计划（让 main-session 实时感知）**：确定实现方案与涉及文件后，调用：
   \`"${SCRIPT_DIR}/herdr-mission-update.sh" --mission "${MISSION_ID}" --status planning --phase "planned" --write-set "<逗号分隔真实修改路径>" --summary "<1句话计划与Wave划分>"\`
3. **编排 Wave（1:1:1:1 显式 Tab 隔离）**：
   - 先跑 \`"${SCRIPT_DIR}/herdr-quota-check.sh" --pretty\` 判定 3p 配额区；
   - 将每个 Wave 的 \`wave_manifest.json\` 中 \`repo\` 设为 \`${MISSION_WT}\`、\`base_branch\` 设为 \`${MISSION_BRANCH}\`、\`mission_id\` 设为 \`${MISSION_ID}\`、\`scratch_dir\` 设为 \`${MISSION_SCRATCH}/wave1\`（依次递增）；
   - 跑 \`herdr-wave-start.sh\` → 异步后台 \`herdr-wave-watch.sh\`（结束 Turn 休眠，零 Token 轮询）→ 抽检 diff → \`herdr-wave-reap.sh\`（合回你的 \`${MISSION_WT}\` 并自动关闭所有 Worker Tabs）。
   - **严禁直接触碰主目录 \`${PRIMARY_REPO}\`！**
4. **终局交付**：
${FINISH_RULE}
EOF

# Create Lead Tab in current project Workspace (Option B: 1 Workspace = 1 Project)
TAB_JSON=$(herdr tab create \
  --workspace "$HERDR_WORKSPACE_ID" \
  --cwd "$MISSION_WT" \
  --label "◆${SLUG}" \
  --env "HERDR_ROLE=mission_lead" \
  --env "HERDR_MISSION_ID=${MISSION_ID}" \
  --env "HERDR_REPO=${PRIMARY_REPO}" \
  --no-focus)
TAB_ID=$(jq -r '.result.tab.tab_id' <<< "$TAB_JSON")
PANE_ID=$(jq -r '.result.root_pane.pane_id' <<< "$TAB_JSON")
CREATED_TAB="$TAB_ID"

# Globally unique agent name (<= 32 chars, [a-z][a-z0-9_-]{0,31})
AGENT_NAME="m-${SHORT_ID}-${SLUG}"
AGENT_NAME="${AGENT_NAME:0:28}"
if herdr agent get "$AGENT_NAME" >/dev/null 2>&1; then
  PANE_SUFFIX=$(herdr_slugify "${PANE_ID##*:}")
  AGENT_NAME="${AGENT_NAME:0:24}-${PANE_SUFFIX:0:4}"
fi

EFFORT_ARGS=()
if [[ -n "$EFFORT" && "$EFFORT" != "none" ]] && herdr_model_supports_effort "$MODEL"; then
  EFFORT_ARGS=(--effort "$EFFORT")
fi
ORCH_SETTINGS=$(herdr_orchestrator_settings_json "$MODEL")
SETTINGS_ARGS=()
if [[ -n "$ORCH_SETTINGS" ]]; then
  SETTINGS_ARGS=(--settings "$ORCH_SETTINGS")
fi

INIT_PROMPT="请立即读取 ${LEAD_BOOTSTRAP} 与 ${BRIEF}，作为本需求的 Mission Lead 严格按 Herdr Workflow v3.0 独立完成规划、Wave 编排、验收与交付。"

herdr agent start "$AGENT_NAME" --kind agy --pane "$PANE_ID" --timeout 10000 -- \
  --model "$MODEL" --mode auto ${EFFORT_ARGS[@]+"${EFFORT_ARGS[@]}"} ${SETTINGS_ARGS[@]+"${SETTINGS_ARGS[@]}"} \
  -i "$INIT_PROMPT" >/dev/null || true

# Fallback Trust-modal unlock
sleep 1
VIS=$(herdr agent read "$AGENT_NAME" --source visible --lines 15 2>/dev/null || herdr pane read "$PANE_ID" --source visible --lines 15 2>/dev/null || true)
if grep -Fq "Do you trust the contents of this project?" <<< "$VIS"; then
  herdr agent send-keys "$AGENT_NAME" enter >/dev/null 2>&1 || true
fi

# Persist final Tab/Pane/Agent identifiers
FINAL_JSON=$(jq \
  --arg tid "$TAB_ID" \
  --arg pid "$PANE_ID" \
  --arg an "$AGENT_NAME" \
  --arg now "$(herdr_now_iso)" \
  '.lead_tab_id = $tid | .lead_pane_id = $pid | .lead_agent_name = $an | .updated_at = $now' \
  "$MISSION_FILE")
herdr_atomic_write_json "$MISSION_FILE" "$FINAL_JSON"

# Clear rollback flags (committed successfully!)
CREATED_WT=""
CREATED_BRANCH=""
CREATED_TAB=""
REGISTERED_MID=""

# Count retained landed tabs for gentle hygiene hint
LANDED_COUNT=$(python3 - "$SDIR/missions" << 'PY'
import glob, json, sys
c = 0
for p in glob.glob(sys.argv[1] + "/*.json"):
    try:
        if json.load(open(p)).get("status") == "landed":
            c += 1
    except Exception:
        pass
print(c)
PY
)

jq -n \
  --arg mid "$MISSION_ID" \
  --arg slug "$SLUG" \
  --arg tab_id "$TAB_ID" \
  --arg pane_id "$PANE_ID" \
  --arg agent "$AGENT_NAME" \
  --arg branch "$MISSION_BRANCH" \
  --arg wt "$MISSION_WT" \
  --arg target "$TARGET_BRANCH" \
  --arg delivery "$DELIVERY_MODE" \
  --argjson overlaps "$OVERLAP_JSON" \
  --argjson landed_retained "$LANDED_COUNT" \
  '{
    mission_id: $mid, slug: $slug, status: "planning",
    tab_label: ("◆" + $slug), tab_id: $tab_id, pane_id: $pane_id, agent_name: $agent,
    branch: $branch, worktree: $wt, target_branch: $target, delivery_mode: $delivery,
    overlaps: $overlaps,
    hygiene_hint: (if $landed_retained >= 3 then ("已有 " + ($landed_retained|tostring) + " 个已合入 Lead Tab 保留中，验收后可运行 herdr-mission-clean.sh --all-landed 清理") else null end)
  }'
