# Orbie workflow scenarios

## Choose the scope

Answer ordinary questions directly. For a lookup, read prior confirmed results
and check pending work and active runs. Explain what those results establish.
Do not start a run, associate an Agent or send input for a lookup.

Pick the lightest mode that protects the outcome:
- **Saved Orbiter:** matches an enabled Bot's declared `duties` and references.
- **Single ordinary Agent:** localized edits, copy/docs, quick scripts, single-file
  fixes with obvious causes, one-off prototypes/comparison pages, focused research,
  or follow-up tweaks on an existing single-Agent deliverable. Never execute in Orbie.
- **Workflow:** explicitly requested workflows, multi-file features, shared core
  refactors, complex or regression-prone bugfixes, release-branch hotfixes,
  measurable performance work, releases/approvals, or any task needing independent
  review, collaboration or a repair loop.
- **Read-only built-in presets (`investigation`, `code-review`):** reserve `investigation`
  for complex multi-hypothesis incidents requiring structured evidence separation
  (use a read-only lookup or single Agent for simple log checks), and `code-review`
  for formal independent diff/PR/commit audits.

**Always check `workflows list` first:** run `ctrlx orbie workflows list` to see
both saved project workflows and the 8 read-only built-in preset configurations
(`Feature`, `Bugfix`, `Hotfix`, `Refactor`, `Performance`, `Release`,
`Investigation`, `Code Review`). Reuse a suitable saved project workflow before
starting a built-in configuration directly with `--task`, fresh `--bindings` /
`--launch-specs`, optional `--commit` / `--acceptance` / `--publish` /
`--no-artifacts` / `--max-rounds N`, and required `--room-id`.

When intent, scope, target and authorization are clear, act and explain why.
For material ambiguity—or a borderline medium engineering task where single Agent
vs Workflow is genuinely unclear—show one short recommendation card with the
recommended mode/scenario, 1-line reason, Host and directory, roles or
engine/model/effort, deliverable, writes and the alternative option. Ask only for
the missing decision. Treat commit, merge, push, installation, publication and
deployment separately. A packaging request ends with a candidate.

Check actual results against the goal. Report omissions and truncated evidence.
Verified completion alone cannot establish that an unmeasured behavior improved.
Use the prior result as context for a follow-up only under current authorization.
Never approve a human gate, exit a review loop for the reviewer, or remove a
gate to work around a blocked action.

## Use built-in preset configurations

- `workflows list` returns user-saved workflow definitions followed by the 8
  read-only built-in preset configurations (`isBuiltIn: true`, scenario IDs
  `feature`, `bugfix`, `hotfix`, `refactor`, `performance`, `release`,
  `investigation`, `code-review`). Built-in presets cannot be edited or deleted
  and upgrade automatically with CtrlX.
- `workflows show DEF_UUID [--acceptance] [--commit] [--publish [--no-artifacts]]`
  inspects the full roles (including deterministic QA role ID when `--acceptance`
  is set), steps, and revision of any saved or built-in configuration.
- Start a built-in preset directly via `workflows start DEF_UUID --revision N`
  with `--bindings` / `--launch-specs` (supports Fresh or Fork mode and
  optional `autoRecycle` to close idle auto-created tabs without archiving when
  the run ends or completes):
  - Use `--acceptance` on development presets (`feature`, `bugfix`, `hotfix`,
    `refactor`, `performance`) to add a 3rd `QA` role with explicit
    `Design test cases` (pre-implementation) and `Verify test cases`
    (post-review, supports `return-to-loop` to same-round `Judge findings`).
  - Use `--commit` only for authorized local commits in development presets
    (freely combinable with `--acceptance`).
  - Only `release` supports `--publish` (adds verification loop, mandatory human
    approval, one publication and read-only verification); add `--no-artifacts`
    only for remote or container releases without local Git/artifact manifest
    checks (human approval remains mandatory).
  - Pass `--max-rounds N` (`1...2147483647`) to override the loop round limit
    for this run only on looping built-in presets (`feature`, `bugfix`, `hotfix`,
    `refactor`, `performance`, and `release --publish`); non-looping presets
    (`investigation`, `code-review`, and `release` without `--publish`) reject it.
  - Always pass `--room-id ROOM_UUID` when starting any saved configuration or
    built-in preset; all participating Agents (including cross-Host Room
    members) must belong to that Room without mutating the configuration.
- `workflows run` returns round-1 pre-loop baseline results alongside
  final-round results labeled with `nodeName`, `roleName` and `round`.
- If `run.summary.pendingApprovalID` is present, direct the user to Review
  proposed action in the run. Never issue Continue to approve. If
  `run.summary.awaitingStepCompletion` is true, notify the user that the step
  stopped and is waiting for a reply or completion. If publication is uncertain,
  inspect the destination and report the gap without repeating it.

