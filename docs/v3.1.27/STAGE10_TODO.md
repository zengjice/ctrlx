# Stage 10: current-source acceptance

- [x] Run focused Swift/Python and resource checks.
- [x] Build current Mac Host and iOS device targets with serialized caches.
- [x] Run actual AGY Browser and private Simulator operations in an isolated signed Host.
- [x] Verify native forms/authentication with real CLI fixtures and client/Host contract regressions; record live cross-device limits.
- [x] Record scope, source hashes, device/paired-client gaps and native limitations honestly.
- [x] Verify canonical/bundled plugin equality, formatting, boundaries and original draft preservation.

Current-source acceptance (2026-12-09, agy 1.5.27 / bridge 0.2.2):

- Swift selection: 108 tests, 4 optional native cases skipped; later timer/Host
  merge check passed 4 tests, and the final ADC process-scope selection passed
  14 tests with 2 optional native cases skipped (overlaps the earlier selection).
- Python sidecar: 54 tests, 10 optional native cases skipped. Skill resources:
  24 tests passed. Native fixtures cover edit/overwrite/append allow and deny,
  44/60/100-column questions, multi-select, consecutive calls, and ADC token routing.
- Final Mac and iOS device-SDK Debug builds passed. Code/resource hashes match
  `build-inputs.json`; the built native bridge reports 0.2.2 and matches canonical.
- A separately signed private Host ran actual AGY tools through both Browser
  engines and an Agent-owned Simulator: identity, open, status, partial AX
  snapshot, screenshot and close passed. The Simulator home screenshot was
  visually inspected; final devices list is empty and Host/native process exited.
- An **additional** system Settings launch probe returned launched-but-activation-
  unconfirmed timeout. It was not resent or counted as passed. Its failed artifact
  remains for investigation; the basic Simulator scenario passed independently.
- Physical iPhone inventory is unavailable. Paired Mac/iPhone forms, real-account
  Google OAuth/Cloud/SSO/billing, and full Simulator app-activation acceptance
  remain unverified. No personal app, plugin profile or credentials were replaced.
- All 113 original drafts retain their original bytes. No commit/push/install.

Evidence: `.build-local/diagnostics/agy-support-next/`; successful signed native
case `.build-local/upstream-browser-proof.agy-next-basic-20261209/`; additional
unconfirmed activation case `.build-local/upstream-browser-proof.agy-next-20261209/`.
