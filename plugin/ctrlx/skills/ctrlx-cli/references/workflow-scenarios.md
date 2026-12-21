# Orbie workflow scenarios

## Choose the scope

Answer ordinary questions directly. For a lookup, read prior confirmed results
and check pending work and active runs. Explain what those results establish.
Do not start a run, associate an Agent or send input for a lookup.
Delegate each independent task to one verified Agent. Never execute it in
Orbie. Use a Workflow for independent review, collaboration or repeated
delivery. Follow an explicitly requested workflow.
Reuse a suitable saved definition before creating a new one.

When intent, scope, target and authorization are clear, act and explain why.
For material ambiguity, show one short recommendation card with the scenario,
reason, Host and directory, roles, deliverable, writes and unresolved choice.
Ask only for the missing decision. Treat commit, merge, push, installation,
publication and deployment separately. A packaging request ends with a candidate.

Check actual results against the goal. Report omissions and truncated evidence.
Verified completion alone cannot establish that an unmeasured behavior improved.
Use the prior result as context for a follow-up only under current authorization.
Never approve a human gate, exit a review loop for the reviewer, or remove a
gate to work around a blocked action.

## Preview a workflow

- `workflows templates` lists scenario IDs, versions, goals, roles, supported
  options, steps, loop round limits, expected evidence and effects.
- `workflows template SCENARIO` returns an unbound `definition` on this Host.
  Choose `feature`, `bugfix`, `hotfix`, `refactor`, `performance`, `release`,
  `investigation` or `code-review`. Use `--commit` only for authorized local
  commits in development scenarios. Only `release --publish` adds a verification
  loop, mandatory human approval, one publication and read-only verification;
  add `--no-artifacts` only for remote or container releases without local
  files/Git manifest checks (human approval remains mandatory). Pass
  `--output PATH` to write the unwrapped `definition` JSON directly for
  `workflows validate --file` and `workflows save --file`. Previewing does not
  save or start. Project conventions stay with the user and their workspace.
- `workflows list` reports `scenarioID` when a saved configuration came from a
  built-in template. `workflows run` returns round-1 pre-loop baseline results
  alongside final-round results labeled with `nodeName`, `roleName` and `round`.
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
   Compare verified results, `agents history` and `workflows run` where available.
   A title, recency or proximity to the directory alone is weak evidence.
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
   fits, create a new Agent in the intended project directory. Resolve any
   uncertain launch first. Wait for each new Agent to be ready and verify
   its ID, project and engine. Do not send or delegate the task separately.
5. Briefly explain each choice and the evidence. Use `workflows start --bindings`
   with distinct fresh discover entries for all execution roles. Keep the saved
   workflow intact. A changed target requires a new check before submission.

## Targeted Fork

For a verified source, check that the Host advertises `orbie.agents.fork`.
Use its exact `id`, `conversationID`, `runtimeID` and `project` from discovery.
Never fork yourself or a blank or stale conversation. No association is needed.

`ctrlx orbie agents fork HOST_UUID/PANE_UUID --conversation-id NATIVE --runtime-id RUNTIME --directory /project --title Fix --request-id UUID`

The child inherits the source configuration. If no candidate fits, use
`ctrlx orbie agents create --request-id UUID --title Fix --directory /project --plugin-id ENGINE --goal 'Role brief'`
with an engine from `ctrlx orbie engines`. The brief stays in a draft.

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
