#!/usr/bin/env bash
# test-v3.sh — End-to-end automated verification suite for Herdr Workflow v3.0
# Uses isolated temp Git repo + mock `herdr` and `agy` binaries; leaves host ~/.gemini untouched!
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$REPO_ROOT/scripts"
HOOK="$REPO_ROOT/hooks/herdr-main-sync.py"

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/herdr-v3-test.XXXXXX")
trap 'rm -rf "$TMP_ROOT"' EXIT

MOCK_BIN="$TMP_ROOT/bin"
MOCK_STATE="$TMP_ROOT/mock_herdr_tabs.json"
FAKE_GLOBAL="$TMP_ROOT/fake_gemini"
PROJECT="$TMP_ROOT/demo-app"
mkdir -p "$MOCK_BIN" "$FAKE_GLOBAL" "$PROJECT"

echo '{"next_id": 10, "tabs": []}' > "$MOCK_STATE"
echo '{"trustedWorkspaces": ["/existing/project"]}' > "$FAKE_GLOBAL/settings.json"

# Mock `herdr` CLI supporting tab create/list/rename/close, agent start/get/read/send-keys, pane read/run, notification show
cat > "$MOCK_BIN/herdr" << 'EOF'
#!/usr/bin/env python3
import json, os, sys

state_path = os.environ["MOCK_HERDR_STATE"]
log_path = os.environ["MOCK_HERDR_LOG"]

def load():
    return json.load(open(state_path, "r", encoding="utf-8"))

def save(d):
    with open(state_path, "w", encoding="utf-8") as f:
        json.dump(d, f)

args = sys.argv[1:]
with open(log_path, "a", encoding="utf-8") as lf:
    lf.write("herdr " + " ".join(args) + "\n")

if not args:
    sys.exit(0)

if args[0] == "tab":
    sub = args[1] if len(args) > 1 else ""
    d = load()
    if sub == "create":
        label = ""
        cwd = ""
        i = 2
        while i < len(args):
            if args[i] == "--label":
                label = args[i+1]; i += 2
            elif args[i] == "--cwd":
                cwd = args[i+1]; i += 2
            elif args[i] in ("--workspace", "--env"):
                i += 2
            else:
                i += 1
        nid = d["next_id"]
        d["next_id"] = nid + 1
        tid = f"w1:t{nid}"
        pid = f"w1:p{nid}"
        d["tabs"].append({"tab_id": tid, "pane_id": pid, "label": label, "cwd": cwd})
        save(d)
        print(json.dumps({"result": {"tab": {"tab_id": tid, "label": label}, "root_pane": {"pane_id": pid}}}))
        sys.exit(0)
    elif sub == "list":
        print(json.dumps({"result": {"tabs": d["tabs"]}}))
        sys.exit(0)
    elif sub == "rename":
        tid, new_lbl = args[2], args[3]
        for t in d["tabs"]:
            if t["tab_id"] == tid:
                t["label"] = new_lbl
        save(d)
        print(json.dumps({"result": {"ok": True}}))
        sys.exit(0)
    elif sub == "close":
        tid = args[2]
        d["tabs"] = [t for t in d["tabs"] if t["tab_id"] != tid]
        save(d)
        print(json.dumps({"result": {"ok": True}}))
        sys.exit(0)

elif args[0] == "agent":
    sub = args[1] if len(args) > 1 else ""
    if sub == "start":
        print(json.dumps({"result": {"agent": {"agent_status": "working"}}}))
        sys.exit(0)
    elif sub == "get":
        sys.exit(1)
    elif sub == "read":
        print("working...")
        sys.exit(0)
    elif sub == "send-keys":
        sys.exit(0)

elif args[0] == "pane":
    print("")
    sys.exit(0)

elif args[0] == "notification":
    print(json.dumps({"result": {"ok": True}}))
    sys.exit(0)

print("{}")
EOF
chmod +x "$MOCK_BIN/herdr"

# Mock `agy` CLI returning green 3p quota
cat > "$MOCK_BIN/agy" << 'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "usage" ]]; then
  cat << 'JSON'
{"command":{"data":{"groups":[{"buckets":[
  {"id":"gemini-5h","remaining_fraction":0.92},
  {"id":"gemini-weekly","remaining_fraction":0.88},
  {"id":"3p-5h","remaining_fraction":0.80},
  {"id":"3p-weekly","remaining_fraction":0.75}
]}]}}}
JSON
  exit 0
