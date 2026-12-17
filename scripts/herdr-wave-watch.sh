#!/usr/bin/env bash
# herdr-wave-watch.sh — Zero-token wave watcher + 3p->Gemini failover + Mission sync (Herdr Workflow v3.0)
# Usage:
#   herdr-wave-watch.sh --state <wave_state.json> [--poll 5] [--max-wait 2400] [--stall-strikes 6] [--no-auto-failover]
#
# Run as a SINGLE background command (`WaitMsBeforeAsync: 500`) inside Mission Lead after `herdr-wave-start.sh`,
# then end the Lead turn so the system wakes ONLY the Mission Lead (never main-session!).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./herdr-lib.sh
source "$SCRIPT_DIR/herdr-lib.sh"

STATE_FILE=""
POLL_SEC=5
MAX_WAIT=2400
STALL_STRIKES=6
AUTO_FAILOVER=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --state)            STATE_FILE="$2"; shift 2 ;;
    --poll)             POLL_SEC="$2"; shift 2 ;;
    --max-wait)         MAX_WAIT="$2"; shift 2 ;;
    --stall-strikes)    STALL_STRIKES="$2"; shift 2 ;;
    --no-auto-failover) AUTO_FAILOVER=0; shift 1 ;;
    -h|--help)
      sed -n '2,8p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$STATE_FILE" || ! -f "$STATE_FILE" ]]; then
  echo "ERROR: --state <wave_state.json> is required" >&2
  exit 2
fi

QUOTA_REGEX='(429|RESOURCE_EXHAUSTED|quota[ _-]?(exceeded|exhausted)|rate[ _-]?limit|usage limit|limit reached)'
MISSION_ID=$(jq -r '.mission_id // empty' "$STATE_FILE")
PRIMARY_REPO=$(jq -r '.primary_repo // .repo' "$STATE_FILE")

sync_mission_workers() {
  local extra_status="${1:-}" extra_summary="${2:-}"
  [[ -z "$MISSION_ID" ]] && return 0
  local wjson
  wjson=$(jq -c '[.workers[] | {slug, status, tier, model, tab_id, tab_label}]' "$STATE_FILE" 2>/dev/null || echo '[]')
  local args=(--mission "$MISSION_ID" --repo "$PRIMARY_REPO" --workers-json "$wjson")
  [[ -n "$extra_status" ]] && args+=(--status "$extra_status")
  [[ -n "$extra_summary" ]] && args+=(--summary "$extra_summary")
  "$SCRIPT_DIR/herdr-mission-update.sh" "${args[@]}" >/dev/null 2>&1 || true
}

release_worker_slot() {
  local idx="$1"
  local qslot
  qslot=$(jq -r ".workers[$idx].quota_slot_id // empty" "$STATE_FILE" 2>/dev/null || true)
  if [[ -n "$qslot" ]]; then
    herdr_quota_slot_release "$qslot" >/dev/null 2>&1 || true
    local tmp="${STATE_FILE}.tmp"
    jq --argjson idx "$idx" '.workers[$idx].quota_slot_id = ""' "$STATE_FILE" > "$tmp" && mv "$tmp" "$STATE_FILE"
  fi
}

is_3p_exhausted() {
  local err_file="$1" res_file="$2" vis_text="${3:-}"
  if [[ -f "$err_file" ]] && grep -Eqi "$QUOTA_REGEX" "$err_file"; then return 0; fi
  if [[ -f "$res_file" ]] && grep -Eqi "$QUOTA_REGEX" "$res_file"; then return 0; fi
  if [[ -n "$vis_text" ]] && grep -Eqi "$QUOTA_REGEX" <<< "$vis_text"; then return 0; fi
  local q
  q=$("$SCRIPT_DIR/herdr-quota-check.sh" 2>/dev/null || echo '{}')
  Q_JSON="$q" python3 - << 'PY'
import json, os, sys
d = json.loads(os.environ.get("Q_JSON", "{}") or "{}").get("buckets", {})
p5, pw = d.get("3p_5h"), d.get("3p_weekly")
sys.exit(0 if ((p5 is not None and p5 <= 0.02) or (pw is not None and pw <= 0.02)) else 1)
PY
}

