# Stage 9: authentication, recovery and local duration

- [x] Verify native Google/Cloud/SSO/ADC authentication surfaces separately from SDK features.
- [x] Implement settings and launch/recovery inheritance only for verified native routes.
- [x] Expand state compensation for corroborated startup/Resume or delayed/lost hooks.
- [x] Measure confirmed local round duration with process/conversation/turn ownership.
- [x] Display local round duration separately from native first-token/API latency, preserving old-peer decoding.
- [x] Add identity, ordering, cancellation and existing-path regressions.

Verified native AGY_ADC_AUTH on agy 1.5.27 with private ADC credentials and a
loopback TLS fixture. The native client renewed a fixture token and used it for
userinfo/loadCodeAssist; no production account or model traffic was used. An
empty modelProvider override selects native auth even with a saved Gemini config.
Google OAuth/Cloud sign-in remain native menus; SDK-only endpoints are excluded.

ADC settings/provider selection, credential-location inheritance for Resume/Fork,
model discovery, lost-SessionStart explicit Resume state recovery, and distinct
Local round telemetry are implemented. Native summary + latest explicit input +
live process/conversation checks are required; state observation never creates a
Workflow completion receipt. Timing omits rounds with a missing endpoint.

Evidence: `.build-local/diagnostics/agy-support-next/` (native-adc, native-auth,
stage9-tests-fixed and timer-integration-tests-fixed).