fi
exit 0
EOF
chmod +x "$MOCK_BIN/agy"

export PATH="$MOCK_BIN:$PATH"
export MOCK_HERDR_STATE="$MOCK_STATE"
export MOCK_HERDR_LOG="$TMP_ROOT/mock_herdr.log"
export HERDR_ENV=1
export HERDR_WORKSPACE_ID="w1"
export HERDR_TAB_ID="w1:t0"
export HERDR_PANE_ID="w1:p0"
export HERDR_SETTINGS_JSON="$FAKE_GLOBAL/settings.json"
export HERDR_GLOBAL_DIR="$FAKE_GLOBAL"

# Initialize test git repo with main & dev branches
git -C "$PROJECT" init -b main >/dev/null 2>&1
git -C "$PROJECT" config user.email "test@herdr.local"
git -C "$PROJECT" config user.name "Herdr Test"
echo "v1" > "$PROJECT/README.md"
echo "base" > "$PROJECT/shared.txt"
git -C "$PROJECT" add -A && git -C "$PROJECT" commit -m "init" >/dev/null
git -C "$PROJECT" branch dev main

PASS=0
FAIL=0
assert_eq() {
  local name="$1" got="$2" exp="$3"
  if [[ "$got" == "$exp" ]]; then
    echo "  [PASS] $name"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] $name: expected '$exp', got '$got'" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_contains() {
  local name="$1" hay="$2" needle="$3"
  if grep -Fq "$needle" <<< "$hay"; then
    echo "  [PASS] $name"
    PASS=$((PASS + 1))
  else
    echo "  [FAIL] $name: expected to contain '$needle', got '$hay'" >&2
    FAIL=$((FAIL + 1))
  fi
}

