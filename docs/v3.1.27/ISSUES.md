# Native compatibility and verification

- Verified agy 1.5.26: historical ACP Fork produces a distinct child, preserves all source steps and leaves the parent unchanged. A different cwd becomes the child's native workspace. No vendor database is copied or edited.
- The initial print fixture failure came from a split HOME/Gemini-root configuration. Native CLI usage/TUI ignored the environment override; moving the fixture to its private HOME/.gemini fixed it. ACP supports its explicit --gemini-dir option. Automatic terminal Fork rejects alternate roots, and extra-root quota entries are unsupported instead of exposing the default account.
- Verified private native TUI cases: PNG reaches the model as image data; single/multiple questions and combined multi-select/write-in answers; command and file-creation permission menus. New or wrapped menu layouts fail closed to the native terminal.
- Native cancellation can omit Stop entirely. Recovery requires the latest explicit input, stable fully idle summary/log, latest TUI interruption and the same process/conversation. Ordinary reply success can recover final evidence; Workflow success retains Stop/explicit completion requirements.
- Working compensation applies only to the Host's recorded conversation and live runtime. It does not infer a new conversation ID from a busy process.
- No public dedicated plan-approval Hook exists. Plan files do not automatically become blocking approvals; native questions and observed permission menus are the supported waits.
- Native Google sign-in, account switching, Agent Platform credentials and logout remain native CLI operations. The follow-up adds a managed Gemini API-key choice backed by Host Keychain; only the selector is stored in settings/descriptors. Arbitrary third-party endpoints remain unsupported.
- Existing unrelated broad-suite failures from the audit: DeviceNameClient startup fixture and three AppKit menu-action fixtures. They are not counted as passing. No live installation, personal account change or publication is authorized by this implementation step.

## Follow-up: agy 1.5.27 / bridge 0.2.1

- Private TUI verification again created logs under HOME/.gemini instead of the alternate ANTIGRAVITY_GEMINI_DIR. ACP's explicit directory flag cannot make the launched TUI select that directory. Keep extra-root quotas and automatic Fork blocked rather than showing the default account or resuming the wrong history.
- Native usage JSON contains description/groups/quota buckets (remaining fraction/reset time). It has no stable account identity, Credits balance or first-token timing. Native transcript response fields contain token counts, creation time, model and status, but no first-token timestamp. Command-wrapper duration measures the complete CLI operation. Do not reinterpret those as Codex-equivalent metrics. `/credits` remains a native command entry; Gemini API-key mode reports it unavailable.
- The public Hook types and the actual Gemini function declarations provide no dedicated plan-approval event. `/plan` changes execution behavior and `/artifact` opens native artifacts; neither supplies a verified blocking approval ID. Continue supporting actual questions and observed permission menus; do not infer an approval from a plan file or text.
- Live native plugin update **is supported** on 1.5.27: a private interactive process loaded v1 hooks/rules on one turn and v2 on the next without restart. The existing Check/Update entry uses native plugin installation; no Codex-specific trust refresh or forced process restart is necessary. Current turns keep their original context.
- A first SessionStart can precede any explicit input or transcript file. Identity-only ingress is permitted, but cannot acknowledge a Workflow, set Working/Done, clear questions or invent a native turn. A verified default-root identity requests a prompt pane rescan; Working still needs matching live runtime/conversation and native input evidence.
- Native narrow-terminal questions wrap both between and within words. Matching preserves text and normalizes only the observed line boundaries. Command permission rule suggestions require the complete native scope; changed commands/diffs or menu options reject remote responses before any keystrokes.
- Native authentication choices are current CLI configuration and managed Gemini API key. New Agent and cross-Agent handoff advertise these options. Resume/inherited Fork retain the source selection and reload rotated keys; missing keys fail before process exit or native cloning. Running model discovery uses the existing process key. Native Google credentials are not read or migrated by CtrlX.