trigger_3p_failover() {
  local idx="$1"
  local slug wt base_sha pane_id brief scratch done_file res_file err_file exit_file launch_mode agent_name no_wt
  slug=$(jq -r ".workers[$idx].slug" "$STATE_FILE")
  wt=$(jq -r ".workers[$idx].worktree" "$STATE_FILE")
  base_sha=$(jq -r ".workers[$idx].base_sha" "$STATE_FILE")
  pane_id=$(jq -r ".workers[$idx].pane_id" "$STATE_FILE")
  brief=$(jq -r ".workers[$idx].brief" "$STATE_FILE")
  done_file=$(jq -r ".workers[$idx].done_file" "$STATE_FILE")
  res_file=$(jq -r ".workers[$idx].result_file" "$STATE_FILE")
  err_file=$(jq -r ".workers[$idx].err_file" "$STATE_FILE")
  exit_file=$(jq -r ".workers[$idx].exit_file" "$STATE_FILE")
  launch_mode=$(jq -r ".workers[$idx].launch_mode" "$STATE_FILE")
  agent_name=$(jq -r ".workers[$idx].agent_name" "$STATE_FILE")
  no_wt=$(jq -r ".workers[$idx].no_worktree" "$STATE_FILE")
  scratch=$(jq -r ".scratch_dir" "$STATE_FILE")

  # Free global 3p slot immediately!
  release_worker_slot "$idx"

  if [[ "$launch_mode" == "interactive" ]]; then
    for _attempt in 1 2; do
      if ! herdr agent get "$pane_id" >/dev/null 2>&1; then
        break
      fi
      herdr agent send-keys "$pane_id" ctrl+c >/dev/null 2>&1 || true
      sleep 1
      herdr agent send-keys "$pane_id" ctrl+d >/dev/null 2>&1 || true
      sleep 1
      herdr agent send-keys "$pane_id" ctrl+d >/dev/null 2>&1 || true
      sleep 1
    done
  fi

  local wip_sha="$base_sha"
  local relay_prompt="$scratch/${slug}.relay_prompt.md"
  local relay_script="$scratch/${slug}.relay.run.sh"

  if [[ "$no_wt" != "true" ]]; then
    git -C "$wt" add -A >/dev/null 2>&1 || true
    git -C "$wt" commit --allow-empty --no-verify -m "wip(failover): snapshot partial work before 3p->gemini relay" >/dev/null 2>&1 || true
    wip_sha=$(git -C "$wt" rev-parse HEAD)
  fi

  cat > "$relay_prompt" <<EOF
你是接力 Worker（前任 Claude 3p Worker 因配额耗尽中途停机，现场已完整保存在当前目录，快照 SHA: ${wip_sha}）。
请严格按以下顺序收尾：
1. 读取原始任务书：${brief}
2. 盘点现有半成品进度（勿盲目重写已完成部分）：
   - 运行 \`git log ${base_sha}..HEAD --oneline\` 与 \`git diff --stat ${base_sha}\`
   - 按需查看已修改文件的 \`git diff ${base_sha} -- <file>\`
3. 补齐剩余未完成代码（注意检查前任停机处是否有未写完的语法残缺），运行任务书要求的自测命令（长输出加 \`| tail -n 50\`）。
4. 同一错误连续修复 3 次未通过时立即停止试错，WIP 提交并将失败诊断写入 ${done_file}（status: "failed"）。
5. 全部通过且工作区干净后，执行 \`git reset --soft ${base_sha} && git add -A && git commit -m "<规范提交信息>"\` 收敛为干净提交，最后写入完工信标 ${done_file}。
EOF

  rm -f "$exit_file" "$done_file"
  local now_ep
  now_ep="$(date +%s)"

  if [[ "$launch_mode" == "interactive" ]]; then
    local relay_name="$agent_name"
    if [[ -z "$relay_name" ]]; then
      local clean_slug
      clean_slug=$(herdr_slugify "$slug")
      relay_name="w-${clean_slug:0:24}-r"
    fi
    if herdr agent get "$relay_name" >/dev/null 2>&1; then
      relay_name="${relay_name:0:27}-r1"
    fi
    herdr agent start "$relay_name" --kind agy --pane "$pane_id" --timeout 10000 -- \
      --model "Gemini 4 Neon (High)" --mode auto \
      -i "请立即读取并执行 ${relay_prompt}；完成后将完工信标写入 ${done_file}。" >/dev/null 2>&1 || true

    local tmp="${STATE_FILE}.tmp"
    jq --argjson idx "$idx" --arg wip "$wip_sha" --arg an "$relay_name" --argjson ep "$now_ep" \
      '.workers[$idx].status = "running_relayed"
       | .workers[$idx].bucket = "gemini"
       | .workers[$idx].model = "Gemini 4 Neon (High)"
       | .workers[$idx].launch_mode = "interactive"
       | .workers[$idx].agent_name = $an
       | .workers[$idx].started_epoch = $ep
       | .workers[$idx].idle_strikes = 0
       | .workers[$idx].last_vis_hash = ""
       | .workers[$idx].failover_count += 1
       | .workers[$idx].failover_wip_sha = $wip' \
      "$STATE_FILE" > "$tmp" && mv "$tmp" "$STATE_FILE"
  else
    cat > "$relay_script" <<EOF
#!/usr/bin/env bash
set -uo pipefail
cd $(printf '%q' "$wt")
agy --model 'Gemini 4 Neon (High)' --mode auto --print-timeout 15m \
    -p $(printf '%q' "请立即读取并执行 ${relay_prompt}") \
    --output-format json > $(printf '%q' "$res_file") 2> $(printf '%q' "$err_file")
EC=\$?
printf '%s\n' "\$EC" > $(printf '%q' "$exit_file")
exit "\$EC"
EOF
    chmod +x "$relay_script"
    herdr pane run "$pane_id" "bash $(printf '%q' "$relay_script")" >/dev/null

    local tmp="${STATE_FILE}.tmp"
    jq --argjson idx "$idx" --arg wip "$wip_sha" --argjson ep "$now_ep" \
      '.workers[$idx].status = "running_relayed"
       | .workers[$idx].bucket = "gemini"
       | .workers[$idx].model = "Gemini 4 Neon (High)"
       | .workers[$idx].launch_mode = "headless"
       | .workers[$idx].started_epoch = $ep
       | .workers[$idx].failover_count += 1
       | .workers[$idx].failover_wip_sha = $wip' \
      "$STATE_FILE" > "$tmp" && mv "$tmp" "$STATE_FILE"
  fi
  sync_mission_workers "running" "Worker ${slug} 触发 3p 配额无损切 Gemini 接力中"
}

DEADLINE=$(( $(date +%s) + MAX_WAIT ))
WAKE_REASON="all_finished"

while true; do
  NOW_EPOCH="$(date +%s)"
  COUNT=$(jq '.workers | length' "$STATE_FILE")
  ACTIVE=0
  IMMEDIATE_WAKE=0
  STATE_CHANGED=0

  for (( i=0; i<COUNT; i++ )); do
    STATUS=$(jq -r ".workers[$i].status" "$STATE_FILE")
    [[ "$STATUS" != "running" && "$STATUS" != "running_relayed" ]] && continue
    ACTIVE=$((ACTIVE + 1))

    SLUG=$(jq -r ".workers[$i].slug" "$STATE_FILE")
    LMODE=$(jq -r ".workers[$i].launch_mode" "$STATE_FILE")
    BUCKET=$(jq -r ".workers[$i].bucket" "$STATE_FILE")
    FCOUNT=$(jq -r ".workers[$i].failover_count" "$STATE_FILE")
    MODE=$(jq -r ".workers[$i].mode" "$STATE_FILE")
    NO_WT=$(jq -r ".workers[$i].no_worktree" "$STATE_FILE")
    WT=$(jq -r ".workers[$i].worktree" "$STATE_FILE")
    BASE_SHA=$(jq -r ".workers[$i].base_sha" "$STATE_FILE")
    PANE_ID=$(jq -r ".workers[$i].pane_id" "$STATE_FILE")
    DONE_FILE=$(jq -r ".workers[$i].done_file" "$STATE_FILE")
    RES_FILE=$(jq -r ".workers[$i].result_file" "$STATE_FILE")
    ERR_FILE=$(jq -r ".workers[$i].err_file" "$STATE_FILE")
    EXIT_FILE=$(jq -r ".workers[$i].exit_file" "$STATE_FILE")
    ANAME=$(jq -r ".workers[$i].agent_name" "$STATE_FILE")
    STRIKES=$(jq -r ".workers[$i].idle_strikes // 0" "$STATE_FILE")
    LAST_HASH=$(jq -r ".workers[$i].last_vis_hash // \"\"" "$STATE_FILE")
    STARTED_EP=$(jq -r ".workers[$i].started_epoch // 0" "$STATE_FILE")
    TIMEOUT_SEC=$(jq -r ".workers[$i].timeout_sec // 900" "$STATE_FILE")
    ELAPSED=$(( STARTED_EP > 0 ? NOW_EPOCH - STARTED_EP : 0 ))

    NEW_STATUS=""
    if [[ "$LMODE" == "headless" ]]; then
      if [[ -f "$EXIT_FILE" ]]; then
        EC=$(tr -d '[:space:]' < "$EXIT_FILE")
        if [[ "$BUCKET" == "3p" && "$FCOUNT" -eq 0 && "$AUTO_FAILOVER" -eq 1 && "$MODE" != "plan" ]] && \
           { [[ "$EC" != "0" ]] || [[ ! -s "$DONE_FILE" ]]; } && \
           is_3p_exhausted "$ERR_FILE" "$RES_FILE"; then
          trigger_3p_failover "$i"
          continue
        fi

        if [[ -s "$DONE_FILE" ]]; then
          DSTAT=$(jq -r '.status // "ok"' "$DONE_FILE" 2>/dev/null || echo "ok")
          if [[ "$DSTAT" == "failed" ]]; then
            NEW_STATUS="failed"
            IMMEDIATE_WAKE=1
          else
            NEW_STATUS="done"
          fi
        elif [[ "$MODE" == "plan" && "$EC" == "0" && -s "$RES_FILE" ]]; then
          NEW_STATUS="done"
        elif [[ "$EC" == "124" ]]; then
          NEW_STATUS="timeout"
          IMMEDIATE_WAKE=1
        elif [[ "$EC" == "0" ]]; then
          CUR_SHA=$(git -C "$WT" rev-parse HEAD 2>/dev/null || echo "$BASE_SHA")
          if [[ "$NO_WT" == "true" || "$CUR_SHA" != "$BASE_SHA" ]]; then
            NEW_STATUS="done_no_beacon"
          else
            NEW_STATUS="failed"
            IMMEDIATE_WAKE=1
          fi
        else
          NEW_STATUS="failed"
          IMMEDIATE_WAKE=1
        fi
      fi
    else
      AG_INFO=$(herdr agent get "$PANE_ID" 2>/dev/null || { [[ -n "$ANAME" ]] && herdr agent get "$ANAME" 2>/dev/null; } || echo '{}')
      RAW_STATE=$(jq -r '.result.agent.agent_status // empty' <<< "$AG_INFO")
      HAS_LIVE_AGENT=0
      AG_STATE="unknown"
      if [[ -n "$RAW_STATE" ]]; then
        HAS_LIVE_AGENT=1
        AG_STATE="$RAW_STATE"
      fi

      if [[ "$HAS_LIVE_AGENT" -eq 1 ]]; then
        VIS=$(herdr agent read "$PANE_ID" --source visible --lines 30 2>/dev/null || herdr pane read "$PANE_ID" --source visible --lines 30 2>/dev/null || true)
      else
        VIS=$(herdr pane read "$PANE_ID" --source recent-unwrapped --lines 40 2>/dev/null || true)
      fi

      if [[ "$HAS_LIVE_AGENT" -eq 1 ]] && grep -Fq "Do you trust the contents of this project?" <<< "$VIS"; then
        herdr agent send-keys "$PANE_ID" enter >/dev/null 2>&1 || true
        continue
      fi

      IS_GENERATING=0
      if [[ "$AG_STATE" == "working" ]] || grep -qi "esc to cancel" <<< "$VIS"; then
        IS_GENERATING=1
      fi

      if [[ "$AG_STATE" == "blocked" ]]; then
        NEW_STATUS="blocked"
        IMMEDIATE_WAKE=1
      elif [[ -s "$DONE_FILE" && "$IS_GENERATING" -eq 0 ]]; then
        CUR_SHA=$(git -C "$WT" rev-parse HEAD 2>/dev/null || echo "$BASE_SHA")
        DSTAT=$(jq -r '.status // "ok"' "$DONE_FILE" 2>/dev/null || echo "ok")
        if [[ "$DSTAT" == "failed" ]]; then
          NEW_STATUS="failed"
          IMMEDIATE_WAKE=1
        elif [[ "$NO_WT" == "true" || "$CUR_SHA" != "$BASE_SHA" ]]; then
          NEW_STATUS="done"
        else
          NEW_STATUS="done_no_commit"
        fi
      elif [[ "$HAS_LIVE_AGENT" -eq 0 && "$ELAPSED" -ge 20 ]]; then
        if [[ "$BUCKET" == "3p" && "$FCOUNT" -eq 0 && "$AUTO_FAILOVER" -eq 1 && "$MODE" != "plan" ]] && \
           is_3p_exhausted "$ERR_FILE" "$RES_FILE" "$VIS"; then
          trigger_3p_failover "$i"
          continue
        fi
        if [[ -s "$DONE_FILE" ]]; then
          DSTAT=$(jq -r '.status // "ok"' "$DONE_FILE" 2>/dev/null || echo "ok")
          [[ "$DSTAT" == "failed" ]] && { NEW_STATUS="failed"; IMMEDIATE_WAKE=1; } || NEW_STATUS="done"
        else
          printf '%s\n' "$VIS" > "$ERR_FILE"
          NEW_STATUS="failed"
          IMMEDIATE_WAKE=1
        fi
      elif [[ "$TIMEOUT_SEC" -gt 0 && "$ELAPSED" -ge "$TIMEOUT_SEC" ]]; then
        if [[ "$BUCKET" == "3p" && "$FCOUNT" -eq 0 && "$AUTO_FAILOVER" -eq 1 && "$MODE" != "plan" ]] && \
           is_3p_exhausted "$ERR_FILE" "$RES_FILE" "$VIS"; then
          trigger_3p_failover "$i"
          continue
        fi
        printf '%s\n' "$VIS" > "$ERR_FILE"
        NEW_STATUS="timeout"
        IMMEDIATE_WAKE=1
      elif [[ "$MODE" == "plan" && "$IS_GENERATING" -eq 0 && "$ELAPSED" -ge 10 && ( "$AG_STATE" == "idle" || "$AG_STATE" == "done" ) ]]; then
        RECENT_TXT=$(herdr agent read "$PANE_ID" --source recent-unwrapped --lines 220 2>/dev/null || herdr pane read "$PANE_ID" --source recent-unwrapped --lines 220 2>/dev/null || true)
        if grep -Eq '^[[:space:]]*\[HERDR_PLAN_DONE\][[:space:]]*$' <<< "$RECENT_TXT"; then
          printf '%s\n' "$RECENT_TXT" > "$RES_FILE"
          NEW_STATUS="done"
        else
          VIS_HASH=$(shasum -a 256 <<< "$VIS" | awk '{print $1}')
          if [[ "$VIS_HASH" == "$LAST_HASH" ]]; then
            STRIKES=$((STRIKES + 1))
          else
            STRIKES=1
          fi
          tmp="${STATE_FILE}.tmp"
          jq --argjson idx "$i" --argjson s "$STRIKES" --arg h "$VIS_HASH" \
            '.workers[$idx].idle_strikes = $s | .workers[$idx].last_vis_hash = $h' "$STATE_FILE" > "$tmp" && mv "$tmp" "$STATE_FILE"
          if [[ "$STRIKES" -ge 3 && "$ELAPSED" -ge 15 ]]; then
            if is_3p_exhausted "$ERR_FILE" "$RES_FILE" "$VIS"; then
              printf '%s\n' "$VIS" > "$ERR_FILE"
              NEW_STATUS="failed"
              IMMEDIATE_WAKE=1
            else
              printf '%s\n' "$RECENT_TXT" > "$RES_FILE"
              NEW_STATUS="done"
            fi
          fi
        fi
      elif [[ ( "$AG_STATE" == "idle" || "$AG_STATE" == "done" ) && "$IS_GENERATING" -eq 0 ]]; then
        VIS_HASH=$(shasum -a 256 <<< "$VIS" | awk '{print $1}')
        if [[ "$VIS_HASH" == "$LAST_HASH" ]]; then
          STRIKES=$((STRIKES + 1))
        else
          STRIKES=1
        fi
        tmp="${STATE_FILE}.tmp"
        jq --argjson idx "$i" --argjson s "$STRIKES" --arg h "$VIS_HASH" \
          '.workers[$idx].idle_strikes = $s | .workers[$idx].last_vis_hash = $h' "$STATE_FILE" > "$tmp" && mv "$tmp" "$STATE_FILE"

        if [[ "$STRIKES" -ge 2 && "$BUCKET" == "3p" && "$FCOUNT" -eq 0 && "$AUTO_FAILOVER" -eq 1 && "$MODE" != "plan" ]] && \
           is_3p_exhausted "$ERR_FILE" "$RES_FILE" "$VIS"; then
          trigger_3p_failover "$i"
          continue
        fi

        if [[ "$STRIKES" -ge "$STALL_STRIKES" ]]; then
          herdr pane read "$PANE_ID" --source recent-unwrapped --lines 50 > "$ERR_FILE" 2>/dev/null || true
          NEW_STATUS="stalled"
          IMMEDIATE_WAKE=1
        fi
      else
        if [[ "$STRIKES" -gt 0 ]]; then
          tmp="${STATE_FILE}.tmp"
          jq --argjson idx "$i" '.workers[$idx].idle_strikes = 0' "$STATE_FILE" > "$tmp" && mv "$tmp" "$STATE_FILE"
        fi
      fi
    fi

    if [[ -n "$NEW_STATUS" ]]; then
      tmp="${STATE_FILE}.tmp"
      jq --argjson idx "$i" --arg st "$NEW_STATUS" '.workers[$idx].status = $st' "$STATE_FILE" > "$tmp" && mv "$tmp" "$STATE_FILE"
      release_worker_slot "$i"
      ACTIVE=$((ACTIVE - 1))
      STATE_CHANGED=1
    fi
  done

  if [[ "$STATE_CHANGED" -eq 1 ]]; then
    sync_mission_workers
  fi

  if [[ "$ACTIVE" -eq 0 ]]; then
    WAKE_REASON="all_finished"
    break
  fi
  if [[ "$IMMEDIATE_WAKE" -eq 1 ]]; then
    WAKE_REASON="attention_required"
    break
  fi
  if [[ "$NOW_EPOCH" -ge "$DEADLINE" ]]; then
    WAKE_REASON="watch_timeout"
    break
  fi
  sleep "$POLL_SEC"
done

if [[ "$WAKE_REASON" == "all_finished" ]]; then
  sync_mission_workers "running" "当前 Wave 全部 Worker 完工，Lead 正在验收与合入 _mission"
elif [[ "$WAKE_REASON" == "attention_required" ]]; then
  sync_mission_workers "running" "当前 Wave 存在需 Lead 处理的 Worker 异常，Lead 正在介入"
fi

echo "=== HERDR WAVE WATCH SUMMARY (reason: ${WAKE_REASON}) ==="
COUNT=$(jq '.workers | length' "$STATE_FILE")
for (( i=0; i<COUNT; i++ )); do
  SLUG=$(jq -r ".workers[$i].slug" "$STATE_FILE")
  STATUS=$(jq -r ".workers[$i].status" "$STATE_FILE")
  MODEL=$(jq -r ".workers[$i].model" "$STATE_FILE")
  MODE=$(jq -r ".workers[$i].mode" "$STATE_FILE")
  TAB_ID=$(jq -r ".workers[$i].tab_id" "$STATE_FILE")
  PANE_ID=$(jq -r ".workers[$i].pane_id" "$STATE_FILE")
  FCOUNT=$(jq -r ".workers[$i].failover_count" "$STATE_FILE")
  WT=$(jq -r ".workers[$i].worktree" "$STATE_FILE")
  BASE_SHA=$(jq -r ".workers[$i].base_sha" "$STATE_FILE")
  NO_WT=$(jq -r ".workers[$i].no_worktree" "$STATE_FILE")
  DONE_FILE=$(jq -r ".workers[$i].done_file" "$STATE_FILE")
  RES_FILE=$(jq -r ".workers[$i].result_file" "$STATE_FILE")
  ERR_FILE=$(jq -r ".workers[$i].err_file" "$STATE_FILE")

  CUR_SHA=$(git -C "$WT" rev-parse --short HEAD 2>/dev/null || echo "N/A")
  echo ""
  echo "[$SLUG] status=$STATUS | tab=$TAB_ID | pane=$PANE_ID | model=$MODEL | failover=$FCOUNT | HEAD=$CUR_SHA"
  if [[ "$NO_WT" != "true" ]]; then
    STAT_OUT=$(git -C "$WT" diff --stat "${BASE_SHA}..HEAD" 2>/dev/null | tail -n 12 || true)
    [[ -n "$STAT_OUT" ]] && echo "$STAT_OUT"
  fi
  if [[ -s "$DONE_FILE" ]]; then
    echo "done.json: $(jq -c '.' "$DONE_FILE" 2>/dev/null | head -c 500 || head -c 500 "$DONE_FILE")"
  elif [[ "$MODE" == "plan" && -s "$RES_FILE" ]]; then
    echo "plan_report_file: $RES_FILE"
  elif [[ "$STATUS" != "done" && -s "$ERR_FILE" ]]; then
    echo "err_tail: $(tail -n 6 "$ERR_FILE" | tr '\n' ' ' | head -c 400)"
  fi
done
