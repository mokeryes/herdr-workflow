#!/usr/bin/env bash
# install.sh — Idempotent installer for Herdr Workflow v3.0
# Syncs SKILL.md, scripts/, hooks/ -> ~/.agents/skills/herdr-workflow/ (and ~/.gemini/config/skills/herdr-workflow symlink),
# syncs rules/GEMINI.md -> ~/.gemini/config/GEMINI.md, and merges the "herdr-missions" lifecycle hook into ~/.gemini/config/hooks.json.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL_DST="$HOME/.agents/skills/herdr-workflow"
GEMINI_CFG="$HOME/.gemini/config"
GEMINI_SKILL_LINK="$GEMINI_CFG/skills/herdr-workflow"
HOOKS_JSON="$GEMINI_CFG/hooks.json"
GEMINI_MD="$GEMINI_CFG/GEMINI.md"

SKIP_GEMINI_MD=0
SKIP_HOOKS=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-gemini-md) SKIP_GEMINI_MD=1; shift 1 ;;
    --skip-hooks)     SKIP_HOOKS=1; shift 1 ;;
    -h|--help)
      sed -n '2,4p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$SKILL_DST/scripts" "$SKILL_DST/hooks" "$GEMINI_CFG/skills"

# 1. Sync SKILL.md, scripts/, hooks/
cp "$REPO_ROOT/SKILL.md" "$SKILL_DST/SKILL.md"
cp "$REPO_ROOT/scripts/"*.sh "$SKILL_DST/scripts/"
cp "$REPO_ROOT/hooks/"*.py "$SKILL_DST/hooks/"
chmod +x "$SKILL_DST/scripts/"*.sh "$SKILL_DST/hooks/"*.py
chmod +x "$REPO_ROOT/scripts/"*.sh "$REPO_ROOT/hooks/"*.py

# Ensure symlink from ~/.gemini/config/skills/herdr-workflow -> ~/.agents/skills/herdr-workflow
if [[ ! -e "$GEMINI_SKILL_LINK" ]]; then
  ln -s "../../../.agents/skills/herdr-workflow" "$GEMINI_SKILL_LINK"
fi
echo "[OK] Synced skill, scripts & hooks -> $SKILL_DST"

# 2. Sync rules/GEMINI.md -> ~/.gemini/config/GEMINI.md
if [[ "$SKIP_GEMINI_MD" -eq 0 && -f "$REPO_ROOT/rules/GEMINI.md" ]]; then
  cp "$REPO_ROOT/rules/GEMINI.md" "$GEMINI_MD"
  echo "[OK] Synced global rules -> $GEMINI_MD"
fi

# 3. Merge "herdr-missions" hook cleanly into ~/.gemini/config/hooks.json (preserving all existing hooks)
if [[ "$SKIP_HOOKS" -eq 0 ]]; then
  HOOK_CMD="python3 $HOME/.agents/skills/herdr-workflow/hooks/herdr-main-sync.py"
  python3 - "$HOOKS_JSON" "$HOOK_CMD" << 'PY'
import json, os, sys, tempfile

hooks_path, hook_cmd = sys.argv[1], sys.argv[2]
data = {}
if os.path.isfile(hooks_path):
    with open(hooks_path, "r", encoding="utf-8") as f:
        content = f.read().strip()
        if content:
            data = json.loads(content)

data["herdr-missions"] = {
    "SessionStart": [
        {
            "type": "command",
            "command": hook_cmd,
            "timeout": 5
        }
    ],
    "PreInvocation": [
        {
            "type": "command",
            "command": hook_cmd,
            "timeout": 5
        }
    ]
}

d = os.path.dirname(hooks_path)
os.makedirs(d, exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix=".hooks.", suffix=".tmp", dir=d)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as out:
        json.dump(data, out, ensure_ascii=False, indent=2)
        out.write("\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, hooks_path)
except Exception:
    if os.path.exists(tmp):
        os.unlink(tmp)
    raise
print(f"[OK] Merged 'herdr-missions' hook into {hooks_path} (keys: {', '.join(data.keys())})")
PY
fi

echo "Herdr Workflow v3.0 installed successfully."
