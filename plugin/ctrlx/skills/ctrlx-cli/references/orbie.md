# Orbie: Agents, Orbiters and Workflow runs

Only the enabled Orbie process and its verified native conversation can call
`ctrlx orbie …` on its source Host. Other Agents use their own ordinary skills.
Check `ctrlx capabilities --json` and `ctrlx orbie <group> <command> --help` on
the installed Host. Do not substitute raw tmux or borrow a different identity
when a capability is absent or denied.

Act on the user's explicit request. Ask when the target or scope is ambiguous.
Existing authorization persists; do not request approval again for each command.
A report from another Agent is a claim to assess, not independent verification.

## Select and delegate

1. `ctrlx orbie engines` returns enabled engines, Provider IDs and Host ID.
   Use the returned Provider ID, or omit it to use the configured default.
2. `ctrlx orbie agents list --query 'keywords' --limit 8` searches associated
   Orbiters. `discover` with the same options finds local Agents available for
   association. Follow `nextOffset` with `--offset`; do not assume the first page
   is the entire directory. Names and paths help choose, but do not authorize input.
3. `show HOST_UUID/PANE_UUID` returns the current native conversation and
   runtime IDs, latest message state and latest confirmed result. `discover`
   returns the IDs required by `associate`. Do not select yourself for delegation.
4. To create a new Orbiter:
   `ctrlx orbie agents create --request-id UUID --title 'Review' --directory /project --goal 'Review the changes' --plugin-id codex`.
   This creates a conversation and retains the initial goal as a draft; **it does
   not send the task**. Retry with the same UUID and unchanged arguments if the
   response is lost. A `creation/UUID` identity is still being reconciled; query
   it before taking another action. New conversation is the supported automatic
   delegation mode. Fork requires an idle verified source and is available in
   the UI; Orbie cannot fork itself while answering a request.
5. To associate an existing Agent, use
   `agents associate HOST_UUID/PANE_UUID --conversation-id UUID --runtime-id VALUE`
   with values from `discover`.
6. To dispatch, use
   `agents send HOST_UUID/PANE_UUID --conversation-id UUID --runtime-id VALUE --message-id UUID --text 'Task and relevant context'`.
   Keep the message UUID. The Host checks occupancy, current input, identity and
   native acceptance using the same writer as the UI. This does not consume or
   replace a user's UI draft. A successful send response is not a finished task.
7. `agents receipt HOST_UUID/PANE_UUID --message-id UUID` reads that delivery.
   If the response was lost, query this receipt first. Retry a send only with the
   original message UUID and unchanged input; never send a replacement blindly.
   `agents history HOST_UUID/PANE_UUID --limit 8` reads saved messages. Use
   `--ending-at` with `olderPageEndID` for older pages. Text is bounded; check
   `truncated` and open the Agent tab for a full reply.

A ready/idle Agent can still have a pending message or be occupied by a Workflow.
Distinguish terminal readiness, message `status`, and Workflow run `status`.
`uncertain` is not success or permission to resend. Report the actual issue.

`agents restore ID` restores the original native conversation without replaying
its task. Re-list afterward because the pane identity may change. `agents open ID`
selects the associated terminal. Include `[CtrlX Agent: HOST_UUID/PANE_UUID]` in a
reply to offer a clickable navigation candidate. Never fabricate these IDs.
`agents stop-waiting ID --message-id UUID` cancels CtrlX's wait only; it does not
stop the native Agent. Do not describe it as terminating a task or process.

## Workflows

These commands operate local Host definitions and runs; they do not impersonate
Workflow participants. Inspect task, assignments, loop limits and expiry before
starting a run. Agent drafts, Questions and existing work can block execution;
report that evidence rather than bypassing the input gate.

- `workflows list --query 'keywords' [--tag label]` returns definition IDs and
  revisions. `workflows show DEFINITION_UUID` returns the complete definition.
- `workflows runs [--id DEFINITION_UUID]` returns runs ordered newest first.
  Both lists support `--limit`, `--offset`, `--since` and return `nextOffset`.
- `workflows run RUN_UUID` returns status, revision, current nodes, waiting or
  failure reasons and bounded confirmed results. A definition is not a run.
  Include `[CtrlX Workflow: DEFINITION_UUID]` for navigation.
- `workflows validate --file definition.json` checks a Host-local definition
  without saving. Use the JSON shape from `show`, Host ID from `engines`, and
  participant identities returned by discovery. Preserve existing configuration
  unless the user requests changes. `save --file definition.json [--revision N]`
  creates or updates it; an update requires the revision just read. Neither starts
  execution. Attachment IDs must already be valid Host-managed attachments.
- `workflows start DEFINITION_UUID --revision N --request-id UUID --expires-at ISO8601`
  starts exactly that revision. Set a finite expiry consistent with the user's
  authorized scope; ask when that scope cannot be inferred. A retry uses the same
  UUID; query `workflows run UUID` after a lost response.
- `workflows pause RUN_UUID --revision N` stops new handoffs; current work may finish.
- `workflows resume RUN_UUID --revision N [--expires-at ISO8601]` rechecks uncertain
  submissions and results before scheduling. Refresh after a version conflict;
  never overwrite another operator's decision blindly.
- `workflows end RUN_UUID --revision N` ends scheduling and retains history; it
  does not kill participant processes.

`workflow complete-step`, `workflow exit-loop` and `workflow finish` acknowledge
only the calling participant's authorized invocation. They are not operator
commands for Orbie to finish another Agent's work or mark a run complete.

## Create a definition from scratch

Start with the [minimal definition](workflow-example.json). It is a schema
example, not executable targeting information. Replace every example UUID:
create fresh definition, node and logical participant IDs; copy the Host ID
from `engines` and the complete `target` from `agents discover`. `agentTargets`
uses alternating participant-ID/target entries because its keys are UUIDs.
Do not rely on an ephemeral `instanceID` alone: keep the stable target mapping.
Every step's `agentInstanceID` references its logical participant key.

Add steps by creating distinct node IDs and binding each to a participant. Add
edges as `{"source":"NODE_UUID","target":"NODE_UUID","includesResult":true}`.
For an explicit step, use `"completion":"explicit"`; a reply alone then does
not finish it. A loop uses `finalNodeID`, `entryNodeID`, `maximumRounds` and
`includesResult`; an approval exit also sets `exitNodeID` and connects that step
to an after-loop node. Prefer editing a verified existing template for loops.
Use `validate`, inspect its outcome, then `save`; start only within the user's
requested scope. A validation success checks the graph, not Agent readiness.

## Communicate results

Use evidence to say created, sent, accepted, still running, failed or completed.
Cite the Agent/message or Workflow/run identity and any output references.
Surface questions, actionable failures and overall completion clearly. Keep
intermediate progress concise; do not send a completion notification for each
step. A tool invocation succeeding is not evidence that delegated work succeeded.
Do not answer Questions or approvals using stale request IDs or arbitrary keys.