echo "=== 1. Syntax check all scripts & hook ==="
for s in "$SCRIPTS"/*.sh; do
  bash -n "$s"
done
python3 -m py_compile "$HOOK"
echo "  [PASS] All scripts and hook pass syntax check"
PASS=$((PASS + 1))

echo "=== 2. Concurrent Mission Spawn (non-blocking, multi-branch, write-set overlap, --after queueing) ==="
echo "# Mission A: Auth on dev" > "$TMP_ROOT/a.md"
echo "# Mission B: Export on dev (non-overlapping)" > "$TMP_ROOT/b.md"
echo "# Mission C: Editor standalone branch" > "$TMP_ROOT/c.md"
echo "# Mission D: Auth v2 queued --after A" > "$TMP_ROOT/d.md"

SPAWN_A=$("$SCRIPTS/herdr-mission-spawn.sh" --repo "$PROJECT" --slug auth --brief "$TMP_ROOT/a.md" \
  --target dev --write-set "src/auth/*,shared.txt" --verify-cmd "test -f README.md")
MID_A=$(jq -r '.mission_id' <<< "$SPAWN_A")
WT_A=$(jq -r '.worktree' <<< "$SPAWN_A")
TAB_A=$(jq -r '.tab_id' <<< "$SPAWN_A")
assert_eq "Mission A spawned on target=dev" "$(jq -r '.target_branch' <<< "$SPAWN_A")" "dev"
assert_eq "Mission A Tab label ◆auth" "$(jq -r '.tab_label' <<< "$SPAWN_A")" "◆auth"

SPAWN_B=$("$SCRIPTS/herdr-mission-spawn.sh" --repo "$PROJECT" --slug export --brief "$TMP_ROOT/b.md" \
  --target dev --write-set "src/export/*,shared.txt" --verify-cmd "test -f README.md")
MID_B=$(jq -r '.mission_id' <<< "$SPAWN_B")
WT_B=$(jq -r '.worktree' <<< "$SPAWN_B")
TAB_B=$(jq -r '.tab_id' <<< "$SPAWN_B")
assert_eq "Mission B detected same-target overlap with auth" "$(jq -r '.overlaps.same_target_overlaps[0].slug' <<< "$SPAWN_B")" "auth"

SPAWN_C=$("$SCRIPTS/herdr-mission-spawn.sh" --repo "$PROJECT" --slug editor --brief "$TMP_ROOT/c.md" \
  --delivery branch --branch feat/new-editor --write-set "src/editor/*")
MID_C=$(jq -r '.mission_id' <<< "$SPAWN_C")
WT_C=$(jq -r '.worktree' <<< "$SPAWN_C")
TAB_C=$(jq -r '.tab_id' <<< "$SPAWN_C")
assert_eq "Mission C branch-only mode" "$(jq -r '.branch' <<< "$SPAWN_C")" "feat/new-editor"

SPAWN_D=$("$SCRIPTS/herdr-mission-spawn.sh" --repo "$PROJECT" --slug auth-v2 --brief "$TMP_ROOT/d.md" \
  --target dev --after "$MID_A")
MID_D=$(jq -r '.mission_id' <<< "$SPAWN_D")
assert_eq "Mission D queued waiting --after A" "$(jq -r '.status' <<< "$SPAWN_D")" "queued"

echo "=== 3. Persistent Awareness Hook (SessionStart, Debounce, /compact recovery, Role skip) ==="
CONV_ID="conv-test-1"
ART_DIR="$TMP_ROOT/art"
HOOK_IN_START=$(jq -n --arg cwd "$PROJECT" --arg cid "$CONV_ID" --arg ad "$ART_DIR" \
  '{hookEventName:"SessionStart", cwd:$cwd, conversationId:$cid, artifactDirectoryPath:$ad}')
H_OUT1=$(python3 "$HOOK" <<< "$HOOK_IN_START")
assert_contains "Hook injects active missions on SessionStart" "$H_OUT1" "auth"
assert_contains "Hook includes export & editor & queued auth-v2" "$H_OUT1" "editor"

# Next PreInvocation with unchanged state -> 0 tokens ({})
HOOK_IN_PRE0=$(jq -n --arg cwd "$PROJECT" --arg cid "$CONV_ID" --arg ad "$ART_DIR" \
  '{hookEventName:"PreInvocation", invocationNum:0, initialNumSteps:20, cwd:$cwd, conversationId:$cid, artifactDirectoryPath:$ad}')
H_OUT2=$(python3 "$HOOK" <<< "$HOOK_IN_PRE0")
assert_eq "Hook debounces unchanged state (0 tokens)" "$H_OUT2" "{}"

# Mid-turn invocationNum=2 -> always {}
HOOK_IN_PRE2=$(jq -n --arg cwd "$PROJECT" --arg cid "$CONV_ID" --arg ad "$ART_DIR" \
  '{hookEventName:"PreInvocation", invocationNum:2, initialNumSteps:22, cwd:$cwd, conversationId:$cid, artifactDirectoryPath:$ad}')
H_OUT3=$(python3 "$HOOK" <<< "$HOOK_IN_PRE2")
assert_eq "Hook skips mid-turn invocationNum>0" "$H_OUT3" "{}"

# /compact simulated: initialNumSteps drops from 20 -> 3 -> MUST re-inject!
HOOK_IN_COMPACT=$(jq -n --arg cwd "$PROJECT" --arg cid "$CONV_ID" --arg ad "$ART_DIR" \
  '{hookEventName:"PreInvocation", invocationNum:0, initialNumSteps:3, cwd:$cwd, conversationId:$cid, artifactDirectoryPath:$ad}')
H_OUT4=$(python3 "$HOOK" <<< "$HOOK_IN_COMPACT")
assert_contains "Hook auto re-syncs after /compact step drop" "$H_OUT4" "Herdr Missions"

# Mission Lead role -> MUST skip injection
H_OUT_LEAD=$(HERDR_ROLE=mission_lead python3 "$HOOK" <<< "$HOOK_IN_START")
assert_eq "Hook skips mission_lead sessions" "$H_OUT_LEAD" "{}"

echo "=== 4. Wave Start + Global 3p Slot Limit + Detached L4 + Wave Reap (into _mission) ==="
echo "# worker brief" > "$TMP_ROOT/w.md"
W_MAN_A="$TMP_ROOT/wave_a.json"
jq -n --arg repo "$WT_A" --arg mid "$MID_A" --arg sc "$TMP_ROOT/sc_a" --arg br "$TMP_ROOT/w.md" \
  '{repo:$repo, mission_id:$mid, scratch_dir:$sc, tasks:[
    {slug:"api", brief:$br, tier:"L3", model:"Claude Sonnet 5.5 (High)", mode:"auto"},
    {slug:"rev", brief:$br, tier:"L4", model:"Claude Opus 5.5 (Medium)", mode:"plan", no_worktree:true}
  ]}' > "$W_MAN_A"

WS_A=$("$SCRIPTS/herdr-wave-start.sh" --manifest "$W_MAN_A" --state "$TMP_ROOT/sc_a/state.json")
assert_eq "Mission A acquired global 3p slot (normalized ID)" "$(jq -r '.started[0].model' <<< "$WS_A")" "claude-sonnet-5-5-high"
assert_eq "Worker Tab grouped as auth/api" "$(jq -r '.started[0].tab_label' <<< "$WS_A")" "auth/api"
REV_WT=$(jq -r '.workers[1].worktree' "$TMP_ROOT/sc_a/state.json")
assert_eq "L4 uses detached snapshot WT (not primary repo)" "$([[ "$REV_WT" != "$PROJECT" && -d "$REV_WT" ]] && echo yes || echo no)" "yes"

# Now Mission B ALSO tries to request Claude L3 coding simultaneously -> MUST gracefully downgrade to Gemini!
W_MAN_B="$TMP_ROOT/wave_b.json"
jq -n --arg repo "$WT_B" --arg mid "$MID_B" --arg sc "$TMP_ROOT/sc_b" --arg br "$TMP_ROOT/w.md" \
  '{repo:$repo, mission_id:$mid, scratch_dir:$sc, tasks:[
    {slug:"core", brief:$br, tier:"L3", model:"Claude Sonnet 5.5 (High)", mode:"auto"}
  ]}' > "$W_MAN_B"

WS_B=$("$SCRIPTS/herdr-wave-start.sh" --manifest "$W_MAN_B" --state "$TMP_ROOT/sc_b/state.json")
assert_eq "Mission B auto-downgraded when global 3p slot busy" "$(jq -r '.started[0].model' <<< "$WS_B")" "gemini-4-neon-high"
assert_eq "Downgrade reason recorded" "$(jq -r '.started[0].downgraded_reason' <<< "$WS_B")" "global_3p_slot_busy"

# Commit work inside workers and reap into respective _mission worktrees
W_API_WT=$(jq -r '.workers[0].worktree' "$TMP_ROOT/sc_a/state.json")
echo "auth feature" > "$W_API_WT/auth.txt"
git -C "$W_API_WT" add -A && git -C "$W_API_WT" commit -m "feat: add auth" >/dev/null
"$SCRIPTS/herdr-wave-reap.sh" --state "$TMP_ROOT/sc_a/state.json" >/dev/null
assert_eq "Mission A _mission WT received auth.txt" "$(test -f "$WT_A/auth.txt" && echo yes || echo no)" "yes"
assert_eq "Primary repo $PROJECT untouched by Wave reap" "$(test -f "$PROJECT/auth.txt" && echo yes || echo no)" "no"
assert_eq "Global 3p slot released after reap" "$("$SCRIPTS/herdr-quota-check.sh" | jq -r '.global_3p_coding_slots.active')" "0"

W_CORE_WT=$(jq -r '.workers[0].worktree' "$TMP_ROOT/sc_b/state.json")
echo "export feature" > "$W_CORE_WT/export.txt"
git -C "$W_CORE_WT" add -A && git -C "$W_CORE_WT" commit -m "feat: add export" >/dev/null
"$SCRIPTS/herdr-wave-reap.sh" --state "$TMP_ROOT/sc_b/state.json" >/dev/null
assert_eq "Mission B _mission WT received export.txt" "$(test -f "$WT_B/export.txt" && echo yes || echo no)" "yes"

echo "=== 5. Landing Gate: Non-checked-out target (CAS update-ref), Drift Auto-Rebase, --after Auto-Trigger, Retained Lead Tab ==="
# Note: $PROJECT is currently on `main` and even dirty! Landing into `dev` MUST succeed via update-ref CAS without touching $PROJECT!
echo "uncommitted local user edit" > "$PROJECT/local-wip.txt"

LAND_A=$("$SCRIPTS/herdr-mission-land.sh" --mission "$MID_A" --repo "$PROJECT")
assert_eq "Mission A landed into dev (despite dirty main!)" "$(jq -r '.status' <<< "$LAND_A")" "landed"
assert_eq "Mission A triggered queued Mission D automatically" "$(jq -r '.auto_triggered_queued[0]' <<< "$LAND_A")" "$MID_D"
assert_eq "Mission A Lead Tab renamed ✓auth and retained" "$(jq -r --arg tid "$TAB_A" '.tabs[] | select(.tab_id == $tid) | .label' "$MOCK_STATE")" "✓auth"
assert_eq "Mission A _mission WT retained for hot review" "$(test -d "$WT_A" && echo yes || echo no)" "yes"

# Mission B now lands into dev: dev has drifted forward due to A! Landing Gate must auto-rebase B onto new dev and succeed!
LAND_B=$("$SCRIPTS/herdr-mission-land.sh" --mission "$MID_B" --repo "$PROJECT")
assert_eq "Mission B auto-rebased over A and landed into dev" "$(jq -r '.status' <<< "$LAND_B")" "landed"
assert_eq "dev branch contains BOTH auth.txt and export.txt" "$(git -C "$PROJECT" ls-tree --name-only dev | grep -Ec '^(auth|export)\.txt$')" "2"
assert_eq "Primary $PROJECT local-wip.txt 100% preserved" "$(cat "$PROJECT/local-wip.txt")" "uncommitted local user edit"

echo "=== 6. Landing Gate: Checked-out Dirty Target Protection (exit 12) & Drift Conflict (exit 10) ==="
# Mission C: branch_ready -> then land into dirty `main` -> MUST refuse with exit 12!
echo "editor feature" > "$WT_C/editor.txt"
git -C "$WT_C" add -A && git -C "$WT_C" commit -m "feat: new editor" >/dev/null
"$SCRIPTS/herdr-mission-update.sh" --mission "$MID_C" --repo "$PROJECT" --status branch_ready --phase "awaiting_manual_test" --summary "就绪待测" >/dev/null
assert_eq "Mission C Tab renamed ⚑editor" "$(jq -r --arg tid "$TAB_C" '.tabs[] | select(.tab_id == $tid) | .label' "$MOCK_STATE")" "⚑editor"

# Dirty `main` prevents overwrite (exit 12)
echo "dirty change" >> "$PROJECT/README.md"
set +e
LAND_C_DIRTY=$("$SCRIPTS/herdr-mission-land.sh" --mission "$MID_C" --repo "$PROJECT" --into main)
RC_DIRTY=$?
set -e
assert_eq "Dirty checked-out main refused safely (exit 12)" "$RC_DIRTY" "12"
assert_eq "Status reported as target_dirty" "$(jq -r '.status' <<< "$LAND_C_DIRTY")" "target_dirty"

# Clean main and land C into main -> succeeds!
rm -f "$PROJECT/local-wip.txt"
git -C "$PROJECT" checkout -- README.md
LAND_C_OK=$("$SCRIPTS/herdr-mission-land.sh" --mission "$MID_C" --repo "$PROJECT" --into main)
assert_eq "Mission C landed cleanly into main after cleaning" "$(jq -r '.status' <<< "$LAND_C_OK")" "landed"
assert_eq "Primary repo main now has editor.txt" "$(test -f "$PROJECT/editor.txt" && echo yes || echo no)" "yes"

# Test Drift Conflict (exit 10) using Mission D (which was auto-triggered after A!)
WT_D=$(jq -r '.worktree' "$PROJECT/.git/herdr/missions/${MID_D}.json")
echo "line from mission D" > "$WT_D/shared.txt"
git -C "$WT_D" add -A && git -C "$WT_D" commit -m "d change shared" >/dev/null
# Advance dev via temporary worktree to conflict with D
CONFLICT_WT="$TMP_ROOT/conflict_adv"
git -C "$PROJECT" worktree add "$CONFLICT_WT" dev >/dev/null
echo "conflicting line on dev" > "$CONFLICT_WT/shared.txt"
git -C "$CONFLICT_WT" add -A && git -C "$CONFLICT_WT" commit -m "dev conflict" >/dev/null
git -C "$PROJECT" worktree remove "$CONFLICT_WT" >/dev/null

set +e
LAND_D_CONF=$("$SCRIPTS/herdr-mission-land.sh" --mission "$MID_D" --repo "$PROJECT")
RC_CONF=$?
set -e
assert_eq "Drift conflict caught cleanly (exit 10)" "$RC_CONF" "10"
assert_eq "Conflict file reported accurately" "$(jq -r '.conflict_files' <<< "$LAND_D_CONF")" "shared.txt"
assert_eq "_mission WT left clean (rebase aborted)" "$(git -C "$WT_D" status --porcelain)" ""

echo "=== 7. Lazy GC on Manual Tab Close + Explicit --all-landed + Hook Closing Sync ==="
# Simulate user pressing Ctrl+W on ✓auth Tab!
herdr tab close "$TAB_A" >/dev/null
# Run Hook on next turn -> should trigger lazy GC for auth and remove it from active list!
H_OUT5=$(python3 "$HOOK" <<< "$HOOK_IN_PRE0")
assert_eq "auth _mission WT auto-cleaned by lazy GC" "$(test -d "$WT_A" && echo yes || echo no)" "no"
assert_eq "auth archived after Tab closed" "$(test -f "$PROJECT/.git/herdr/archive/${MID_A}.json" && echo yes || echo no)" "yes"
assert_eq "Hook updated snapshot (auth gone)" "$(grep -Fq "auth (" <<< "$H_OUT5" && echo still_there || echo gone)" "gone"

# Clean remaining missions (all-landed + force clean D)
"$SCRIPTS/herdr-mission-clean.sh" --repo "$PROJECT" --all-landed >/dev/null
"$SCRIPTS/herdr-mission-clean.sh" --repo "$PROJECT" "$MID_D" --force >/dev/null

# Next Hook invocation -> emits ONE closing notice, then {} forever!
H_OUT6=$(python3 "$HOOK" <<< "$HOOK_IN_PRE0")
assert_contains "Hook emits final lifecycle-closed notice" "$H_OUT6" "已结束生命周期"
H_OUT7=$(python3 "$HOOK" <<< "$HOOK_IN_PRE0")
assert_eq "Hook returns {} (0 tokens) once empty" "$H_OUT7" "{}"

# Verify settings.json preserved original entry & scrubbed all .worktrees/
REMAINING_TRUST=$(jq -r '.trustedWorkspaces | join(",")' "$FAKE_GLOBAL/settings.json")
assert_eq "settings.json cleanly scrubbed all temp worktrees" "$REMAINING_TRUST" "/existing/project"

echo "=== 8. True Parallel Concurrent Landing Race + Wave Start Rollback ==="
echo "# Race 1" > "$TMP_ROOT/r1.md"
echo "# Race 2" > "$TMP_ROOT/r2.md"
SP_R1=$("$SCRIPTS/herdr-mission-spawn.sh" --repo "$PROJECT" --slug race1 --brief "$TMP_ROOT/r1.md" --target dev)
SP_R2=$("$SCRIPTS/herdr-mission-spawn.sh" --repo "$PROJECT" --slug race2 --brief "$TMP_ROOT/r2.md" --target dev)
MID_R1=$(jq -r '.mission_id' <<< "$SP_R1")
MID_R2=$(jq -r '.mission_id' <<< "$SP_R2")
WT_R1=$(jq -r '.worktree' <<< "$SP_R1")
WT_R2=$(jq -r '.worktree' <<< "$SP_R2")

echo "r1" > "$WT_R1/race1.txt" && git -C "$WT_R1" add -A && git -C "$WT_R1" commit -m "race1" >/dev/null
echo "r2" > "$WT_R2/race2.txt" && git -C "$WT_R2" add -A && git -C "$WT_R2" commit -m "race2" >/dev/null

# Launch BOTH landings simultaneously in parallel!
"$SCRIPTS/herdr-mission-land.sh" --mission "$MID_R1" --repo "$PROJECT" > "$TMP_ROOT/land_r1.out" &
PID_R1=$!
"$SCRIPTS/herdr-mission-land.sh" --mission "$MID_R2" --repo "$PROJECT" > "$TMP_ROOT/land_r2.out" &
PID_R2=$!
wait "$PID_R1"
wait "$PID_R2"

assert_eq "Parallel race1 landed cleanly" "$(jq -r '.status' "$TMP_ROOT/land_r1.out")" "landed"
assert_eq "Parallel race2 auto-rebased & landed cleanly" "$(jq -r '.status' "$TMP_ROOT/land_r2.out")" "landed"
assert_eq "dev has BOTH race1.txt and race2.txt" "$(git -C "$PROJECT" ls-tree --name-only dev | grep -Ec '^race[12]\.txt$')" "2"

"$SCRIPTS/herdr-mission-clean.sh" --repo "$PROJECT" --all-landed >/dev/null

# Transactional rollback test: task 2 brief missing -> task 1 WT/branch/tab must be rolled back completely!
TABS_BEFORE=$(jq '.tabs | length' "$MOCK_STATE")
BRANCHES_BEFORE=$(git -C "$PROJECT" branch --list 'herdr/*' | wc -l | tr -d ' ')
BAD_MAN="$TMP_ROOT/bad_wave.json"
jq -n --arg repo "$PROJECT" --arg sc "$TMP_ROOT/sc_bad" --arg br "$TMP_ROOT/w.md" \
  '{repo:$repo, base_branch:"main", scratch_dir:$sc, tasks:[
    {slug:"good-first", brief:$br, tier:"L1"},
    {slug:"bad-second", brief:"/nonexistent/brief.md", tier:"L1"}
  ]}' > "$BAD_MAN"
set +e
"$SCRIPTS/herdr-wave-start.sh" --manifest "$BAD_MAN" --state "$TMP_ROOT/sc_bad/state.json" >/dev/null 2>&1
RC_BAD=$?
set -e
TABS_AFTER=$(jq '.tabs | length' "$MOCK_STATE")
BRANCHES_AFTER=$(git -C "$PROJECT" branch --list 'herdr/*' | wc -l | tr -d ' ')
assert_eq "Broken manifest failed cleanly (non-zero)" "$([[ "$RC_BAD" -ne 0 ]] && echo fail || echo ok)" "fail"
assert_eq "Rollback closed partial Tab (zero leak)" "$TABS_AFTER" "$TABS_BEFORE"
assert_eq "Rollback deleted partial Branch (zero leak)" "$BRANCHES_AFTER" "$BRANCHES_BEFORE"

echo "=== 9. Gemini Helium Routing, Legacy Label Normalization & Orchestrator Effort Guard ==="
Q_OUT=$("$SCRIPTS/herdr-quota-check.sh")
assert_eq "Quota check Lead defaults to gemini-4-neon-high" "$(jq -r '.routing.L1_mission_lead' <<< "$Q_OUT")" "gemini-4-neon-high"
assert_eq "Quota check L1 Light routes to gemini-helium-high" "$(jq -r '.routing.L1_light' <<< "$Q_OUT")" "gemini-helium-high"
assert_eq "Quota check L2 Main routes to gemini-helium-xhigh" "$(jq -r '.routing.L2_main' <<< "$Q_OUT")" "gemini-helium-xhigh"
assert_eq "Quota check L3 Hard routes to gemini-4-neon-high" "$(jq -r '.routing.L3_hard' <<< "$Q_OUT")" "gemini-4-neon-high"
assert_eq "Quota check L4 Expert (green) routes to claude-opus-5-5-medium" "$(jq -r '.routing.L4_expert' <<< "$Q_OUT")" "claude-opus-5-5-medium"

# Test herdr-lib.sh model normalization & effort compatibility helpers
# shellcheck source=../scripts/herdr-lib.sh
source "$SCRIPTS/herdr-lib.sh"
assert_eq "Normalize legacy Gemini 4 Neon (Medium)" "$(herdr_normalize_model 'Gemini 4 Neon (Medium)')" "gemini-4-neon-medium"
assert_eq "Normalize legacy Gemini 4 Hydrogen (Medium)" "$(herdr_normalize_model 'Gemini 4 Hydrogen (Medium)')" "gemini-4-hydrogen-medium"
assert_eq "Normalize current Gemini Helium (XHigh)" "$(herdr_normalize_model 'Gemini Helium (XHigh)')" "gemini-helium-xhigh"
assert_eq "Normalize Orchestrator (Neon)" "$(herdr_normalize_model 'Orchestrator (Neon)')" "gemini-pro-orchestrator-neon"
assert_eq "Effort supported for bare gemini-helium" "$(herdr_model_supports_effort 'gemini-helium' && echo yes || echo no)" "yes"
assert_eq "Effort skipped when suffix present (gemini-helium-xhigh)" "$(herdr_model_supports_effort 'gemini-helium-xhigh' && echo yes || echo no)" "no"
assert_eq "Effort skipped for Orchestrator" "$(herdr_model_supports_effort 'gemini-pro-orchestrator-neon' && echo yes || echo no)" "no"

# Test default L1..L4 wave routing + Orchestrator effort guard & Helium executor --settings
MODEL_MAN="$TMP_ROOT/models_wave.json"
jq -n --arg repo "$PROJECT" --arg sc "$TMP_ROOT/sc_models" --arg br "$TMP_ROOT/w.md" \
  '{repo:$repo, base_branch:"main", scratch_dir:$sc, tasks:[
    {slug:"t-l1", brief:$br, tier:"L1"},
    {slug:"t-l2", brief:$br, tier:"L2"},
    {slug:"t-l3", brief:$br, tier:"L3"},
    {slug:"t-l4", brief:$br, tier:"L4", no_worktree:true},
    {slug:"t-orch", brief:$br, tier:"L2", model:"Orchestrator (Neon)", effort:"medium"}
  ]}' > "$MODEL_MAN"
: > "$MOCK_HERDR_LOG"
WS_M=$("$SCRIPTS/herdr-wave-start.sh" --manifest "$MODEL_MAN" --state "$TMP_ROOT/sc_models/state.json")
assert_eq "Wave L1 defaults to gemini-helium-high" "$(jq -r '.started[0].model' <<< "$WS_M")" "gemini-helium-high"
assert_eq "Wave L2 defaults to gemini-helium-xhigh" "$(jq -r '.started[1].model' <<< "$WS_M")" "gemini-helium-xhigh"
assert_eq "Wave L3 defaults to gemini-4-neon-high" "$(jq -r '.started[2].model' <<< "$WS_M")" "gemini-4-neon-high"
assert_eq "Wave L4 defaults to gemini-4-carbon-high" "$(jq -r '.started[3].model' <<< "$WS_M")" "gemini-4-carbon-high"
assert_eq "Wave Orchestrator normalized to gemini-pro-orchestrator-neon" "$(jq -r '.started[4].model' <<< "$WS_M")" "gemini-pro-orchestrator-neon"

ORCH_CMD=$(grep "gemini-pro-orchestrator-neon" "$MOCK_HERDR_LOG" | head -n 1 || true)
assert_eq "Orchestrator launch omits conflicting --effort" "$(grep -Fq -- '--effort' <<< "$ORCH_CMD" && echo has_effort || echo clean)" "clean"
assert_contains "Orchestrator launch pairs Helium executor via --settings" "$ORCH_CMD" "gemini-helium-high"

"$SCRIPTS/herdr-wave-reap.sh" --state "$TMP_ROOT/sc_models/state.json" --no-merge >/dev/null

# Verify Mission Lead default model & legacy alias normalization on spawn
echo "# Lead model test" > "$TMP_ROOT/lm.md"
SP_LM=$("$SCRIPTS/herdr-mission-spawn.sh" --repo "$PROJECT" --slug lead-def --brief "$TMP_ROOT/lm.md" --target dev)
MID_LM=$(jq -r '.mission_id' <<< "$SP_LM")
assert_eq "Mission Lead defaults to gemini-4-neon-high" "$(jq -r '.model' "$PROJECT/.git/herdr/missions/${MID_LM}.json")" "gemini-4-neon-high"
SP_LEG=$("$SCRIPTS/herdr-mission-spawn.sh" --repo "$PROJECT" --slug lead-leg --brief "$TMP_ROOT/lm.md" --target dev --model "Gemini 4 Neon (Medium)")
MID_LEG=$(jq -r '.mission_id' <<< "$SP_LEG")
assert_eq "Mission Lead normalizes legacy Gemini 4 Neon (Medium)" "$(jq -r '.model' "$PROJECT/.git/herdr/missions/${MID_LEG}.json")" "gemini-4-neon-medium"
"$SCRIPTS/herdr-mission-clean.sh" --repo "$PROJECT" "$MID_LM" --force >/dev/null
"$SCRIPTS/herdr-mission-clean.sh" --repo "$PROJECT" "$MID_LEG" --force >/dev/null

echo ""
echo "========================================"
echo "TEST SUMMARY: PASS=$PASS | FAIL=$FAIL"
echo "========================================"
[[ "$FAIL" -eq 0 ]]
