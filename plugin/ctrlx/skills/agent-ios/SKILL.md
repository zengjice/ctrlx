---
name: agent-ios
description: Default for live iOS Simulator UI, screenshots and bug reproduction via ctrlx ios in local CtrlX Codex/Traex/Claude Code/Antigravity sessions. Not physical devices, Mac UI or compile-only tasks.
---

# Default iOS Simulator entry point

For live iOS Simulator UI work in a local CtrlX Codex/Traex/Claude Code/Antigravity session, use `ctrlx ios`
first, even when the user does not name this skill. Choose its native observation
and input before Simulator.app desktop automation, raw `simctl`, or another iOS
automation tool. The device appears in the calling agent's CtrlX workbench.

If `ctrlx` is not on PATH, check the bundled CLI before reporting it unavailable:
run `"/Applications/CtrlX.app/Contents/MacOS/CtrlXCLI" ios --help`, then use that
quoted executable path instead of `ctrlx` in the workflow commands. If the app is
installed elsewhere, use its `Contents/MacOS/CtrlXCLI`. `ios` is a subcommand of
this CLI, not a separately installed tool. Checking help does not start a device.

Keep the user's explicitly chosen tool, device or test harness. Physical iPhones,
Mac UI, app compilation/signing and existing automated test suites keep their
own workflows. Source edits or analysis of an attached image alone do not require
starting a simulator. This default does not authorize installing tools or changing
the task's target.

When live Simulator work is needed, read [workflow](references/workflow.md) before
operating a device. Start with `ctrlx ios identity` and `ctrlx ios devices`, then
reuse an owned device or use `open` for an Agent-owned pane default. Requires Xcode and an
installed iOS runtime. Read [capabilities and limits](references/operations.md#capability-coverage)
before choosing controls outside the basic workflow.

If the CLI, runtime or caller identity is unavailable, report the actual blocker;
do not silently switch to another device or borrow another pane's identity.
Codex/Traex use `ctrlx ios run -- codex` / `ctrlx ios run -- traex` for new sessions; native Claude Code runs
directly as `claude` and Antigravity as `agy` in the CtrlX terminal. Never launch a nested agent to repair
the current session. Observe before input, verify visible results, and respect
human takeover as described in the workflow.

Human resource tabs require explicit authorization to this running Agent. List
tabs/devices before use, target the returned ID, and respect paused/revoked grants.
Authorization is use only: do not close human tabs/devices or reclaim them. See
[workflow](references/workflow.md) for ownership and Return Control rules.
