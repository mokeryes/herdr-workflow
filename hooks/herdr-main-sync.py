#!/usr/bin/env python3
"""
herdr-main-sync.py — Antigravity SessionStart / PreInvocation lifecycle hook (Herdr Workflow v3.0)

Gives main-session persistent, lifecycle-bound awareness of every spawned Mission session:
- Runs ONLY for main-session (auto-skips Mission Leads, Wave Workers, and /.worktrees/ paths).
- Ultra-fast (~2ms) when no active missions exist; injects 0 tokens when state is unchanged.
- Automatically re-syncs after /compact (detects trajectory step drop) or new main-session startup.
- Automatically triggers safe lazy GC when a retained landed/branch_ready Lead Tab was closed by user,
  and drops finished missions from main-session's active view the moment their lifecycle ends.
"""

import glob
import hashlib
import json
import os
import subprocess
import sys
import tempfile


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def find_git_common_dir(start_dir):
    cur = os.path.abspath(start_dir)
    while True:
        dot_git = os.path.join(cur, ".git")
        if os.path.isdir(dot_git):
            return dot_git, cur
        if os.path.isfile(dot_git):
            try:
                line = open(dot_git, "r", encoding="utf-8").read().strip()
                if line.startswith("gitdir:"):
                    gdir = line.split(":", 1)[1].strip()
                    if not os.path.isabs(gdir):
                        gdir = os.path.normpath(os.path.join(cur, gdir))
                    cfile = os.path.join(gdir, "commondir")
                    if os.path.isfile(cfile):
                        rel = open(cfile, "r", encoding="utf-8").read().strip()
                        cdir = rel if os.path.isabs(rel) else os.path.normpath(os.path.join(gdir, rel))
                        primary = os.path.dirname(cdir) if os.path.basename(cdir) == ".git" else cur
                        return cdir, primary
                    return gdir, cur
            except Exception:
                return None, None
        parent = os.path.dirname(cur)
        if parent == cur:
            return None, None
        cur = parent


def load_active_missions(missions_dir):
    items = []
    for p in sorted(glob.glob(os.path.join(missions_dir, "*.json"))):
        try:
            with open(p, "r", encoding="utf-8") as f:
                d = json.load(f)
            if isinstance(d, dict) and d.get("mission_id"):
                items.append(d)
        except Exception:
            continue
    items.sort(key=lambda x: x.get("created_at", ""))
    return items


def maybe_run_lazy_gc(primary_repo, missions):
    if os.environ.get("HERDR_ENV") != "1":
        return False
    # Only probe Herdr if at least one mission has a lead_tab_id
    has_tab = any(m.get("lead_tab_id") and m.get("status") != "queued" for m in missions)
    if not has_tab:
        return False

    try:
        res = subprocess.run(
            ["herdr", "tab", "list"],
            capture_output=True,
            text=True,
            timeout=1.5,
        )
        if res.returncode != 0:
            return False
        data = json.loads(res.stdout or "{}")
        tabs = data.get("result", {}).get("tabs")
        if not isinstance(tabs, list):
            return False
        live_ids = {t.get("tab_id") for t in tabs if isinstance(t, dict) and t.get("tab_id")}
    except Exception:
        return False

    # Check if any mission's tab disappeared
    needs_gc = False
    for m in missions:
        tid = m.get("lead_tab_id")
        st = m.get("status")
        if tid and st not in ("queued", "abandoned") and tid not in live_ids:
            needs_gc = True
            break

    if not needs_gc:
        return False

    # Delegate cleanup to herdr-mission-clean.sh --gc
    script_dir = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts"))
    clean_sh = os.path.join(script_dir, "herdr-mission-clean.sh")
    if not os.path.isfile(clean_sh):
        clean_sh = os.path.expanduser("~/.gemini/config/skills/herdr-workflow/scripts/herdr-mission-clean.sh")
    if os.path.isfile(clean_sh):
        try:
            subprocess.run(
                ["bash", clean_sh, "--repo", primary_repo, "--gc"],
                capture_output=True,
                text=True,
                timeout=4.0,
            )
            return True
        except Exception:
            return False
    return False


