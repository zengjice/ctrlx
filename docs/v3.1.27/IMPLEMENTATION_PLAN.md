# Antigravity CLI support expansion

Implementation baseline: main `3f1d3226`, agy 1.5.26. This directory scopes the next incremental feature work; it does not change or promise an App release version. The user authorized implementing all feasible items in the capability audit.

## Scope

1. Orbie/Orbiter engine selection, Dashboard quotas, CLI installation/update and detailed native tool activity.
2. Native PNG/JPEG input across terminal screenshot/annotation targets and Workflow attachments; native receipt validation.
3. Native Fork through verified ACP, original-session preservation, model/configuration/directory inheritance and history/project discovery.
4. Structured questions and real permission/plan waiting states with current-request response checks.
5. User cancellation/Continue integration and corroborated native completion recovery; no premature Workflow handoff.
6. Native execution mode/agent selection and supported authentication/provider controls.

Preserve tmux-native operation, existing AgentID/process/conversation checks, single active Workflow occupancy, and user input/drafts. Never replay uncertain writes, alter running user sessions, or log/persist credentials in settings or diagnostics.

## Stages

- Stage 1: engine entry points, account quotas, CLI maintenance and tool activity.
- Stage 2: media transport, Fork and native history.
- Stage 3: interactive forms, interruption and final-state recovery.
- Stage 4: native mode/agent and authentication controls; integration validation.

Each stage has its own TODO file. Verified native boundaries and scoped fallbacks are recorded in ISSUES.md and plugins/antigravity/README.md. Native credentials and dedicated plan-approval automation are not advertised when the CLI provides no supported integration surface. Unsupported native surfaces must be demonstrated and tracked in ISSUES.md; an advertised capability alone is not acceptance. Model fixtures use private profiles/sockets and loopback endpoints, never live tasks or personal credentials.

## Validation

Focused Swift and sidecar tests, controlled native CLI probes, Mac and iOS device-SDK compilation, SwiftFormat and repository boundary/diff checks. Build caches are serialized. No Simulator build, live installation, publication or Relay deployment is part of this step.

Completed local acceptance on 2026-12-09:

- 256 Swift tests passed in the broad acceptance selection. Subsequent source-focused checks passed 69 tests; the final inherited-project Fork fix passed both Fork tests.
- 49 Python sidecar/native bridge tests passed; one optional native plugin-maintenance test was skipped. Additional private agy 1.5.26 probes verified historical ACP Fork, image payloads, single/multiple/write-in questions, command/file permission menus and cancellation without Stop.
- Final current-source Mac and iOS device-SDK Debug builds passed. Both were unsigned compilation checks; no App was installed.
- All 54 changed/new Swift files passed SwiftFormat lint. Python syntax, canonical/bundled plugin equality, brand/technical boundaries and diff checks passed.
- The 105 pre-existing draft files retain their original hashes. Source hashes, test logs and build logs are retained under `.build-local/diagnostics/agy-support-implementation/`; native probe evidence is under `.build-local/diagnostics/agy-capability-audit/`.

Full-App Mac/iPhone interaction, system notification display and real-account login-expiry recovery were not exercised. The native compatibility limits in ISSUES.md remain explicit capability boundaries.
