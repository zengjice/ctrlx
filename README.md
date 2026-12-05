# CtrlX

CtrlX is an AI workbench for working with multiple agents. Describe what you need with context-aware dictation, have agents follow a workflow you approve, and take over from your Mac or iPhone to inspect and test the result.

[Install on Mac](#open-your-first-project-on-mac) · [Connect an iPhone](#connect-an-iphone-or-another-mac) · [Feature list](#feature-list) · [Documentation](docs/README.md) · [简体中文](README_ZH.md)

**Apple Silicon · macOS 26+ · iOS 18+.** Agents run on your Mac with your existing CLI accounts or configured model providers.

## Core features

| Area | Features |
| --- | --- |
| **Agent management and orchestration** | **Agent integrations:** Codex, Claude Code, Traex, OpenCode, pi and omp; extensible through plugins. |
| | **Reliable workflows:** follow the roles, steps and handoff conditions you confirm. |
| **Across devices** | **Switch devices freely:** pick up the same Room on Mac or iPhone while work runs on the Host. |
| | **Cross-user agent collaboration (planned):** bring agents from different Macs into one Room. |
| **Context** | **Context-aware dictation:** use project and terminal context to help correct names, paths and terminology. |
| | **Quick Fork:** give another agent the discussion so far to handle a separate feature or bug. |
| **Everyday experience** | **Workspace recovery:** restore tabs, layouts, editor drafts and resumable agent conversations. |
| | **Built-in tools:** inspect and test results in Browser, Files and the iOS Simulator. |
| | **Room notes:** keep details, commands and to-dos with each Room, shared between Mac and iOS. |
| | **Agent updates:** check and update Codex and Claude Code. |
| | **Tab groups:** keep an agent and its tools together. |
| | **Split views:** compare the terminal and its results side by side. |
| **Bots** | **Orbie, your global agent:** summon it to delegate work, check results and manage workflows. |
| | **Specialist Orbiters:** use preset instructions for focused work, such as maintaining your speech vocabulary. |
| | **On-demand specialist Orbiters:** start fresh or fork a conversation to handle a side task. |

## Context that carries over

**Keep the conversation with you, from the first request to testing the result.** Say you’re adding an export button to a report:

1. **Describe the change on Mac.** Attach a screenshot and dictate “Add an Export PDF button next to the filters and keep the column order.” Voice correction can draw on the project and terminal context. Check the draft and send it. [Context-aware voice input](docs/terminal-quick-actions.md#context-aware-voice-input)
2. **Fork an interruption into its own task.** Another bug comes up? Press ⌘F in a Codex or Claude Code tab. The new agent investigates with the discussion so far while you keep developing in the original conversation. Create a Git worktree from the Fork menu if you need separate code changes.
3. **Try it yourself on iPhone.** Tap a notification to answer the agent, then take over its `localhost` page in **Browser**. Export the report and open the PDF in **Files** from the downloads list. [Browser downloads](docs/agent-browser.md#human-downloads)
4. **Show the original agent what needs fixing.** A long heading is cut off? Circle it in the PDF, add the marked-up image to the original conversation’s draft and write “Please show the full heading.” Export again to check the fix. Web pages and simulators support the same annotation feedback. [File annotations](docs/file-browser.md#in-place-preview-annotation)

## Keep long-running tasks on track

**Turn a process you trust into a workflow you can run again.** Lay out the steps yourself or design them with Orbie, then confirm the assignments, expected results and handoff conditions before starting.

1. **Choose the roles and acceptance criteria.** Start with the **Develop, review and repair…** template. Pick Codex to develop and Claude Code to review. For the report, require matching records, unchanged column order and fully visible headings.
2. **Finish one step before handing it over.** Review starts only when Codex marks development complete. You can also have two reviewers check the implementation and tests in parallel, waiting for both results before continuing.
3. **Return findings to the original conversation.** Codex judges the findings and makes fixes, then the workflow runs another review as configured. Each step has a result you can inspect, and you can save the workflow to use again.

[Try the development, review and repair template](docs/multi-agent-design.md#developer--reviewer先开发再评审判断修复)

Work keeps running on your Mac when your iPhone disconnects, with notifications when an agent needs your answer. Enable **Keep this Mac awake** for long runs. After a Host restart, inspect the completed steps and choose **Continue** to resume.

**Let Orbie help you organize the work.** Summon Orbie from any Mac app to check progress, delegate work or manage a workflow. Use an **Orbiter** with preset instructions for specialist work, or create or fork one for an interruption, keeping Orbie’s main conversation focused.

## Product architecture

Agents, **Orbie**, **Workflow** and workbench tools run on your own **Host Mac**. **Viewers** connect through the **Relay**. The diagram includes the product vision: cross-user **Room collaboration** and the **Android Viewer** are still planned.

![CtrlX product vision. Orbie and Workflow run on your Host. Orbie can manage local Workflow runs through verified Host commands. In the Room, the development agent uses Codex and the test agent uses Claude Code. Agents on Lin’s, Mia’s and Sam’s Macs would join through the Relay. Paired iPhones and Macs also connect through the Relay. An Android Viewer is planned.](docs/assets/ctrlx-architecture.svg)

- **Remote control.** Paired iOS and macOS **Viewers** connect to your Host through the **Relay** with end-to-end encryption. An Android Viewer is planned.
- **Collaboration across Hosts.** Today the agents in a workflow run on the same Host. A **Room** groups your terminals, agents, and resource tabs on one Host. Planned cross-Host collaboration would let a Room span multiple Hosts. Teammates’ agents could join through the Relay and keep running on their own Macs.

## Get started

### Open your first project on Mac

Install tmux and CtrlX on an **Apple Silicon Mac running macOS 26 or later**.

```bash
brew install tmux
curl -fsSL https://ctrlx-1256844776.cos.ap-guangzhou.myqcloud.com/macos/mac.sh | bash
```

Open CtrlX to see your Rooms, including existing tmux sessions on the Host. You can start with just a terminal. To use an agent, install its CLI on that Mac, sign in and configure the integration under **Settings → Agents**. Choose **New Room → Start in Directory…** to open a project, or **+ → New Agent…** to add a tab to an existing Room.

For a first request, click the microphone and ask “How do I run this project locally?” Click again to finish, then check the draft and send it.

Codex, Claude Code and Traex have built-in integrations. Plugins are available for OpenCode, pi and omp. Actions such as answering structured questions and forking depend on the agent. Published Mac packages are Developer ID signed and notarized by Apple.

### Connect an iPhone or another Mac

1. **Install the Viewer.** Install CtrlX on another Mac or on an iPhone running **iOS 18 or later**.
2. **Choose the same Relay.** On both devices, select the hosted Relay at `wss://ctrlx.zengjice.com:7001` or enter the address of your own Relay. If your Relay requires an access key, save it under **Settings → Relay** on the Host before generating a pairing code. [Relay access keys](docs/self-hosting.md#optional-account-authentication-and-traffic-quotas)
3. **Enter the pairing code.** Generate a code on the Mac running your agents (the Host) and enter it on the Viewer. Open the original Room to pick up where you left off.

If you already have a CtrlX IPA signed for your iPhone, connect the phone to your Mac over USB and choose **File → Install IPA on iPhone…** in CtrlX on the Mac. You can also build and sign the app locally with Xcode. [Local installation](RELEASE.md#local-overwrite-installation)

Keep the Host awake, online and running CtrlX while you work remotely. To send iPhone push notifications through a self-hosted Relay, configure APNs. [Push notifications](docs/self-hosting.md#apns)

## Privacy and open source

Both devices connect outbound to the Relay, so the Host needs no open inbound port. Only the paired devices can decrypt workspace content. A self-hosted Relay in its default open mode requires no CtrlX account or subscription. [Architecture and encryption](docs/architecture.md) · [Self-hosting guide](docs/self-hosting.md)

Agents use the AI service you configure. If you enable cloud dictation correction, CtrlX sends candidate transcriptions and a short excerpt from the current terminal directly to your chosen service. [Voice input and shortcuts](docs/terminal-quick-actions.md)

The Mac app, iOS app and Relay are open source. [Technical documentation](docs/README.md) · [Contributing](CONTRIBUTING.md) · [Build instructions](AGENTS.md)

## License and origin

CtrlX is an independent distribution based on
[Gallager](https://github.com/gpambrozio/Gallager), with baseline commit
`919c7772928531d4d0bb266bdf275691d361901e` dated 2026-08-14. It is maintained
by ZengJice and is not affiliated with or endorsed by the Gallager project.

CtrlX is distributed under [GNU AGPL-3.0](LICENSE). Published binaries and the
hosted Relay identify their corresponding source commit. The Relay exposes
version and source information through `/version` and `/source`. See
[NOTICE.md](NOTICE.md), [MODIFICATIONS.md](MODIFICATIONS.md) and
[THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).

## Feature list

| Area | Feature | What you can do |
| --- | --- | --- |
| **Workspace** | Project terminals | Open a terminal in your project directory or pick up an existing tmux session on your Mac. |
| | Agent integrations | Use Codex, Claude Code and Traex in the same project, or add OpenCode, pi and omp through plugins. |
| | Agent updates | Check, update or repair the Codex and Claude Code CLI installations on your Mac. |
| | Tabs and splits | Group an agent with its tool tabs and put the terminal beside the result you’re checking. |
| | Cross-device access | Return to the same tab on iPhone or another Mac while the agent keeps running on the Host between connections. |
| | Workspace recovery | Enable recovery to get your tabs, splits and CtrlX editor drafts back after a Mac restart. |
| | Conversation recovery | Supported Codex and Claude Code versions can resume verified conversations automatically, or you can choose **Resume** in the recovery panel. |
| **Input and feedback** | Context-aware dictation | Let voice correction check branch names and paths against your terminal, then review the draft before sending. |
| | Prompt editor | Press Ctrl-G in Codex or Claude Code to compose a multiline request in your configured editor and return it to the terminal. |
| | Quick commands | Pick a command from the current agent’s menu, such as `/diff` in Codex to inspect changes. |
| | Quick phrases | Insert a saved instruction with a tap, and share your phrase library by enabling sync on both paired devices. |
| | Custom iPhone keys | Put frequently used text or keys such as Tab and Ctrl-C above the terminal keyboard. |
| | iPhone share sheet | Share from another app, then add photos to the chosen agent’s draft or upload files to the current Files folder. |
| | Remote clipboard | Copy text or images from Host files to your device, or paste an image from your clipboard into a Host folder. |
| | Screenshot annotations | Mark a problem in a file preview, web page or simulator and add the image to the agent draft you choose. |
| | Room notes | Save useful details, commands and to-dos per Room on the Host; revisit or add to them from Mac and iOS. |
| **Working with agents** | Orbie, your global agent | Open **Orbie** from the Mac toolbar and choose **Set Up Orbie…** or **Enable Orbie**. Set a global shortcut in **Settings → Keyboard Shortcuts → Orbie** to open the same conversation from any Mac app. |
| | Orbiters | Fork an Orbiter from your conversation with Orbie so it can handle a side task independently with the context you’ve already shared. |
| | Quick Fork | Press ⌘F in a Codex or Claude Code tab on Mac to fork a conversation. **Target Provider** lets you choose another provider configured for the same CLI. For separate code changes, create a Git worktree from the Fork menu. |
| | Model and reasoning effort | On supported agent tabs, put your preferred models and effort levels in the status bar and switch between them when the agent is idle. |
| | Account switching | With an official Codex or Claude Code account, sign out of the account shared by that CLI configuration on the Host and reopen the conversation to sign in manually. |
| **Long-running tasks** | Workflows | Save a workflow to use again. Agents on the same Mac follow the roles and handoff conditions you set. |
| | Workflow recovery | After a Host restart, inspect the completed steps and choose **Continue** to pick up the run. |
| | Questions and approvals | Tap an iPhone lock-screen notification to open the agent tab waiting for your answer. |
| | Usage and quotas | Check Host resource usage alongside quotas and reset times reported by Codex and Claude Code. A quota shared by multiple Macs appears only once. |
| | Keep Mac awake | Prevent the Host from falling asleep due to inactivity during a long run. |
| **Inspecting results** | Files | Browse, search and transfer Host files, follow links in Markdown previews, or play a video. |
| | Terminal file links | Open a file link in agent output to preview an image, a Markdown document or a Mermaid diagram. |
| | Git changes | Inspect file diffs in the Mac Git tab and see how many commits each worktree has yet to merge into the local main branch. |
| | Host browser | Use the Host’s Chromium from a paired device to open `localhost`, hear page audio and download files. |
| | iOS Simulator | See and operate the Mac’s simulator from a paired device, or ask an agent to record the steps that reproduce a bug. |
| | Shared tool control | Take over a web page or simulator, then hand control back to the agent when you’re done. |
| | Install on iPhone | Pick a local IPA on your Mac and install it on a USB-connected iPhone. |
| **Connection and privacy** | Encrypted pairing and self-hosting | Connect devices with end-to-end encryption over a hosted or self-hosted Relay without opening inbound ports on the Host. |
| **Planned** | Cross-user Rooms | Invite a teammate’s agent into the same Room while each agent runs on its owner’s Host. |
| | Android Viewer | Connect to an existing Mac workspace from an Android device. |
