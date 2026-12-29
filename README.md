<div align="center">

<img src="docs/assets/ctrlx-icon.png" alt="CtrlX" width="88" />

# CtrlX

**One AI Agent Workbench for your terminal, browser, and iOS Simulator — run on Mac, take over from anywhere.**

Native Swift · **Start on one Mac, scale to personal mesh or team pools** · tmux-backed Cross-Agent Control Protocol · **Cross-Agent Handoff** · Open `ctrlx` CLI · E2EE · AGPL-3.0

[Install on Mac](#step-1-get-running-on-mac-no-phone-required) · [iPhone / iPad (US App Store)](https://apps.apple.com/us/app/ctrlx-ai-agent-workbench/id6841834552) · [66s Demo](#ctrlx-in-66-seconds) · [Topology](#start-on-one-mac-scale-without-boundaries) · [Handoff](#2-hand-off-context-across-agents-never-get-locked-into-one-cli) · [Protocol & CLI](#6-tmux-backed-cross-agent-control-protocol--open-ctrlx-cli) · [Agents](#supported-agents--capabilities) · [简体中文](README_ZH.md)

<sub>**Requirements:** Mac Host needs **Apple Silicon · macOS 26+ · tmux** ｜ Mobile Viewer needs **iOS / iPadOS 18+**. Uses your existing CLI logins or model providers — works completely standalone on a single Mac.</sub>

</div>

---

## CtrlX in 66 seconds

Whether you start from a project terminal, a multi-agent Workflow, or Orbie across Mac, iOS, and Feishu, everything lands in the same split-screen, cross-device workbench. Watch the **66-second walkthrough** (entering via Orbie to follow live Browser & iOS Simulator testing plus iPhone takeover and annotated feedback):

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

- Recorded with the **Orbit Notes** sample project (separate web and native iOS implementations); iOS Viewer footage is from an authorized isolated simulator, thinking/build waits are edited out, and rapid browser steps run at `0.5×` speed (labeled).
- This cut does not yet include Orbie automatic delegation or a completed multi-agent Workflow handoff. See [product demo scripts and notes](docs/product-demo-scripts.md) for clip details and upcoming captures.

</details>

---

## Start on one Mac. Scale without boundaries.

**Every Mac acts as Host, Viewer, or both.** Start standalone on one Mac, interconnect personal Macs into a boundless compute mesh, or run a centrally governed shared Host pool for your team — all over outbound-only `X25519 + ChaCha20-Poly1305` E2EE at native Swift speed:

<p align="center">
  <img src="docs/assets/ctrlx-topology-en.svg" alt="CtrlX dual collaboration topology: top panel shows Personal Boundless Peer Mesh interconnecting Mac Studio, MacBook Pro, Mac mini, and elastic extra Macs with iPhone and iPad Viewers; bottom panel shows Team Shared Governance Pool scaling Hosts and native Swift Viewers horizontally" width="100%" />
</p>

<table>
<tr>
<td width="50%" valign="top">
<strong>Personal · Boundless Peer Mesh</strong>
<ul>
<li><strong>Interconnect every Mac, switch freely:</strong> Mac Studio, MacBook Pro, and Mac mini act as Host + Viewer at once — sit at any machine and jump into any room, browser, or simulator with zero SSH tunnels.</li>
<li><strong>Expand compute without ceilings:</strong> Every extra Mac adds parallel capacity for agents, builds, browsers, and simulators — turning separate machines into one elastic workspace.</li>
<li><strong>Extend reach to iPhone &amp; iPad:</strong> Pair mobile Viewers to all your Hosts so approvals, annotations, and task steering follow you beyond every desk.</li>
</ul>
</td>
<td width="50%" valign="top">
<strong>Team · Governed &amp; Elastic</strong>
<ul>
<li><strong>Shared governance at the core:</strong> Centralize CLI logins, API providers, MCPs, Skills, Workflows, and warm repos on shared Mac Hosts (with optional self-hosted Relay) — no credential sprawl or laptop drift.</li>
<li><strong>Scale Hosts &amp; teammates horizontally:</strong> Add another Mac Host whenever concurrency grows; pair new teammates’ Mac and mobile Viewers in seconds.</li>
<li><strong>Governance without losing velocity:</strong> Everyone connects via native Swift Mac and iOS Viewers — full PTY speed, keyboard ergonomics, splits, and live browser control instead of sluggish web VDI.</li>
<li><strong>Host-scoped trust boundary:</strong> Pairing authorizes access at the Mac Host level (no per-member or per-Room ACL today) — every paired Viewer shares that Host’s full Room session snapshot along with terminal, file, browser, and simulator controls. Share a single Host only among mutually trusted teammates, and isolate distinct projects or trust boundaries onto separate Mac Hosts.</li>
</ul>
</td>
</tr>
</table>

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
<li><strong>Play to each agent’s strengths + 8 scenario templates:</strong> Decouple roles from steps and start fast from <strong>8 built-in engineering templates</strong> (such as <strong>Codex</strong> for dev/fixes + <strong>Claude Code</strong> for read-only review), reusing one conversation across triage and repair.</li>
<li><strong>Mix API Providers &amp; per-step models to cut costs:</strong> Bind roles to official subscriptions or cost-effective compatible API Providers (Keychain per-process isolation), configure <code>Model / Effort</code> per step, and use zero-token <strong>content nodes</strong> for pure fan-in forwarding.</li>
<li><strong>Reliable handoffs &amp; human approval gates:</strong> The Host verifies native receipts and final replies before advancing — supporting <strong>human approval gates</strong> for protected actions, <strong>live model switching on workflow-reserved agents</strong>, fan-out/join/bounded loops, <strong>per-rule retry limits</strong>, login-expiry recovery, and <strong>Host-restart resume</strong>.</li>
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

Once you’re running multiple Rooms, agents, and Workflows in parallel, **Orbie** acts as your advanced global command layer in one shared conversation:

- **One thread across Mac, iOS & Feishu direct chat:** Summon Orbie via Mac hotkey, iOS, or an owner-bound **Feishu bot** (with live stage, elapsed-time, and delegation cards), previewing workspace Markdown/Mermaid and **sandboxed HTML reports** inline.
- **Active orchestration, not plain chat:** Search prior work, inspect agent conversations, delegate in place to project agents with automatic read-only review, and select or fork agents per Workflow run with verified results returned straight back to Orbie.
- **Side-task & scheduled Orbiters:** Spin up or fork focused side threads, or save recurring responsibilities as user-confirmed **scheduled Orbiters** managed across Mac and iOS (**Run Now**, disable/archive/restore/delete); includes **Vocabulary Orbiter** for voice glossaries.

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
# 1. Scripting & ops: diagnostics, paired Hosts, bundled plugin updates & iPhone push
ctrlx doctor --json                                        # Diagnose CLI, App, API & plugin versions
ctrlx hosts list --json                                    # Inspect local & paired Host status
ctrlx agent-plugin update codex                            # Update bundled agent skills & hooks
ctrlx notify --title "CI" --body "Tests passed" --push     # Push to paired iPhone lock screen

# 2. Agent-callable workbench tools inside its own pane (process-tree authenticated by Host)
ctrlx browser action open --url http://localhost:3000      # Open & drive this agent's Chromium tab
ctrlx ios action open                                      # Boot private iOS Simulator
ctrlx agent fork start --request-id <UUID> \
  --conversation <SESSION_ID> --target-agent claude-code   # Launch a verified cross-agent handoff
ctrlx context read --handoff <UUID>                        # Pull omitted handoff history on demand
```

<sub>Go deeper: [Full `ctrlx` CLI & JSON-RPC reference](CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md) · [Write a custom Sidecar agent plugin](docs/plugins/sidecar-authoring.md) · [Architecture & identity contract](docs/architecture.md)</sub>

---

### 7. Thoughtful details built for heavy daily agent use

Beyond the core loop and open control plane, everyday friction is handled out of the box:

- **Unified Conversation UI & Opt-in Agent Chat (Experimental):** Orbie, Orbiters, and experimental Agent Chat share one conversation engine; once enabled per device, supported panes stay in Terminal by default on Mac (with a Terminal/Chat switcher) and default to Chat on iOS (with `tmux` mounted underneath), featuring incremental history indexing, preserved scroll positions, inline Markdown/Mermaid/HTML previews, and native Codex runtime sending & questions.
- **⌘F Quick Fork + Git Worktree + Isolated Providers:** Press `⌘F` for a fast native fork (preserving live model and effort), spin up an isolated **Git worktree**, and switch compatible API Providers with per-process Mac Keychain isolation.
- **Context Dictation + Shared Room Notes:** Mixed Chinese/English dictation corrected against terminal paths and your personal glossary; Room Notes sync inline images, status states, and **Remind on** due highlights across devices and paste with images intact.
- **Activity-First Multi-Host Rooms, Pinning & Resilient Recovery:** Switch between Activity-First and By-Host layouts with cross-device Room pins, drag live Agent tabs across Rooms on Mac, monitor deduplicated quotas in Dashboard, and recover `tmux 3.8` workspaces cleanly after reboot.

<table>
<tr>
<td width="50%" align="center">
<strong>iPhone Terminal · Light &amp; Dark</strong><br />
<sub>Matched app &amp; terminal theme with voice &amp; custom keys</sub><br /><br />
<a href="docs/images/screenshot/app-store-3.1.17/iphone/07-light-dark.png"><img src="docs/images/screenshot/app-store-3.1.17/iphone/07-light-dark.png" alt="iPhone real terminal light and dark comparison with voice, quick phrases, and custom keyboard buttons" width="100%" /></a>
</td>
<td width="50%" align="center">
<strong>Room Notes Card Deck</strong><br />
<sub>Synced across Mac &amp; iOS with inline images &amp; status tracking</sub><br /><br />
<a href="docs/images/screenshot/app-store-3.1.17/iphone/03-room-notes.png"><img src="docs/images/screenshot/app-store-3.1.17/iphone/03-room-notes.png" alt="iPhone Room Notes colorful cards shown in light and dark appearance" width="100%" /></a>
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
| **Any `tmux` CLI** | Plain `tmux` | Full PTY streaming & live mirroring | Standard terminal I/O | Native terminal control | Rooms, splits & open sidecar contract | [Sidecar spec](docs/plugins/sidecar-authoring.md) |

> **Note:** **Codex, Claude Code, Traex, and Antigravity** support the opt-in experimental **Agent Chat** (Terminal / structured Chat dual view) in Appearance settings. Check each guide above for supported CLI versions and Orbie compatibility.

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

<details>
<summary><strong>Self-host a personal or team encrypted Relay (optional, Docker Compose)</strong></summary>

```bash
git clone https://github.com/zengjice/ctrlx
cd ctrlx
./sbin/auto-env.sh && ./sbin/start_server.sh
```

<sub>One lightweight Swift Vapor server handles pairing, presence, and ciphertext routing on your own domain. See the <a href="docs/self-hosting.md">self-hosting guide</a> for TLS, access keys, and APNs push setup.</sub>

</details>

### Step 3 (next): Try a Multi-Agent Workflow and go further with Orbie

- **Try the Dev + Review Workflow:** In Workflows, pick **Quick start → Develop, review and repair…**, bind existing or newly launched agents to the Developer and Reviewer roles (choosing different compatible API Providers and model tiers per role if you like), fill in your task, and inspect or edit the steps before running (including optional commit/merge steps). [Template details](docs/multi-agent-design.md#developer--reviewer先开发再评审判断修复)
- **Go further with Orbie:** Open **Orbie** from the Mac toolbar, then choose **Set Up Orbie…** or **Enable Orbie** in its panel. Configure your global shortcut under **Settings → Keyboard Shortcuts → Orbie** to summon one cross-project conversation from any app to manage local agents and Workflows.

---

## Single-Host internals & roadmap

The topology above covers multi-Mac peer mesh and team Host pools. Inside each **Host Mac**, Orbie, Workflows, the tmux-backed Cross-Agent Control Protocol, and built-in workbench tools collaborate in layers and sync over an outbound-only E2EE Relay (planned **Cross-User Rooms** and **Android Viewer** are marked with dashed lines at the bottom):

![CtrlX single-Host architecture: Orbie, Workflows, and Room workbench on your Host Mac; paired iPhone, iPad, and Mac Viewers over an E2EE Relay; planned Cross-User Rooms and Android Viewer at the bottom.](docs/assets/ctrlx-architecture-en.svg)

---

## Full feature map

Expand any area below for the complete capability checklist:

<details>
<summary><strong>1. Workspace, multi-Host &amp; unified Chat</strong> — Rooms, splits, tab moves, Agent Chat, pinning &amp; recovery</summary>

| Feature | What you can do |
| --- | --- |
| Project terminals, splits &amp; tab moves | Launch terminals in a project directory or pick up existing `tmux` sessions; group and split agents beside live tools; drag tabs or Rooms into detached native Mac windows, or drag a live Agent tab onto another Room on the same Host without dropping its session. |
| Unified Chat UI &amp; opt-in Agent Chat (Experimental) | Orbie, Orbiters, and experimental Agent Chat share one conversation UI (off by default per device; when enabled, Codex, Claude Code, Traex, and Antigravity panes stay in Terminal by default on Mac with a Terminal/Chat switcher and default to Chat on iOS while keeping `tmux` mounted) — with incremental history indexing, preserved scroll positions, inline Markdown/Mermaid/HTML previews, verified full replies, native Codex runtime sending/navigation &amp; in-Chat questions, skill cards, busy follow-ups, and iOS Home-swipe protection &amp; tab swipes. |
| Activity-first multi-Host Rooms &amp; pinning | Switch between Activity-First (Active / Recent / collapsible Hosts) and By-Host layouts on Mac and iOS; persist Room pins across devices (also via `ctrlx set-pinned`), sort Recent by real cross-device user actions so passive terminal output never scrambles your list, and jump across Hosts from Needs Attention. |
| Workspace &amp; connection recovery | Compatible with `tmux 3.8` splits, Fit, and stopped-pane restarts; reuses recent remote terminals on Mac Viewer and skips unchanged Fit refreshes, with lower-latency remote input and Room Notes sync; restores layouts and drafts after reboot while preserving live partial windows; supports individual paired-device reconnect, stalled Relay recovery, and Codex/Claude Code/Antigravity (including CLI 1.6) **Resume** preserving live model and effort. |
| Keep awake, themes &amp; shortcuts | Prevent Host idle sleep; matched light/dark app &amp; terminal presets; `⌘⇧T` new Room tab, `⌘N` new note, `⌘J` toggle Room notes, `⌘⇧N` New Room picker, and customizable shortcuts with conflict detection. |

</details>

<details>
<summary><strong>2. Agent control, handoff, Providers &amp; quotas</strong> — Cross/same-agent handoff, worktrees, Yolo &amp; Dashboard</summary>

| Feature | What you can do |
| --- | --- |
| Cross-Agent handoff &amp; same-Agent Context Fork | Hand off verified context 3×3 across Codex, Claude Code, and Antigravity inside the unified Fork panel (or `ctrlx agent fork`), or opt into **Use Context Fork** on the same agent type for a fresh curated thread: keeps source alive, supports delta-only return to previous agents, large native transcripts, conservative target-model budgeting, preview pinning, multi-hop deduplication, and `ctrlx context read`. |
| Quick Fork (`⌘F`) + Git worktrees | Fork an idle conversation natively with context and live model/effort preserved, and optionally create an isolated Git worktree right from the Fork menu. |
| Custom Providers, session control plane &amp; plugins | Configure compatible API Providers for Codex, Claude Code, and Traex or native / Gemini Key / ADC auth for Antigravity (Keychain per-process isolation); unified Agent session control plane for verified cross-device rename and model switching (including workflow-reserved agents); Codex and Antigravity native-hook Yolo auto-approvals; manage CLIs and bundled native plugins from Mac settings or `ctrlx agent-plugin`. |
| Dashboard resources &amp; quotas | Inspect Host CPU/memory/disk, OTLP session tokens/latency, deduplicated Codex / Claude Code account quotas, and Antigravity subscription quota pools across Mac and iOS. |

</details>

<details>
<summary><strong>3. Workflows, Orbie, Feishu &amp; scheduled Orbiters</strong> — 8 templates, approval gates, delegation &amp; push</summary>

| Feature | What you can do |
| --- | --- |
| Visual Workflows &amp; 8 scenario templates | Start from **8 built-in engineering scenario templates** with streamlined split creation &amp; run views; decouple roles from steps, mix official and compatible API Providers per role, set `Model / Effort` per step (with live model switching on reserved agents), use zero-token content nodes, and share one visual map across setup, live runs, and history. |
| Approval gates, retries &amp; resume | Pause protected actions at **human approval &amp; acceptance gates**, review saved replies from uncertain background steps before continuing, configure per-rule retry limits, auto-resume on login expiry, recover accepted results even when Stop hooks are missed, step in mid-run, and recover after Host restarts. |
| Global assistant Orbie &amp; Feishu channel | Share one Orbie conversation across Mac global hotkey, iOS, and an optional owner-bound **Feishu direct-chat bot** (live stage/elapsed-time cards); customize role files, search prior work, inspect agent chats, delegate in place to project agents with automatic read-only review, select/fork agents per Workflow run with verified results returned to Orbie, and auto-resume once after auth failures. [Feishu setup](docs/orbie-feishu-channel-design.md) |
| Side-task &amp; scheduled Orbiters | Spin up or fork focused side threads, or save recurring responsibilities as user-confirmed **scheduled Orbiters** with shared Mac/iOS **Run Now**, disable (with Disabled badge), archive, restore, and delete controls (keeping original terminals and receipts intact). |
| Actionable push notifications | Notify only on approvals, questions, or completion; tap an iPhone lock-screen notification to land straight on that agent tab. |

</details>

<details>
<summary><strong>4. Input, notes, built-in tools &amp; <code>ctrlx</code> CLI</strong> — Voice, annotations, Files, Browser, Simulator &amp; protocol</summary>

| Feature | What you can do |
| --- | --- |
| Context dictation, annotations &amp; input tools | Mixed Chinese/English dictation corrected against terminal paths and personal glossary (unavailable-mic detection + Vocabulary Orbiter); circle/annotate file previews, web pages, or simulators back to any agent draft; `Ctrl-G` prompt editor, quick commands, synced phrases, custom iPhone keybar, iOS Share Sheet, and remote clipboard. |
| Shared Room Notes &amp; reminders | Sync text and inline images incrementally across Mac, iPhone, and iPad (unified editor, draggable Mac panel) with status states and **Remind on** due highlights (no push noise); pastes into terminals or Workflows with images intact, with full CLI support. |
| Files, Git, Browser &amp; iOS Simulator | Cross-device Host file browser with rich Markdown/Mermaid and fast-seeking remote video previews (clickable in terminals including Antigravity and inline in chat); Git diffs &amp; unmerged worktree counts; Host Chromium browser (extensions/DevTools/audio/non-blocking `beforeunload`); private iOS Simulator takeover &amp; recording; local `.ipa` USB install from Mac. |
| Open `ctrlx` CLI &amp; cross-agent control protocol | Auto-installed `~/.local/bin/ctrlx` over Unix-socket JSON-RPC with kernel process-tree verification for Rooms (`set-pinned`), splits, capture, progress bars, `notify --push`, Browser, Simulator, Notes, Workflows, Orbie, `agent-plugin`/`plugin`, `version`/`doctor`, `hosts`, `agent fork`/`receipt`, and `context read`; open Sidecar contract for custom agents. [Full CLI reference](CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md) · [Sidecar guide](docs/plugins/sidecar-authoring.md) |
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
