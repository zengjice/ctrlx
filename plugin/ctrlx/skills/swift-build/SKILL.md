---
name: swift-build
description: Default to ctrlx build run for direct local swift build/test, swiftc and xcodebuild commands so CtrlX coordinates concurrency slots and parallelism; run integrated repo scripts directly.
---

# Queued Swift builds (`ctrlx build`)

Inside local CtrlX sessions, route direct local `swift build`, `swift test`,
`swiftc`, and `xcodebuild` commands through `ctrlx build run -- ...` by default
so the Host bounds build concurrency, queues same-workspace builds FIFO, and
provides recommended compiler parallelism. Run `ctrlx build run --help` or
`ctrlx build <subcommand> --help` for exact flags.

## Default usage

Always place `--` before the build command. Pass `--cwd /abs/path` when running
outside the target directory.

```bash
ctrlx build run -- swift build
ctrlx build run -- swift test --filter MySuite
ctrlx build run --cwd /abs/path -- xcodebuild -scheme App build
ctrlx build run -- swiftc - -o /tmp/a.out < main.swift
```

- **Local native execution**: `ctrlx build run -- <cmd>` holds a Host slot
  lease while running `<cmd>` directly in your process tree with native
  `stdin`/`stdout`/`stderr`, TTY/colors, pipes, redirection, binary output, and
  environment. It creates no Host log files and rejects `--json`.
- **Parallelism**: Automatically injects `-j N` (`swift build`/`swift test`/
  `swiftc`) or `-jobs N` (`xcodebuild`) unless explicit parallelism or
  help/version flags are present, and exports `CTRLX_BUILD_JOBS`. Explicit
  flags always win; pass `--no-inject-jobs` to skip argv injection.
- **Privacy & queue controls**: Only the tool name / safe build summary (or
  explicit `--label`), workspace key, and status are sent to Host; full command
  arguments stay local. Inspect or manage slots with `ctrlx build status`,
  `list`, `cancel <id>`, `config`, and `clear-completed`. `build config` writes
  and `clear-completed` are operator-only (`operator_only` inside Agents).
- **Cancellation & timeout**: `--timeout S` cancels waiting or terminates the
  local build and exits `124`; Ctrl-C (`SIGINT`) / Host cancel exits `130`
  (`SIGTERM` exits `143`).

## Do not double-wrap

- **Integrated repo scripts**: In CtrlX, `./scripts/unit-tests.sh`,
  `./scripts/package-local-macos.sh`, `./scripts/package-local-ios.sh`,
  `./scripts/prepare-app-store-ios.sh`, `./scripts/build-ctrlx-vault.sh`,
  `./scripts/e2e-test.sh`, `./scripts/release.sh`, and
  `python3 scripts/local_build.py run` already coordinate their compile steps
  automatically—run them directly without wrapping again.
- Keep user-requested verbatim commands and remote `--host` operations
  untouched (`ctrlx build` is local-Host only).

## Fallback policy

Fall back to direct local execution **only** when confirmed **before launch**
that CtrlX is not running, local `ctrlx` lacks `build`, or the Host lacks
`build.acquire` (`method_not_found`). State the reason before falling back.

**Never** auto-rerun or fall back after a build starts, on uncertain handshake
or transport timeout, on build failure (non-zero exit), on `--timeout` (`124`),
on cancellation (`130`/`143`), or on `operator_only` / `invalid_params`.
