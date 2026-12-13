# Batch 4 — Host diagnostics

- [x] Local/paired Host inventory and current connection state.
- [x] Read-only Room/Tab/pane/recovery snapshots, scoped to Host identity.
- [x] Offline/stale snapshot semantics and diagnostic regressions.

Viewer liveness tests exercise receipt/reset/reconnect over a disposable local
WebSocket server. Projection tests cover stable Room UUIDs, unknown/dead panes
and human resource tabs without control grants or browser URL tokens. Actual HK
runtime acceptance was not performed; output explicitly identifies retained
snapshots and stale/offline state.
