<div align="center">

<img src="docs/assets/ctrlx-icon.png" alt="CtrlX" width="88" />

# CtrlX

**One AI Agent Workbench for your terminal, browser, and iOS Simulator — run on Mac, take over from anywhere.**

Native Swift · **tmux-backed Cross-Agent Control Protocol** · **Cross-Agent Handoff** · Open `ctrlx` CLI · End-to-end encrypted · Open source (AGPL-3.0)

[Install on Mac](#step-1-get-running-on-mac-no-phone-required) · [iPhone / iPad (US App Store)](https://apps.apple.com/us/app/ctrlx-ai-agent-workbench/id6841834552) · [66s Demo](#ctrlx-in-66-seconds) · [Handoff](#2-hand-off-context-across-agents-never-get-locked-into-one-cli) · [Protocol & CLI](#6-tmux-backed-cross-agent-control-protocol--open-ctrlx-cli) · [Agents](#supported-agents--capabilities) · [Self-Host Relay](docs/self-hosting.md) · [简体中文](README_ZH.md)

<sub>**Requirements:** Mac Host needs **Apple Silicon · macOS 26+ · tmux** ｜ Mobile Viewer needs **iOS / iPadOS 18+**. Uses your existing CLI logins or model providers — works completely standalone on a single Mac.</sub>

</div>

---

## CtrlX in 66 seconds

Start however fits the task — directly from a project terminal, via the global assistant, or with a reusable multi-agent flow. Every entry point lands in the same split-screen, cross-device workbench:

| How to start | Best for | Entry point |
| --- | --- | --- |
| **New Room / Agent terminal** | Day-to-day coding, repo changes, multi-tab & split-tool work | Open a project directory as a **Room** (or pick up an existing `tmux` session) to launch Codex, Claude Code, or Antigravity — and hand off context across agents mid-task anytime |
| **Start an Agent Workflow** | Dev + review + repair with clear roles and cost control | Launch from **8 built-in engineering scenario templates** or saved **Workflows** mixing agents, API Providers, and per-step model tiers |
| **Advanced: Summon Orbie globally** | Cross-project delegation, Feishu chat, scheduled bots & reports | Reach the same **Orbie** via Mac hotkey, iOS, or **Feishu direct chat** to delegate to project agents, run Workflows, or schedule Orbiters |

This **66-second walkthrough** starts from an **Orbie** conversation and follows an agent testing a live web page and native iOS app, then hands off to iOS for takeover and annotated feedback:

<p align="center">
  <a href="docs/assets/demo/ctrlx-workbench-en.mp4">
    <img src="docs/assets/demo/ctrlx-workbench-en.jpg" alt="CtrlX 66-second demo poster: an agent testing Orbit Notes beside its terminal in the built-in browser" width="100%" />
  </a>
  <br />
  <a href="docs/assets/demo/ctrlx-workbench-en.mp4"><strong>▶ Watch the 66-second demo (EN MP4)</strong></a> ·
  <a href="docs/assets/demo/ctrlx-workbench-zh.mp4">观看 66 秒中文演示 (ZH MP4)</a>
</p>

<details>
<summary>About this recording</summary>

- Recorded with the **Orbit Notes** sample project (the web app and native iOS app are two separate implementations). The video enters through **Orbie** to connect the full loop; in daily use you can just as easily start from a new Room, a standalone Agent tab, or a Workflow.
- iOS Viewer footage was captured in an authorized isolated simulator (labeled in-video). Model thinking and build waits are edited out; rapid browser interactions are shown at `0.5×` speed and marked on screen.
- This cut does not yet include Orbie automatic delegation or a completed multi-agent Workflow handoff. See [product demo scripts and notes](docs/product-demo-scripts.md) for clip details and upcoming captures.

</details>

---

## Why CtrlX?

Most AI coding tools either lock you inside a closed chat box (stripping away native CLI workflows) or scatter your work across a dozen disconnected bare terminal tabs. Once you run multiple agents, want to inspect live web or mobile builds, need to switch models mid-task, or step away from your desk, tool sprawl breaks down fast.

CtrlX **never wraps agents in a proprietary chat box**. Instead, it builds a **cross-agent control protocol and open CLI workbench on top of real `tmux`**, connecting the entire loop in seven core capabilities:

### 1. Beyond bare terminals: agents test what they build, and you take over anytime

Instead of just claiming “fixed,” an agent can directly operate CtrlX’s built-in **Host Chromium Browser** and **private iOS Simulator** — opening `localhost`, clicking through flows, running native builds, and returning screenshots or recordings.

- **Answer beside the live result:** Keep the real terminal output on the left and the interactive web page or running iOS app right beside it.
- **Take control, circle what’s wrong, send it back:** Need to try it yourself? Take control of the page or simulator at any moment. Spot a glitch, circle or draw arrows directly on the web page, simulator, or file preview, add the annotated image straight to the original agent’s draft, and hand control back when done.
- **Desktop-grade built-in tools:** The Host Chromium browser supports **Chrome extensions (Chrome Web Store / CRX / ZIP)**, DevTools, bookmarks, downloads, and page audio. On Mac, you can also install a signed local `.ipa` directly onto a USB-connected iPhone.

<table>
<tr>
<td width="50%">
<strong>Agent + Built-in Browser</strong><br />
<sub>Agents inspect and click <code>localhost</code> pages live; take over and annotate anytime.</sub><br /><br />
<img src="docs/assets/demo/02-agent-browser-en.gif" alt="An agent operating the Orbit Notes web app inside CtrlX's built-in Chromium browser" width="100%" /><br />
<sub><a href="docs/assets/demo/02-agent-browser-en.mp4">▶ Watch 16s HD MP4</a> · <a href="docs/agent-browser.md">Browser capabilities</a></sub>
</td>
<td width="50%">
<strong>Agent + Built-in iOS Simulator</strong><br />
<sub>Agents build, launch, tap, and record native iOS apps right inside the workbench.</sub><br /><br />
<img src="docs/assets/demo/03-agent-simulator-en.gif" alt="An agent tapping and verifying the native Orbit Notes app inside CtrlX's built-in iOS Simulator" width="100%" /><br />
<sub><a href="docs/assets/demo/03-agent-simulator-en.mp4">▶ Watch 16s HD MP4</a> · <a href="docs/agent-simulator-design.md">Simulator requirements (Xcode)</a></sub>
</td>
</tr>
</table>

---

### 2. Hand off context across agents: never get locked into one CLI

Finished designing an architecture in Claude Code and want Codex to implement it? Hit a rate limit mid-task, or want to jump back into your original agent after a detour? With CtrlX, you never have to copy-paste summaries by hand.

- **3×3 handoff + same-agent Context Fork:** Keep the source session alive while launching a target agent in a new tab, directory, or **Git worktree** from the unified **Fork panel** (Mac/iOS) or `ctrlx agent fork`. For the same agent type (Codex, Claude Code, or Antigravity), opt into **Use Context Fork** to start a fresh curated-context thread.
- **Return to a previous agent with delta-only updates:** Jump back to an earlier session in the chain while preserving its original tab and memory — the Host sends only the new delta since the last handoff.
- **Conservative target-model budget & item pinning:** No black-box LLM summarization. The Host streams from verified native logs with a **conservative budget sized to target model capacity**; preview items, pin key turns, and add a continuation prompt before confirming.
- **Multi-hop deduplication + on-demand cold reads:** Multi-hop chains (`Codex → Claude → agy → Codex`) deduplicate automatically with zero nesting bloat. Omitted history stays in a private Host snapshot readable on demand via `ctrlx context read`, with a retry/copy banner if startup pauses.

<p align="center">
  <img src="docs/assets/ctrlx-handoff-en.svg" alt="CtrlX cross-agent context handoff flow: export verified native history from the source agent, apply conservative target-model budgeting and item pinning in the unified Fork panel, launch a new target agent or return to a previous agent with delta-only updates, and pull omitted history on demand via ctrlx context read" width="100%" />
</p>

---

### 3. Step away from your Mac without stopping the work

Your agents, source files, browser, and simulator stay running in `tmux` on your **Host Mac**. Pick up the exact same workspace over an end-to-end encrypted connection from your **iPhone, iPad, or another Mac**:

- **Runs while disconnected; pings only when you’re needed:** Lock your phone or go offline — your Mac keeps working. Get lock-screen push notifications only when an agent **needs approval, asks a question, or finishes**, jumping straight to that tab.
- **More than a mobile terminal:** View and control your Mac’s **`localhost` browser** and **iOS Simulator** right from iPhone, send annotated screenshots back to the original conversation, or use the **iOS Share Sheet** to drop photos and files into an agent draft or Host folder.
- **Full PTY interaction + opt-in Agent Chat:** Real scrollback, quick-action bars, custom keyboard buttons (`Tab`, `Ctrl-C`, saved snippets), and disciplined viewport fitting across devices. Optionally enable experimental **Agent Chat** per device for a structured conversation view with iOS tab swipes.

<p align="center">
  <img src="docs/assets/demo/04-cross-device-en.gif" alt="iOS Viewer taking over a Mac-hosted iOS Simulator, verifying a filter, and sending an annotated screenshot back to the original agent" width="92%" />
  <br />
  <sub>iOS Viewer taking over a Mac-hosted simulator and sending annotated feedback back to the original agent (isolated simulator capture) · <a href="docs/assets/demo/04-cross-device-en.mp4">▶ Watch 16s HD MP4</a> · <a href="#step-2-optional-connect-an-iphone-ipad-or-another-mac">Pair a device</a></sub>
</p>

---

### 4. Multi-Agent Workflows: pair each agent’s strengths for optimal quality and cost

Instead of relying on one agent to both write and judge its own code, save repeatable engineering flows as a **Workflow** (all steps in a run currently execute on the same Host Mac) — engineered to hit the sweet spot between **output quality and token cost**:

<table>
<tr>
<td width="60%" valign="middle">
<ul>
<li><strong>Play to each agent’s strengths + 8 built-in scenario templates:</strong> Decouple roles from steps and start fast from <strong>8 reusable engineering scenario templates</strong> — for example pairing <strong>Codex</strong> for development/fixes with <strong>Claude Code</strong> for read-only review, reusing the developer’s native conversation across triage and repair.</li>
<li><strong>Mix API Providers &amp; per-step model tiers to cut costs:</strong> Bind roles to existing or newly launched agents across <strong>official subscriptions or cost-effective third-party compatible API Providers</strong> (with per-process Mac Keychain isolation), and configure <code>Model / Effort</code> independently on every step — heavy reasoning models for architecture, coding, and review, lower-cost Providers and lighter tiers for routine checks, summaries, or commits, plus zero-token <strong>content nodes</strong> for pure fan-in forwarding.</li>
<li><strong>Reliable handoffs &amp; human approval gates:</strong> The Host verifies native submission receipts and final replies before advancing downstream — supporting <strong>human approval &amp; acceptance gates</strong> for protected actions, <strong>saved-reply review</strong> on uncertain background steps, fan-out/join/bounded loops, <strong>per-rule retry limits</strong>, <strong>login-expiry auto-resume &amp; retry</strong>, and <strong>Host-restart recovery</strong>.</li>
</ul>
<p><a href="docs/multi-agent-design.md#developer--reviewer先开发再评审判断修复"><strong>Explore the Develop → Review → Triage → Repair template →</strong></a> · <a href="docs/workflow-scenario-templates-design.md">8 scenario templates</a></p>
</td>
<td width="40%" align="center" valign="middle">
<a href="docs/images/screenshot/app-store-3.1.17/iphone/06-workflow.png"><img src="docs/images/screenshot/app-store-3.1.17/iphone/06-workflow.png" alt="Visual Workflow map showing development, review, triage, repeat loop, and approval paths" width="260" /></a><br />
<sub><strong>Visual Workflow Map</strong><br />Shared across setup, live runs, and history</sub>
</td>
</tr>
</table>

---

### 5. Go further: Global Assistant Orbie, Feishu Channel & Scheduled Orbiters

Once you’re running multiple Rooms, agents, and Workflows in parallel, **Orbie** acts as your advanced global command layer — pulling cross-project delegation, live progress tracking, Workflow control, and rich reports into one conversation you can summon from anywhere:

- **Orbie (Mac hotkey, iOS & optional Feishu direct chat):** Continue the same Orbie conversation from any Mac app, iOS, or an owner-bound **Feishu direct-chat bot** (with live stage, elapsed-time, and delegation cards). Search prior work, inspect agent conversations, delegate in place to project agents with automatic read-only review, select or fork agents per Workflow run with verified results returned straight back to Orbie, and preview workspace Markdown/Mermaid and **sandboxed interactive HTML reports**.
- **Orbiters (focused side tasks & confirmed scheduled bots):** Spin up or fork an independent side conversation — or save recurring responsibilities as user-confirmed lightweight **Orbiters** with **scheduled runs** and shared Mac/iOS controls to disable, archive, restore, or delete (keeping original terminals and receipts intact). Includes a built-in **Vocabulary Orbiter** to curate your voice-input glossary.

<table>
<tr>
<td width="50%">
<strong>Orbie conversation &amp; live status</strong><br />
<sub>Share one conversation across Mac hotkey, iOS, and Feishu direct chat to delegate and track work.</sub><br /><br />
<a href="docs/images/screenshot/themes-2026-12-04/macos/01-orbie-working-light.png"><img src="docs/images/screenshot/themes-2026-12-04/macos/01-orbie-working-light.png" alt="Light appearance: Orbie displaying a request, Working status, and Stop button" width="100%" /></a><br />
<sub><a href="docs/assets/demo/01-orbie-en.gif">View 12s GIF</a> · <a href="docs/assets/demo/01-orbie-en.mp4">▶ Watch HD MP4</a> · <a href="docs/orbie-feishu-channel-design.md">Feishu channel setup</a> · <a href="docs/services-reference.md#panel-queries-and-navigation">Orbie management docs</a></sub>
</td>
<td width="50%">
<strong>Interactive HTML results in Orbie</strong><br />
<sub>Open rich HTML reports and inline workspace Markdown/Mermaid previews directly in chat.</sub><br /><br />
<a href="docs/images/screenshot/themes-2026-12-04/macos/02-orbie-result-dark.png"><img src="docs/images/screenshot/themes-2026-12-04/macos/02-orbie-result-dark.png" alt="Dark appearance: Orbie showing rich colorful HTML Design, Build, and Ship result cards" width="100%" /></a><br />
<sub>Open structured HTML reports and artifacts straight from the conversation</sub>
</td>
</tr>
</table>

---

### 6. tmux-backed Cross-Agent Control Protocol & Open `ctrlx` CLI

Most multi-agent tools force a trade-off between a **closed chat wrapper** (losing native CLI power) and **raw terminal tabs** (reduced to brittle screen scraping). CtrlX builds a **structured, authenticated, extensible cross-agent control plane on top of real `tmux`**, and exposes the entire workbench through an open `ctrlx` CLI for both humans and agents:

- **Real `tmux` transport with zero lock-in:** Runs native CLIs inside `tmux` control mode (`%output` + ordered capture boundaries) with full PTY fidelity and your existing logins. Detach, reconnect, restart, or `tmux attach` from any shell without losing live sessions.
- **Unix-socket hook ingress + unified plugin contract (Core / Sidecar):** Native hooks and extension bridges emit structured events over a local Unix socket; built-in Swift cores and supervised stdio JSON-RPC sidecars map them into one cross-agent state model and remote reply delivery (`deliverResponse`) — no brittle regex scraping and no UI forks per agent.
- **Process-tree identity verification (`AgentProcessBinding`):** Kernel socket peer credentials and process-tree ancestry bind each `tmux` pane to its live agent and native conversation — backing **programmatic Fork/handoff, receipts, Workflow gates, and Browser/Simulator ownership**. Any third-party agent can join via the open [Sidecar contract](docs/plugins/sidecar-authoring.md).
- **Open `ctrlx` CLI & local JSON-RPC API:** Auto-installed to `~/.local/bin/ctrlx` with `$CTRLX_SOCKET` injected inside managed `tmux` sessions and `--json` output across commands — built for workspace scripts, diagnostics, and agent-callable tools:

```bash
# 1. Scripting, diagnostics & workspace control (doctor, paired Hosts, plugins, iPhone push)
ctrlx doctor --json                                        # Diagnose CLI, App, API & plugin versions
ctrlx hosts list --json                                    # Inspect local & paired Host status
ctrlx agent-plugin update codex                            # Update bundled agent skills & hooks
ctrlx new-room --name api --path ~/work/api
ctrlx split-pane right --shell "codex"
ctrlx set-progress 80                                      # Sync progress bar across Mac & iOS
ctrlx notify --title "CI" --body "Tests passed" --push     # Push to paired iPhone lock screen

# 2. Agent-callable workbench tools inside its own pane (process-tree authenticated by Host)
ctrlx browser action open --url http://localhost:3000      # Open & drive this agent's Chromium tab
ctrlx ios action open                                      # Boot private iOS Simulator
ctrlx agent fork prepare --json                            # Preview Fork / handoff & worktree options
ctrlx agent fork start --request-id <UUID> \
  --conversation <SESSION_ID> --target-agent claude-code   # Launch a verified cross-agent handoff
ctrlx context read --handoff <UUID>                        # Pull omitted handoff history on demand
ctrlx workflow status --invocation <UUID> --json           # Inspect verified Workflow step state
```

<sub>Go deeper: [Full `ctrlx` CLI & JSON-RPC reference](CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md) · [Write a custom Sidecar agent plugin](docs/plugins/sidecar-authoring.md) · [Architecture & identity contract](docs/architecture.md)</sub>

---

### 7. Thoughtful details built for heavy daily agent use

Beyond the core loop and open control plane, CtrlX removes the everyday friction of running coding agents all day:

- **Unified Conversation UI & Opt-in Agent Chat (Experimental, off by default):** Orbie, Orbiters, and experimental Agent Chat share one conversation engine — when opted in per device in Appearance settings, Codex, Claude Code, Traex, and Antigravity panes open in Chat while keeping `tmux` mounted underneath, with an incremental Host history index, preserved reading scroll positions, inline workspace Markdown/Mermaid/HTML previews, native Codex runtime sending & in-Chat questions, Codex skill cards, and iOS bottom-gesture protection.
- **⌘F Native Quick Fork + Git Worktree + Isolated Providers:** Press `⌘F` for a fast native fork (preserving live model and effort), spin up an isolated **Git worktree** from the Fork menu, and switch compatible API Providers with per-process Mac Keychain isolation.
- **Context-Aware Dictation + Personal Vocabulary:** Dictate requests by voice (preserving English terms in mixed Chinese/English dictation); correction references branch names and file paths from your current terminal alongside your **personal vocabulary**, letting you review the draft before sending.
- **Shared Room Notes with Reminder Dates:** Save text and inline images per Room (unified editor with draggable Mac notes panel and `⌘N` / `⌘J` shortcuts), synced incrementally across Mac, iPhone, and iPad with status states and **Remind on** dates (card highlights when due, no push noise); pasting into terminals or Workflows preserves images.
- **Activity-First Multi-Host Rooms, Cross-Device Pinning & Resilient Recovery:** Switch between **Activity-First** and **By Host** multi-Host Room layouts with cross-device Room pins and user-interaction-based Recent sorting (never scrambled by passive terminal output); drag running Agent tabs between Rooms on Mac without dropping sessions, open new tabs with `⌘⇧T`, and rely on the unified quota Dashboard, single-device reconnect, and `tmux 3.8` restart recovery.

<table>
<tr>
<td width="33%" align="center">
<strong>iPhone Terminal · Light &amp; Dark</strong><br />
<sub>Matched app &amp; terminal theme with voice &amp; custom keys</sub><br /><br />
<a href="docs/images/screenshot/app-store-3.1.17/iphone/07-light-dark.png"><img src="docs/images/screenshot/app-store-3.1.17/iphone/07-light-dark.png" alt="iPhone real terminal light and dark comparison with voice, quick phrases, and custom keyboard buttons" width="100%" /></a>
</td>
<td width="33%" align="center">
<strong>Room Notes Card Deck</strong><br />
<sub>Synced across Mac &amp; iOS with status tracking</sub><br /><br />
<a href="docs/images/screenshot/app-store-3.1.17/iphone/03-room-notes.png"><img src="docs/images/screenshot/app-store-3.1.17/iphone/03-room-notes.png" alt="iPhone Room Notes colorful cards shown in light and dark appearance" width="100%" /></a>
</td>
<td width="33%" align="center">
<strong>Rich Notes with Inline Images</strong><br />
<sub>Keep visuals and context ready to paste into agents</sub><br /><br />
<a href="docs/images/screenshot/app-store-3.1.17/iphone/04-note-details.png"><img src="docs/images/screenshot/app-store-3.1.17/iphone/04-note-details.png" alt="iPhone Room Note detail view with inline image in light and dark appearance" width="100%" /></a>
</td>
</tr>
</table>

<details>
<summary>Expand full-resolution Mac split screenshots &amp; light / dark theme comparison</summary>

Choose matching light or dark presets for the Mac app and terminal while web pages, HTML reports, and demo apps keep their own colors. Click any image for full size (note: the four static Mac split captures below illustrate layout using two separate demo projects: a Python task tracker and Orbit Notes).

<table>
<tr>
<td width="50%">
<strong>Light · Agent + Browser</strong><br />
<a href="docs/images/screenshot/themes-2026-12-04/macos/03-agent-browser-light.png"><img src="docs/images/screenshot/themes-2026-12-04/macos/03-agent-browser-light.png" alt="Light Mac app and terminal: agent beside built-in browser" width="100%" /></a>
</td>
<td width="50%">
<strong>Dark · Agent + Browser</strong><br />
<a href="docs/images/screenshot/themes-2026-12-04/macos/03-agent-browser-dark.png"><img src="docs/images/screenshot/themes-2026-12-04/macos/03-agent-browser-dark.png" alt="Dark Mac app and terminal: agent beside built-in browser" width="100%" /></a>
</td>
</tr>
<tr>
<td width="50%">
<strong>Light · Agent + iOS Simulator</strong><br />
<a href="docs/images/screenshot/themes-2026-12-04/macos/04-agent-simulator-light.png"><img src="docs/images/screenshot/themes-2026-12-04/macos/04-agent-simulator-light.png" alt="Light Mac app and terminal: agent beside iOS Simulator" width="100%" /></a>
</td>
<td width="50%">
<strong>Dark · Agent + iOS Simulator</strong><br />
<a href="docs/images/screenshot/themes-2026-12-04/macos/04-agent-simulator-dark.png"><img src="docs/images/screenshot/themes-2026-12-04/macos/04-agent-simulator-dark.png" alt="Dark Mac app and terminal: agent beside iOS Simulator" width="100%" /></a>
</td>
</tr>
</table>

</details>

---

## Supported agents & capabilities

CtrlX reuses your existing CLI logins and model provider setups on Mac and ships with **7 deep CLI agent integrations**. Exact capabilities vary by integration and CLI version:

| Agent | Architecture | Status & Notifications | Workflows / Tracked Messages | Model & Reasoning Effort | Fork / Handoff & Recovery | Guide |
| --- | --- | --- | --- | --- | --- | --- |
| **Codex** | Built-in Core | Native hooks · Questions & approvals | Text + images | Status-bar switching · Custom Providers | `⌘F` · Worktree · Cross/Same-Agent Handoff · Auto-resume | [Setup](docs/plugins/codex.md) |
| **Claude Code** | Built-in Core | Native hooks · Questions & approvals | Text + images | Status-bar switching · Custom Providers | `⌘F` · Worktree · Cross/Same-Agent Handoff · Auto-resume | [Setup](docs/plugins/claude-code.md) |
| **Traex** | Built-in Core | Native hooks · Question notifications | Text + images | Custom Providers · Native `/model` | Native Fork / Resume | [Setup](docs/plugins/traex.md) |
| **OpenCode** | Core + Sidecar | Plugin bridge · Approval/question forms · OTLP | Text | Native model & variant switching | Same-dir Fork / Resume | [Setup](plugins/opencode/README.md) |
| **pi** | Core + Sidecar | Extension bridge · OTLP telemetry | Text | Native model & thinking levels | Native Fork / Resume | [Setup](plugins/pi/README.md) |
| **Antigravity (`agy`)** | Core + Sidecar | Native hooks · Question/permission forms · Token telemetry | Text + images | Separate Model & Effort · Native / Gemini Key / ADC auth | `⌘F` · Worktree · Cross/Same-Agent Handoff · Resume | [Setup](plugins/antigravity/README.md) |
| **omp** | Sidecar | Extension bridge · Approval/question forms · OTLP | Monitoring & forms | Native terminal control | Native terminal management | [Setup](plugins/omp/README.md) |

> **Beyond these 7:** Any CLI running in `tmux` works as a plain terminal workspace in CtrlX Rooms, and you can build custom integrations using the [sidecar plugin contract](docs/plugins/sidecar-authoring.md). **Codex, Claude Code, Traex, and Antigravity** also support the opt-in experimental **Agent Chat** (Terminal / structured Chat dual view) in Appearance settings. Check each guide above for supported CLI versions and Orbie compatibility.

---

## Get started in 5 minutes

### Step 1: Get running on Mac (no phone required)

On an **Apple Silicon Mac running macOS 26 or later**, install `tmux` and CtrlX (published Mac packages are Developer ID signed and notarized by Apple):

```bash
brew install tmux
curl -fsSL https://ctrlx-1256844776.cos.ap-guangzhou.myqcloud.com/macos/mac.sh | bash
```

1. **Connect an agent:** Install your preferred CLI on the Mac, finish its login or provider setup, then configure the integration in **Settings → Agents**.
2. **Open your first Room:** Choose **New Room → Start in Directory…**, then add an agent with **+ → New Agent…** (existing local `tmux` sessions also appear automatically).
3. **Send a first prompt that shows off the workbench** (type or dictate with the microphone, then review before sending):

   > Find how to run this project locally, start it, open it in CtrlX’s Browser, inspect the home page, and take a screenshot.

   <sub>(For non-web projects, try “How do I run this project locally and run its test suite?”)</sub>

### Step 2 (optional): Connect an iPhone, iPad, or another Mac

The Mac running your agents is the **Host**; any paired iPhone, iPad, or second Mac is a **Viewer** (one Viewer can connect to multiple Hosts):

1. **Install the Viewer:** Get [CtrlX on the US App Store](https://apps.apple.com/us/app/ctrlx-ai-agent-workbench/id6841834552) for iPhone and iPad (**iOS / iPadOS 18+**; initial release is on the US App Store), or run the Mac installer above on another Mac.
2. **Pick the same Relay:** Use the hosted Relay at `wss://ctrlx.zengjice.com:7001`, or enter your self-hosted Relay URL on both devices. If your Relay requires an access key, save it under **Settings → Relay** on the Host first. [Relay access keys](docs/self-hosting.md#optional-account-authentication-and-traffic-quotas)
3. **Enter the pairing code:** Generate a one-time code on the Host and enter it on the Viewer. Open your Room and pick up right where you left off.

> For local development or an IPA already signed for your device, Xcode builds and **File → Install IPA on iPhone…** on Mac are supported. [Local build & installation](RELEASE.md#local-overwrite-installation)

### Step 3 (next): Try a Multi-Agent Workflow and go further with Orbie

- **Try the Dev + Review Workflow:** In Workflows, pick **Quick start → Develop, review and repair…**, bind existing or newly launched agents to the Developer and Reviewer roles (choosing different compatible API Providers and model tiers per role if you like), fill in your task, and inspect or edit the steps before running (including optional commit/merge steps). [Template details](docs/multi-agent-design.md#developer--reviewer先开发再评审判断修复)
- **Go further with Orbie:** Open **Orbie** from the Mac toolbar, then choose **Set Up Orbie…** or **Enable Orbie** in its panel. Configure your global shortcut under **Settings → Keyboard Shortcuts → Orbie** to summon one cross-project conversation from any app to manage local agents and Workflows.

---

## Core concepts & architecture in 10 seconds

| Concept | In one line |
| --- | --- |
| **Host** | Your primary Mac running agents, terminals, files, Browser, and iOS Simulator. |
| **Viewer** | A paired iPhone, iPad, or second Mac connecting remotely; one Viewer can connect to multiple Hosts. |
| **Room** | A project workspace container grouping terminals, agents, tool tabs, and notes — backed by real `tmux`. |
| **Orbie / Orbiter** | **Orbie** is your global assistant across Mac, iOS, and Feishu direct chat; an **Orbiter** is a side conversation or confirmed scheduled bot. |
| **Workflow** | A reusable multi-agent flow defining roles, per-step models, handoffs, loops, and human acceptance gates. |

**Available today:** Agents, Orbie, Workflows, and workbench tools run on your **Host Mac**; paired iPhone, iPad, and Mac **Viewers** connect over an end-to-end encrypted **Relay** with zero inbound ports on the Host.

**Planned roadmap:** **Cross-User Rooms** (inviting teammates’ agents from their own Host Macs into one shared Room) and an **Android Viewer**, marked with dashed lines at the bottom of the diagram.

![CtrlX architecture: Orbie, Workflows, and Room workbench on your Host Mac; paired iPhone, iPad, and Mac Viewers over an E2EE Relay; planned Cross-User Rooms and Android Viewer at the bottom.](docs/assets/ctrlx-architecture-en.svg)

---

## Full feature map

Expand any area below for the complete capability checklist:

<details>
<summary><strong>1. Workspace &amp; reliability</strong> — Rooms, splits, detached windows, recovery &amp; keep-awake</summary>

| Feature | What you can do |
| --- | --- |
| Project terminals &amp; tmux pickup | Launch terminals in a project directory or pick up existing `tmux` sessions on your Mac. |
| Tab groups &amp; splits | Group an agent with its tool tabs and view terminal output beside live results; click a collapsed group to return to its most active tab. |
| Detached native windows &amp; tab moves | Drag a tab or an entire Room out into its own Mac window (closing merges state back without stopping `tmux`), or drag a running Agent tab onto another Room on the same Host while keeping its live session. |
| Standalone tool tabs &amp; grants | Open Files, Browser, or iOS Simulator independently and grant temporary agent access when needed. |
| Unified Chat UI &amp; opt-in Agent Chat (Experimental) | Orbie, Orbiters, and experimental Agent Chat share one conversation UI (off by default per device in Appearance settings; when enabled, Codex, Claude Code, Traex, and Antigravity panes default to Chat while keeping `tmux` mounted) — featuring an incremental Host history index, preserved reading scroll positions, inline workspace Markdown/Mermaid/HTML previews, verified full replies, native Codex runtime sending/navigation &amp; in-Chat questions, skill cards, busy follow-ups, and iOS Home-swipe protection &amp; tab swipes. |
| Workspace &amp; connection recovery | Compatible with `tmux 3.8` splits, Fit, and stopped-pane restarts; reuses recent remote terminals on Mac Viewer and skips unchanged Fit refreshes; restores saved tabs, splits, detached windows, and drafts after a Mac restart while preserving live tmux windows during partial recovery; supports individual paired-device reconnect, stalled Relay recovery, and Codex/Claude Code/Antigravity (including CLI 1.6) **Resume** preserving live model and effort. |
| Activity-first multi-Host Rooms &amp; pinning | Switch between Activity-First (Active / Recent / collapsible Hosts) and By-Host layouts on Mac and iOS; persist Room pins across devices (also via `ctrlx set-pinned`), sort Recent by recorded cross-device user interactions so passive terminal output never scrambles your list, and jump across Hosts from Needs Attention. |
| Keep Mac awake | Prevent Host idle sleep during long runs and remote sessions. |
| Matched themes &amp; custom shortcuts | Pick matching light/dark presets for Mac app and terminal; includes `⌘⇧T` Room new-tab picker, `⌘N` new note, `⌘J` toggle Room notes, and `⌘⇧N` New Room picker, with customizable shortcuts and conflict detection. |

</details>

<details>
<summary><strong>2. Input, feedback &amp; notes</strong> — Context dictation, annotations, phrases, share sheet &amp; Room Notes</summary>

| Feature | What you can do |
| --- | --- |
| Context-aware dictation + glossary | Correct voice input using your personal vocabulary plus branch names and paths from the current terminal, preserving English words in mixed Chinese/English dictation (optional cloud correction requires explicit opt-in) and detecting unavailable microphone audio with recovery steps; manage terms with the built-in Vocabulary Orbiter. |
| In-place screenshot annotations | Circle issues or draw arrows on file previews (images/PDFs), web pages, or simulators and attach the result directly to any chosen agent’s input draft. |
| Shared Room Notes &amp; reminders | Sync project notes, inline images (with direct photo/file selection), and to-dos incrementally across Mac, iPhone, and iPad using a unified editor with a draggable Mac notes panel, Active / Pending Acceptance / Done states, and **Remind on** dates (card highlights when due/overdue, no push noise); pasting into terminals or Workflows preserves images, with full CLI support. |
| Prompt editor (`Ctrl-G`) | Press `Ctrl-G` in Codex or Claude Code to write multiline prompts in your configured editor and return them to the terminal. |
| Quick commands &amp; synced phrases | Run common agent commands (such as `/diff`) from the menu, or insert saved phrases synced across paired devices. |
| Custom iPhone keyboard bar | Put frequent snippets and keys (`Tab`, `Ctrl-C`, arrows) right above the iOS terminal keyboard. |
| iOS Share Sheet | Share photos or files from other iOS apps straight into a chosen agent’s draft or the current Host Files folder. |
| Remote clipboard | Copy text or images from Host files to your device, or paste clipboard images directly into a Host directory. |

</details>

<details>
<summary><strong>3. Agent control, handoff, quotas &amp; providers</strong> — Cross-Agent Handoff, Fork, worktrees, Yolo &amp; Dashboard</summary>

| Feature | What you can do |
| --- | --- |
| Cross-Agent handoff &amp; same-Agent Context Fork | Hand off verified conversation context 3×3 across Codex, Claude Code, and Antigravity inside the unified Fork panel (or via `ctrlx agent fork`), or opt into **Use Context Fork** on the same agent type for a fresh curated-context conversation: keep the source alive, launch a new tab/directory/worktree, or return to a previous agent with delta-only updates; handles larger native transcripts with a conservative target-model budget, item preview &amp; pinning, multi-hop deduplication, authenticated `ctrlx context read`, and delivery retry banners. |
| Quick Fork (`⌘F`) + Git worktrees | Fork a supported conversation natively with context and live model/effort preserved, and optionally create a fresh Git worktree right from the Fork menu. |
| Custom Providers, auth &amp; Keychain | Configure multiple compatible API Providers for Codex, Claude Code, and Traex, or pick native / Gemini API Key / ADC auth for Antigravity; secrets stay in Mac Keychain with per-process isolation. |
| Model bar &amp; default Yolo Mode | Pin favorite models and reasoning effort levels to the status bar for one-click idle switching; configure per-agent-type default Yolo Mode (off by default) with per-pane overrides, with Codex and Antigravity delivering verified auto-approvals via native hooks and preserving policy across Host restarts. |
| Account switching &amp; CLI / plugin updates | Check, install, or update Codex and Claude Code CLIs and native plugins from Mac settings, and maintain bundled CtrlX native plugins (skills &amp; hooks) for Traex and Antigravity (also via `ctrlx agent-plugin`); sign out of shared official accounts cleanly to sign back in manually. |
| Dashboard resources &amp; quotas | Inspect Host CPU/memory/disk, OTLP session token/latency metrics, deduplicated Codex / Claude Code account quotas, and Antigravity subscription quota pools across Mac and iOS. |

</details>

<details>
<summary><strong>4. Multi-agent orchestration &amp; long runs</strong> — Orbie, Orbiters, Workflows, auto-retry &amp; notifications</summary>

| Feature | What you can do |
| --- | --- |
| Global assistant Orbie &amp; Feishu channel | Share one Orbie conversation across Mac global hotkey, iOS, and an optional owner-bound **Feishu direct-chat bot** (with live stage/elapsed-time cards); run on Codex, Claude Code, or Antigravity with role-file instructions to search prior work, inspect agent conversations, delegate in place to project agents with automatic read-only review, select/fork agents per Workflow run and receive verified Workflow results back in Orbie, and auto-resume once after auth failures. [Feishu setup](docs/orbie-feishu-channel-design.md) |
| Side-task &amp; scheduled Orbiters | Start or fork an independent side conversation, or save recurring responsibilities as user-confirmed lightweight **Orbiters** with scheduled runs and shared Mac/iOS controls to disable, archive, restore, or delete while preserving original terminals and receipts. |
| Visual Workflows &amp; 8 scenario templates | Start from **8 built-in engineering scenario templates** or custom flows; separate roles from steps, reuse one agent across multiple steps, bind roles to official subscriptions or cost-effective compatible API Providers, set `Model / Effort` per step, fan out/join/loop, and use zero-token content nodes — with one unified visual map across editor, live runs, and history. |
| Approval gates, auto-retry &amp; resume | Pause before protected actions at **human approval &amp; acceptance gates**, review saved replies from uncertain background steps before continuing, configure per-agent retry rules with **per-rule retry limits**, reconcile native failures and auto-resume on login expiry, recover accepted Workflow results even when a Stop hook is missed, step in mid-run, and recover runs after a Host restart. |
| Actionable notifications | Receive notifications only for approvals, questions, or completion; tap an iPhone lock-screen notification to land on the exact agent tab. |

</details>

<details>
<summary><strong>5. Inspecting results, built-in tools &amp; CLI API</strong> — Files, Git, Browser, Simulator, IPA installer &amp; CLI</summary>

| Feature | What you can do |
| --- | --- |
| Files &amp; rich Markdown previews | Browse, search, upload, and download Host files; preview images, PDFs, fast-seeking remote videos, and rich Markdown (including static HTML tables, collapsible sections, Mermaid diagrams, and automatic image retry on reconnect); open file links directly from terminal output (including Antigravity) or inline inside chat. |
| Git diffs &amp; worktree counts | Review diffs in the Mac Git tab and see how many unmerged commits each worktree has relative to the local main branch. |
| Host Chromium browser | Access Host `localhost` pages from any paired device with page audio, downloads, bookmarks, DevTools, Chrome Web Store / CRX / ZIP extensions, and non-blocking `beforeunload` dialog handling. |
| iOS Simulator &amp; shared control | View and operate the Mac’s simulator remotely, have agents record bug repros, and hand control back and forth cleanly. |
| Local IPA install to iPhone | Pick a device-signed local `.ipa` on Mac and install it onto a USB-connected iPhone. |
| Open `ctrlx` CLI &amp; cross-agent control protocol | Auto-installed `~/.local/bin/ctrlx` over local Unix-socket JSON-RPC with kernel process-tree verification for Rooms (including cross-device `set-pinned`), splits, pane capture, progress bars, notifications (including `--push`), Browser, Simulator, Room Notes (including reminder dates), Workflows (scenario templates/attachments/status/completion gates), Orbie, bundled &amp; Sidecar plugin maintenance (`agent-plugin` / `plugin`), CLI/App diagnostics (`version` / `doctor`), multi-Host workspace snapshots (`hosts`), programmatic Fork/handoff (`agent fork`), message receipts (`agent receipt`), and authorized handoff reads (`ctrlx context read`). [Full CLI reference](CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md) · [Sidecar guide](docs/plugins/sidecar-authoring.md) |
| Relay speed test &amp; cache tools | Measure Relay latency, jitter, upload, and download in settings; inspect and clean download/network caches. |

</details>

---

## Security, privacy & FAQ

<details open>
<summary><strong>Can the Relay see my code, terminal output, or files?</strong></summary>

No. Paired devices exchange **Curve25519 (X25519)** keys during pairing and derive symmetric session keys via **HKDF**. All workspace payloads are sealed end-to-end with **ChaCha20-Poly1305** before leaving your device. The Relay only routes ciphertext and handles pairing, presence, push delivery, and traffic metadata. Both devices connect outbound so your Host needs no open inbound ports, and you can self-host the Relay anytime. [Architecture &amp; encryption](docs/architecture.md) · [Self-hosting guide](docs/self-hosting.md)

Data sent by agents to model providers follows each CLI’s own configuration. Optional cloud dictation correction is off by default; only after explicit opt-in and consent does CtrlX send candidate transcriptions and a short excerpt from the current terminal directly to your chosen provider. [Voice input details](docs/terminal-quick-actions.md#context-aware-voice-input)

</details>

<details>
<summary><strong>Do I need an iPhone or iPad to use CtrlX?</strong></summary>

Not at all. A single Apple Silicon Mac gives you the complete workbench: real `tmux` terminals, 7 agent integrations, Orbie, Workflows, built-in Chromium Browser, iOS Simulator, Room Notes, and Dashboard. Pairing an iPhone, iPad, or second Mac is completely optional.

</details>

<details>
<summary><strong>Where do agents and models run? What does it cost?</strong></summary>

Agent CLIs, your codebase, the browser, and the simulator all run locally on your Host Mac, using your existing CLI accounts or configured model providers (billed by those providers). The CtrlX Mac app, iOS app, and Relay are open source; a self-hosted Relay in its default open mode requires no CtrlX account or subscription. Hosted Relay access keys and traffic quotas follow the operator’s configuration. [Relay setup](docs/self-hosting.md#optional-account-authentication-and-traffic-quotas)

</details>

<details>
<summary><strong>What happens if my Mac sleeps or closes its lid?</strong></summary>

For remote access, the Host Mac must stay **awake, online, and running CtrlX**. Enabling **Keep this Mac awake** in settings prevents idle sleep, though it does not guarantee connectivity with the lid closed. Locking or disconnecting your phone never interrupts agents running on the Host.

</details>

<details>
<summary><strong>How do I install on iOS in regions where it isn’t on the App Store yet? What about push on a self-hosted Relay?</strong></summary>

The initial iOS / iPadOS App Store release is available on the **US App Store** and is not yet listed in other regions such as Mainland China. If it isn’t available in your region — or if you want to build for development — you can build and sign the open-source app locally with Xcode, or install a signed IPA from Mac via **File → Install IPA on iPhone…**. [Local build &amp; install](RELEASE.md#local-overwrite-installation)

The hosted Relay includes push support. To send iOS push notifications through a self-hosted Relay, configure APNs as documented in the [APNs setup guide](docs/self-hosting.md#apns).

</details>

---

## Documentation, license & origin

- **Feature guides:** [Documentation index](docs/README.md) · [Input &amp; quick actions](docs/terminal-quick-actions.md) · [Files &amp; previews](docs/file-browser.md) · [Browser](docs/agent-browser.md) · [iOS Simulator](docs/agent-simulator-design.md) · [Workflows](docs/multi-agent-design.md) · [Full CLI API](CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md)
- **Self-hosting &amp; development:** [Self-hosting Relay](docs/self-hosting.md) · [Build instructions](AGENTS.md) · [Local installation &amp; release](RELEASE.md) · [Contributing](CONTRIBUTING.md) · [Release history](MODIFICATIONS.md)

The CtrlX Mac app, iOS app, and Relay are open source under **[GNU AGPL-3.0](LICENSE)**. Published binaries and the hosted Relay identify their corresponding source commit, and the Relay exposes version and source details through `/version` and `/source`.

CtrlX is an independent distribution based on [Gallager](https://github.com/gpambrozio/Gallager), with baseline commit `919c7772928531d4d0bb266bdf275691d361901e` dated 2026-08-14. It is independently maintained and is not affiliated with or endorsed by the Gallager project. See [NOTICE.md](NOTICE.md), [MODIFICATIONS.md](MODIFICATIONS.md), and [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
