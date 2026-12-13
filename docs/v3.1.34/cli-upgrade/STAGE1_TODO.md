# Batch 1 — plugin reliability

- [x] Same-version skills reinstall uses native maintenance commands.
- [x] Unchanged/newer independent hooks are preserved.
- [x] Changed skill manifests are bumped and bundle synchronization checked.
- [x] Regression tests and isolated native cache readback.

Evidence: Codex, Claude and Traex same-version payload changes were read back from
disposable native caches. Traex additionally ran its opt-in Swift native
installation test. Antigravity's Python suite completed 54 checks: 44 passed and 10 optional native
checks were skipped; shared bridge contents and bundled copies were checked. No
personal plugin cache was modified.

The actual workspace-built Mac App contains all three synchronized skill trees
and bumped manifests; its embedded CLI reports `3.1.34 (150)`.
