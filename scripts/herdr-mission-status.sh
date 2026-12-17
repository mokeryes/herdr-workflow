#!/usr/bin/env bash
# herdr-mission-status.sh — Read-only persistent Mission status board (Herdr Workflow v3.0)
# Usage:
#   herdr-mission-status.sh [--repo <path>] [--brief] [--json] [--include-archived] [--no-gc]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./herdr-lib.sh
source "$SCRIPT_DIR/herdr-lib.sh"

REPO="${HERDR_REPO:-$PWD}"
BRIEF=0
JSON_OUT=0
INCLUDE_ARCHIVED=0
NO_GC=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)             REPO="$2"; shift 2 ;;
    --brief)            BRIEF=1; shift 1 ;;
    --json)             JSON_OUT=1; shift 1 ;;
    --include-archived) INCLUDE_ARCHIVED=1; shift 1 ;;
    --no-gc)            NO_GC=1; shift 1 ;;
    -h|--help)
      sed -n '2,4p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

PRIMARY_REPO=$(herdr_primary_repo "$REPO")
SDIR=$(herdr_state_dir "$PRIMARY_REPO")

if [[ "$NO_GC" -eq 0 ]]; then
  herdr_gc_closed_missions "$PRIMARY_REPO" || true
fi

python3 - "$SDIR" "$BRIEF" "$JSON_OUT" "$INCLUDE_ARCHIVED" << 'PY'
import glob, json, os, sys

sdir, brief, json_out, inc_arch = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])

def load_dir(path):
    items = []
    for p in sorted(glob.glob(os.path.join(path, "*.json"))):
        try:
            items.append(json.load(open(p, "r", encoding="utf-8")))
        except Exception:
            pass
    items.sort(key=lambda x: x.get("created_at", ""))
    return items

active = load_dir(os.path.join(sdir, "missions"))
archived = load_dir(os.path.join(sdir, "archive")) if inc_arch else []

if json_out:
    out = {"active": active}
    if inc_arch:
        out["archived"] = archived
    print(json.dumps(out, ensure_ascii=False, indent=2))
    sys.exit(0)

if not active and not archived:
    print("当前无活跃 Mission（主仓库干净待命）。")
    sys.exit(0)

ICONS = {
    "queued": "⏳",
    "planning": "◆",
    "running": "◆",
    "landing": "◆",
    "blocked": "⚠",
    "failed": "✗",
    "ready_to_land": "⚠",
    "abandoned": "⊘",
    "branch_ready": "⚑",
    "landed": "✓",
    "cleaned": "·",
}

landed_retained = 0
if brief:
    for m in active:
        st = m.get("status", "?")
        if st == "landed":
            landed_retained += 1
        ic = ICONS.get(st, "•")
        slug = m.get("slug", "?")
        mid = m.get("mission_id", "")
        phase = m.get("phase", "")
        delivery = m.get("delivery_mode", "merge")
        target = m.get("target_branch", "")
        branch = m.get("branch", "")
        ws = ",".join((m.get("write_set") or [])[:4])
        workers = m.get("active_workers") or []
        w_str = f" workers={len(workers)}" if workers else ""
        route = f"{branch} (branch-only)" if delivery == "branch" else f"{branch} -> {target}"
        summ = (m.get("summary") or m.get("goal") or "").replace("\n", " ")[:90]
        ws_part = f" | ws=[{ws}]" if ws else ""
        print(f"{ic} {slug} ({mid}) [{st}/{phase}]{w_str} | {route}{ws_part} | {summ}")
    if landed_retained >= 3:
        print(f"提示：已有 {landed_retained} 个已合入 Lead Tab 保留待验收，可运行 herdr-mission-clean.sh --all-landed 清理。")
    sys.exit(0)

print(f"=== Herdr Active Missions ({len(active)}) ===")
for m in active:
    st = m.get("status", "?")
    if st == "landed":
        landed_retained += 1
    ic = ICONS.get(st, "•")
    slug = m.get("slug", "?")
    mid = m.get("mission_id", "")
    phase = m.get("phase", "")
    delivery = m.get("delivery_mode", "merge")
    target = m.get("target_branch", "")
    branch = m.get("branch", "")
    tab = m.get("lead_tab_id") or "-"
    wt = m.get("worktree") or "-"
    ws = ", ".join(m.get("write_set") or []) or "(未声明)"
    workers = m.get("active_workers") or []
    goal = m.get("goal") or ""
    summ = m.get("summary") or ""
    print(f"\n{ic} [{slug}] id={mid} | status={st} ({phase}) | tab={tab}")
    print(f"   goal    : {goal}")
    print(f"   git     : {branch} -> {target} (delivery={delivery})")
    print(f"   worktree: {wt}")
    print(f"   writeSet: {ws}")
    if workers:
        wlist = ", ".join(f"{w.get('slug','?')}({w.get('status','?')})" for w in workers)
        print(f"   workers : {wlist}")
    if summ:
        print(f"   latest  : {summ}")

if landed_retained >= 3:
    print(f"\n[提示] 当前有 {landed_retained} 个已合入 Lead Tab 保留待验收，确认完毕可运行 herdr-mission-clean.sh --all-landed 清理。")

if archived:
    print(f"\n=== Archived Missions ({len(archived)}) ===")
    for m in archived[-10:]:
        print(f"· {m.get('slug')} ({m.get('mission_id')}) cleaned_at={m.get('cleaned_at','')} reason={m.get('cleaned_reason','')}")
PY
