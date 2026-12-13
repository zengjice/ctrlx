# CLI and bundled Agent plugin upgrade

Five implementation batches for the CLI audit, based on `ed3d5ac6`. This is an
implementation record, not a release/version change for the App.

1. Repair same-version skills reinstalls, retain independent hook versions and
   bump the changed skill packages. Verify source/bundle synchronization.
2. Add version/doctor and structured Agent-plugin maintenance; unify JSON error
   output. Sidecar updates remain separate from Agent skills/hooks.
3. Expose date-only note reminders, including revision-checked set/clear and due
   filtering, through the existing Room notes store.
4. Expose read-only paired-Host and workspace/recovery diagnostics through the
   local App. Remote pane identities remain scoped to their Host.
5. Add authenticated current-Agent/workflow inspection and native Fork/Handoff
   commands that reuse the existing launch, verified-source and request-ID paths.

Each batch has a `STAGE{N}_TODO.md`. Validate focused behavior, command parsing,
authorization and existing callers, then run repository boundaries and affected
platform builds. Tests use mocks/private resources; no live task input or App
installation is part of this work. Experimental Chat control remains deferred.

Implementation and verification are complete: 161 distinct focused Swift tests,
76 Python checks, static checks, macOS and iOS device-SDK builds passed. Ten
optional Antigravity native checks were skipped. Experimental Chat control,
remote shell execution, automatic reconnect and recovery mutations are not part
of these read-only diagnostic APIs.
