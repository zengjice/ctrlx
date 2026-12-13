# Batch 2 — diagnostics and maintenance

- [x] Version and doctor commands with structured diagnostics.
- [x] Agent skills/hooks status and reinstall scoped to config root.
- [x] JSON errors and nonzero failures remain consistent.
- [x] Command/service regressions and maintained skill references.

Seven real-CLI tests use disposable Unix sockets/App bundles for JSON RPC errors,
transport errors, old capability sets, due-filter gating and CLI/App version
identity (including a bare argv[0]). Skills resource/link/bundle checks: 24 passed.