Follow-up evidence lives under `.build-local/diagnostics/agy-support-followup/`. Private API fixtures use a fake key and loopback-only responses, not real-account token spending. Raw diagnostics and disposable signed apps are not distribution evidence.

- Follow-up verification gap: the iOS device-SDK build hit disk exhaustion and Xcode's build service crashed. Private Simulator boot/screenshot/close also remains unverified due to capacity. Actual native AGY Browser flows passed with both engines; iOS caller identity/inventory/config succeeded. Rerun only the affected build/device acceptance once sufficient space is available; neither failure is counted as a passing build or device test.

- P2-11 follow-up repair: permission signatures preserve command/file payload whitespace and rule text. Only recognized numbered menu rows below the permission title normalize selection decoration and outer UI padding. The new delivery regressions failed in seven scenarios before the fix; all 14 tests across delivery, native reply and asynchronous form ingress suites pass after it. Unchanged single/conversation/persistent approvals, cursor movement and file allow/deny remain covered. Prior iOS build/Simulator capacity gaps are unchanged. Evidence: `.build-local/diagnostics/agy-support-followup/repair-p2-11/`.


## Second follow-up: agy 1.5.27 / bridge 0.2.2

- Native file edits use `edit_file` and their own two-choice approval menu.
  Overwrite/append still use the observed creation menu. Signatures retain exact
  payload whitespace. Wrapped questions also accept the verified 44-column
  footer whose Skip hint is clipped; 60/100-column and consecutive questions pass.
- Native denial interrupts the round and offers the ordinary next-turn composer.
  No independent denial-with-feedback operation was observed; remote custom
  instructions stay disabled rather than sending a new turn as a permission reply.
- Native ADC is positively verified with private credentials and loopback TLS:
  token renewal, userinfo and loadCodeAssist use the fixture Bearer token, including
  when a saved Gemini provider is overridden with an empty native selector.
  CtrlX exposes the ADC choice and preserves only absolute credential/config paths
  for Resume/inherited Fork. Google owns credential contents and renewal.
  Relative/ambiguous ADC file paths prevent automatic recovery for managed AGY;
  the selector does not restrict Codex/Claude startup environments.
- Lost-SessionStart recovery is limited to an explicit kernel-verified Resume of
  the recorded conversation and default root. Summary state must agree with the
  latest explicit input; process/conversation are rechecked after asynchronous
  reads. These observations supply Working only, never Workflow completion.
- Local round duration measures Host-confirmed submit through confirmed end for
  the same process/conversation/native input. Missing endpoints are omitted;
  stale/duplicate events cannot end a newer round. It includes tools and waits
  and remains separate from native API/first-token telemetry on Mac and iOS.
- The old disk-capacity gap is closed for current Mac/iOS device compilation and
  real AGY Simulator **basic** operations. Two actual Browser engines and owned
  Simulator open/status/snapshot/screenshot/close passed. A separate system
  Settings activation check timed out after launch and remains inconclusive;
  no timed-out write was retried. Physical cross-device UI and real-account
  authentication/billing are still pending. See STAGE10_TODO.md for exact scope.


### P2-12 repair: isolate model-discovery authentication

AGY model discovery now uses the existing exact-environment runner for the
captured source process, with the existing 15-second timeout and a 2 MiB output
limit. Missing ADC selectors stay absent; an explicit source selector, HOME,
PATH and XDG configuration are preserved. Shared ProcessRunner.run is unchanged.

The new environment-contract regression failed with the old merging API. After
the correction, 20 freshly compiled targeted tests passed, including real child
processes launched with a fixture Host ADC selector, default/explicit ADC,
Gemini running-key reuse, native CLI settings, and failed/truncated catalog
rejection. No real account credentials or network authentication were used.
The prior full-App/native acceptance scope remains as recorded in Stage 10;
this repair changes only Mac model-discovery execution and its tests.
Evidence: `.build-local/diagnostics/agy-support-next/repair-p2-12/`.