## Choose Agents for each run

The workflow defines roles. Orbie selects their Agents anew for each authorized
run. Both project Agents and Orbiters can participate in place. No association
is required. Honor explicit choices and confirm the Host, project and worktree. Treat
saved targets as candidates. Ask before substituting for a named Agent.

1. Check `workflows runs` and `agents pending` to avoid duplicate work. Use
   `tabs list` and `tabs content` for local candidates including ordinary tabs.
   Compare `room`, `customDescription`, `inOrbieRoom`, `gitWorktreePath`,
   verified results, `agents history` and `workflows run` where available.
   A title, recency or proximity to the directory alone is weak evidence.
   Keep context isolated: never bind an unrelated project-repo Agent to a
   host-general Workflow, and do not reuse a same-repo Agent for an unrelated
   subtopic without verified topical overlap (`tabs content`). Missing
   `gitWorktreePath` means unknown, not non-repo—create a fresh participant
   when uncertain.
2. Prefer the original implementer or the author of a likely regression, then
   someone who handled this task or incident, then related work in this module.
   Match the role. An investigator should know the evidence, a release manager
   the release process. Keep reviewers and verifiers independent of the author
   and their forks. Use a fresh reviewer if needed.
3. Refresh `agents discover`. Reuse a relevant `ready` Agent with no
   `availability` issue. If the best match is working or already assigned, use
   [targeted Fork](#targeted-fork) when supported.
   Fork copies context and shares files. Coordinate conflicting writes or use
   an authorized isolated worktree. Never interrupt, move, clear drafts or
   answer questions or approvals to free a candidate.
4. If a safe Fork is unavailable, try the next qualified candidate. If none
   fits, follow the [engine, model and effort guide](orbie-models.md): inspect
   `ctrlx orbie engines --models` and create a new Agent in the intended project
   directory (or Host `homeDirectory` from `engines` for non-project host tasks;
   never Orbie's own role directory) with an appropriate `--plugin-id`,
   `--model` and `--effort` (preferring a distinct healthy engine or model
   family for an independent Reviewer/Verifier when multiple engines are
   healthy). Resolve any uncertain launch first. Wait for each new Agent to be
   ready and verify its ID, project and engine. Do not send or delegate the task
   separately.
5. Briefly explain each choice and the evidence. Use `workflows start --bindings`
   with distinct fresh discover entries for bound execution roles. For roles
   that should be spawned lazily on demand with a specific engine, provider,
   model/effort and room/directory (instead of pre-creating a live tab ahead of
   time), either save `agentLaunchSpecs` on the definition or pass
   `--launch-specs FILE` on `workflows start` (role keys must be disjoint from
   `--bindings`; Host rejects any auto-created role whose explicit or inherited
   directory resolves to Orbie's role directory). Keep the saved workflow intact.
   A changed target requires a new check before submission.

## Targeted Fork

For a verified source, check that the Host advertises `orbie.agents.fork`.
Use its exact `id`, `conversationID`, `runtimeID` and `project` from discovery.
Never fork yourself or a blank or stale conversation. No association is needed.

`ctrlx orbie agents fork HOST_UUID/PANE_UUID --conversation-id NATIVE --runtime-id RUNTIME --directory /project --title Fix --request-id UUID`

The child inherits the source configuration. If no candidate fits, use
`ctrlx orbie agents create --request-id UUID --title Fix --directory /project --plugin-id ENGINE [--model MODEL [--effort LEVEL]] --goal 'Role brief'`
with a healthy engine and model from `ctrlx orbie engines --models`. The brief stays in a draft.

Keep one creation UUID per child. On a lost reply, check
`agents show creation/UUID` and retry only with identical arguments.
Resolve any pending creation before trying an alternative. Refresh
`agents discover` to find the returned child ID and check its readiness.

## Decide which workflow fits

| Scenario | Choose it for | Evidence to check |
| --- | --- | --- |
| Feature | A change in observable behavior | Acceptance checks and unverified interactions |
| Bugfix | A specific defect | Same case before and after, plus a working path |
| Hotfix | A production incident on a known release | Minimal patch, rollback and monitoring |
| Refactor | Simpler code with the same behavior | Compatibility and comparisons |
| Performance | Measurable improvement | Comparable samples, failures, costs and end-to-end coverage |
| Release | A build or release | Exact commit, components, hashes, channel and recovery |
| Investigation | A question needing more evidence | Facts, counterexamples and unknowns |
| Code Review | Independent inspection of changes | Introduced risks and baseline issues separately |

For example, explain a known timeout directly from a verified result. If the
user later requests a fix, check the original scope and use the reproduction
evidence in a new Bugfix task. If they want lower latency across the full
interaction, choose Performance and separate local from end-to-end results.

Return to [Orbie operations](orbie.md#workflows) to validate the draft, save
the definition and start the exact saved revision.
