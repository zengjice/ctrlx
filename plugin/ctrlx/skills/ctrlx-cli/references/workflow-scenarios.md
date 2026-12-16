# Orbie workflow scenarios

## Choose the scope

Answer ordinary questions directly. For a lookup, read prior confirmed results
and check pending work and active runs. Explain what those results establish.
Do not start a run, associate an Agent or send input for a lookup. For a single
authorized task use one verified Agent. Use a Workflow for independent review,
collaboration or repeated delivery. Follow an explicitly requested workflow.
Reuse a suitable saved definition before creating a new one.

When intent, scope, target and authorization are clear, act and explain why.
For material ambiguity, show one short recommendation card with the scenario,
reason, Host and directory, roles, deliverable, writes and unresolved choice.
Ask only for the missing decision. Treat commit, push, installation, publication
and deployment separately. A packaging request ends with a candidate.

Check actual results against the goal. Report omissions and truncated evidence.
Verified completion alone cannot establish that an unmeasured behavior improved.
Use the prior result as context for a follow-up only under current authorization.
Never approve a human gate, exit a review loop for the reviewer, or remove a
gate to work around a blocked action.

## Preview a workflow

- `workflows templates` lists scenario IDs, goals, roles, expected evidence and effects.
- `workflows template SCENARIO` returns an unbound `definition` on this Host.
  Choose `feature`, `bugfix`, `hotfix`, `refactor`, `performance`, `release`,
  `investigation` or `code-review`. Use `--commit` only for authorized local
  commits in development scenarios. Only `release --publish` adds a mandatory
  human approval, one publication and read-only verification. Save just the
  `definition` object to the validation file. Previewing does not save or start.
  Project conventions stay with the user and their workspace.
- If `run.summary.pendingApprovalID` is present, direct the user to Review
  proposed action in the run. Never issue Continue to approve. If publication
  is uncertain, inspect the destination and report the gap without repeating it.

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
