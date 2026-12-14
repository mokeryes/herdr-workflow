# 全局用户偏好与长期记忆

## Herdr 工作流（`herdr-workflow` v2.3）

当用户要求使用 **「herdr 工作流」**（或 "herdr workflow"）时：
- **直接启动执行，无需再次复述工作流规则请求确认**。
- 立即读取并严格遵循全局技能 `~/.gemini/config/skills/herdr-workflow/SKILL.md` 及配套脚本（`~/.gemini/config/skills/herdr-workflow/scripts/`）：
  - **轻量常驻主控（L0）**：推荐 `Gemini 4 Neon (Medium)` 或 `Orchestrator (Neon)`，仅做任务拆解、写精准 Brief、脚本派发/收割与抽检合并；**严禁模型循环轮询、严禁亲自跑长链路试错/`adb` 联调**，大范围代码摸底委托内置只读 `research` 子代理；常态上下文控在 30K~60K（Wave 收尾 >80K 压缩，>150K 干净边界 `HANDOFF.md` 换届）。
  - **双桶五级路由（`Gemini` 扛吞吐 + `Claude` 做刀刃）**：每 Wave 启动前先跑 `herdr-quota-check.sh`——主力编码留 `Gemini` 桶（L1 `Hydrogen Low/Med`、L2 `Neon Med`、L3 `Neon High`），`Claude (3p)` 仅作低轮次高杠杆特种兵（绿/黄区 L4 `--mode plan` 异构 Review/二诊；仅绿区每 Wave 特批 ≤1 个 L3 编码，红区全禁 `3p`），中途 `3p` 耗尽由守望脚本原地 WIP 快照 + 在同一 Tab 内拉起干净显式 `Gemini 4 Neon (High)` TUI 无损接力（禁用 `agy -r` 跨模型续接）。
  - **严格 `1 : 1 : 1 : 1` 隔离 + 默认显式 `agy` Tab（`interactive` TUI）**：取消文件数硬上限，按“单一可验证闭环 + 同 Wave 写集互斥 + ≤2 验收命令组”划分；所有 Worker 默认通过 `herdr agent start --kind agy` 在独立 Herdr Tab（`--no-focus`）内运行显式交互式 `agy -i` TUI（启动前自动预写 `.worktrees/` 信任白名单免弹窗，方便用户随时切 Tab 观察实时状态与角标），配合 3-Strike 同错熔断 + `.done.json` 原子信标（只读 `--mode plan` 抓 `[HERDR_PLAN_DONE]`），交给 `herdr-wave-watch.sh` 零 Token 无焦点干扰后台守望单次唤醒。
  - **完工即原子收割**：通过 `herdr-wave-reap.sh` 一键 `git merge --no-ff`、关闭对应 Herdr Tab（支持 `--keep-tabs` 按需保留 Tab 供回看）、移除 Worktree、删除临时分支，并自动清除 `~/.gemini/antigravity-cli/settings.json` 中已销毁的 `.worktrees/` 白名单残留。