def format_snapshot(missions):
    icons = {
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
    }
    lines = []
    canonical = []
    for m in missions:
        st = m.get("status", "?")
        ph = m.get("phase", "")
        ic = icons.get(st, "•")
        slug = m.get("slug", "?")
        mid = m.get("mission_id", "")
        delivery = m.get("delivery_mode", "merge")
        branch = m.get("branch", "")
        target = m.get("target_branch", "")
        ws = (m.get("write_set") or [])[:5]
        workers = m.get("active_workers") or []
        summary = (m.get("summary") or m.get("goal") or "").replace("\n", " ").strip()[:100]

        if delivery == "branch":
            route = f"branch:{branch} (独立待测)"
        else:
            route = f"{branch}->{target}" if branch else f"-> {target}"

        w_part = ""
        if workers:
            w_desc = ",".join(f"{w.get('slug','?')}:{w.get('status','?')}" for w in workers[:5])
            w_part = f" workers=[{w_desc}]"

        ws_part = f" ws=[{','.join(ws)}]" if ws else ""
        lines.append(f"- {ic} {slug} ({mid}) [{st}/{ph}]{w_part} | {route}{ws_part} | {summary}")
        canonical.append({
            "id": mid,
            "st": st,
            "ph": ph,
            "b": branch,
            "t": target,
            "ws": ws,
            "w": [(w.get("slug"), w.get("status")) for w in workers],
            "s": summary,
        })

    digest = hashlib.sha256(json.dumps(canonical, sort_keys=True, ensure_ascii=False).encode("utf-8")).hexdigest()[:16]
    text = (
        f"[Herdr Missions 实时持久化同步（共 {len(missions)} 个活跃派驻分身）]\n"
        + "\n".join(lines)
        + "\n注：以上分身状态与对应 Lead Tab 生命周期严格绑定；验收后关掉 Tab 即自动移出。派新需求前请参考上述写集，热点重叠时可提示并行或 --after 串联。"
    )
    return text, digest


def load_sync_state(state_path):
    try:
        if os.path.isfile(state_path):
            return json.load(open(state_path, "r", encoding="utf-8"))
    except Exception:
        pass
    return {}


def save_sync_state(state_path, data):
    try:
        d = os.path.dirname(state_path)
        os.makedirs(d, exist_ok=True)
        fd, tmp = tempfile.mkstemp(prefix=".hsync.", suffix=".tmp", dir=d)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False)
        os.replace(tmp, state_path)
    except Exception:
        pass


def main():
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw) if raw.strip() else {}
    except Exception:
        emit({})
        return

    # 1. Never inject into Mission Leads or Wave Workers
    if os.environ.get("HERDR_ROLE") in ("mission_lead", "wave_worker"):
        emit({})
        return

    hook_event = payload.get("hookEventName") or ""
    if hook_event == "PreInvocation":
        inv_num = payload.get("invocationNum", 0)
        if inv_num != 0:
            emit({})
            return

    cwd = payload.get("cwd") or ""
    if not cwd:
        wps = payload.get("workspacePaths") or []
        if wps:
            cwd = wps[0]
    if not cwd:
        cwd = os.getcwd()

    # Never inject into worktree sessions even if env var wasn't inherited
    if "/.worktrees/" in cwd.replace("\\", "/"):
        emit({})
        return

    git_common, primary_repo = find_git_common_dir(cwd)
    if not git_common:
        emit({})
        return

    missions_dir = os.path.join(git_common, "herdr", "missions")
    if not os.path.isdir(missions_dir):
        emit({})
        return

    missions = load_active_missions(missions_dir)
    if missions and maybe_run_lazy_gc(primary_repo, missions):
        missions = load_active_missions(missions_dir)

    conv_id = payload.get("conversationId") or "default"
    art_dir = payload.get("artifactDirectoryPath") or ""
    if art_dir:
        state_path = os.path.join(art_dir, "scratch", ".herdr_sync_state.json")
    else:
        state_path = os.path.join(git_common, "herdr", "scratch", f".sync_{conv_id}.json")

    state = load_sync_state(state_path)
    rec = state.get(conv_id, {}) if isinstance(state, dict) else {}
    prev_hash = rec.get("hash", "")
    prev_had_active = bool(rec.get("had_active", False))
    prev_steps = rec.get("steps")
    cur_steps = payload.get("initialNumSteps")

    is_session_start = (hook_event == "SessionStart")
    was_compacted = (
        isinstance(cur_steps, int)
        and isinstance(prev_steps, int)
        and cur_steps < prev_steps
    )

    if missions:
        snap_text, snap_hash = format_snapshot(missions)
        should_inject = is_session_start or was_compacted or (snap_hash != prev_hash)
        state[conv_id] = {
            "hash": snap_hash,
            "had_active": True,
            "steps": cur_steps if isinstance(cur_steps, int) else prev_steps,
        }
        save_sync_state(state_path, state)
        if should_inject:
            emit({
                "injectSteps": [
                    {
                        "systemMessage": {
                            "systemMessage": snap_text
                        }
                    }
                ]
            })
            return
        emit({})
        return

    # Zero active missions right now
    if prev_had_active:
        state[conv_id] = {
            "hash": "EMPTY",
            "had_active": False,
            "steps": cur_steps if isinstance(cur_steps, int) else prev_steps,
        }
        save_sync_state(state_path, state)
        emit({
            "injectSteps": [
                {
                    "systemMessage": {
                        "systemMessage": "[Herdr Missions 状态同步] 此前派出的全部 Mission 已结束生命周期并清理完毕，当前无在途分身。"
                    }
                }
            ]
        })
        return

    emit({})


if __name__ == "__main__":
    main()
