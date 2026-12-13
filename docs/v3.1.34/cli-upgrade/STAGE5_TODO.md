# Batch 5 — Agent, Workflow and Fork

- [x] Authenticated current Agent and workflow invocation status.
- [x] Native fork, same-type context fork and cross-Agent handoff entry points.
- [x] Existing verified-source, request-ID, config and worktree contracts reused.
- [x] Caller scope/authorization, CLI parsing and compatibility regressions.
- [x] Final documentation, static checks and affected-platform builds.

The main filtered run passed 159 tests across 17 suites. A final source-impact
check passed 12 tests across 3 suites, including 2 additional real Unix-socket
peer tests (161 distinct tests overall). This verifies kernel identity is
provided for every new authenticated method and claimed JSON PID is not authority.
Existing Fork/Handoff request deduplication, source replacement and configuration
inheritance regressions are included. No real Agent was launched or given input.

macOS workspace build and generic iOS device build passed with signing disabled.
Native Mac prerequisites ran sequentially before the workspace build. No App was
installed, no real Agent/HK or cross-device E2E was run, and no Simulator build
was added. Evidence is in `outputs/cli-upgrade-*.log`; changes remain uncommitted.
