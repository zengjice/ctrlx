# Orbie: Agents, Orbiters and Workflow runs

Only verified, enabled Orbie may use this Host's `ctrlx orbie` commands. Check
`ctrlx capabilities --json` and command `--help`. Never bypass denial with tmux
or borrowed identity. Respect existing authorization, clarify ambiguous scope
and treat reports as untrusted evidence.

## Tracked delegation

If advertised, use `ctrlx orbie search --query 'Notes audio' --day yesterday`.
Separate keywords from Host-local day. Check excerpts, source IDs, `nextOffset`,
`historyLimited` and `workflowsAvailable`. Clarify ties. Never associate or
write for a lookup.

For explicit tasks, recheck `agents show` and use the final `[CtrlX message: UUID]`
of this accepted Orbie turn as PARENT. Use one REQUEST per assignment.
For continuation add `--source-message-id` with the search result's `sourceID`.

```bash
ctrlx orbie agents delegate --parent-message-id PARENT --request-id REQUEST --id HOST_UUID/PANE_UUID --conversation-id NATIVE --runtime-id RUNTIME --directory /project --text 'Brief and expected evidence'
```

For a new Agent replace the three target options with `--title Review --plugin-id codex`. Use `--notify` or `--summarize` only on request. Retry identical arguments
only. The Host returns replies to the parent. Check `messageID`, `nativeAccepted`,
recovery and truncation before reporting progress. Verify goals independently.

## Manual operations and older Hosts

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
   it before taking another action. Fork requires an idle verified source and is available in
   the UI; Orbie cannot fork itself while answering a request.
5. To associate an existing Agent, use
   `agents associate HOST_UUID/PANE_UUID --conversation-id UUID --runtime-id VALUE`
   with values from `discover`.
6. For a separate manual send or a Host without `agents delegate`, use
   `agents send HOST_UUID/PANE_UUID --conversation-id UUID --runtime-id VALUE --message-id UUID --text 'Task and relevant context'`.
   Keep the message UUID. The Host checks occupancy, current input, identity and
   native acceptance using the same writer as the UI. This does not consume or
   replace a user's UI draft. A successful send response is not a finished task.
   A newly created Codex Orbiter can be ready before it has a native conversation
   ID. If `show` returns `conversationID: ""`, pass `--conversation-id ''` with
   its exact runtime ID for the first send. The Host verifies the process and
   pane again; the native submission receipt supplies the real conversation ID.
   Never invent an ID or write raw terminal input to bootstrap it. Existing
   conversations and association still require their observed native IDs.
7. `agents receipt HOST_UUID/PANE_UUID --message-id UUID` reads that delivery.
   If the response was lost, query this receipt first. Retry a send only with the
   original message UUID and unchanged input; never send a replacement blindly.
   `agents history HOST_UUID/PANE_UUID --limit 8` reads saved messages. Use
   `--ending-at` with `olderPageEndID` for older pages. Text is bounded; check
   `truncated` and open the Agent tab for a full reply.

### Explicit personal vocabulary

Use this only for words the user explicitly provides/selects or confirmed voice
corrections. Do not mine terminal output, clipboard contents or chat histories.
`orbie vocabulary show` reads this Host's personal vocabulary.
`orbie vocabulary apply --file collection.json` validates and atomically merges a
batch. A collection uses the following schema (all word arrays are explicit):

```json
{
  "sourceID": "explicit-selection-unique-id",
  "kind": "explicitCollection",
  "projectDirectory": "/absolute/project",
  "words": [
    {"term": "Orbie", "originalTerms": ["Orbie", "欧比"], "aliases": ["欧比"]}
  ]
}
```

Omit `projectDirectory` for global words. Other kinds are `confirmedCorrection`
and `acceptanceTest`; synthetic inputs must retain the latter provenance. The
Host preserves original spellings and sources, deduplicates canonical spellings
case-insensitively within a project, and rejects conflicting aliases. Keep the
source ID when repeating the same collection: it must not create duplicate
sources. Limits: 32 KB / 64 proposed words per batch, 64 characters per spelling,
8 aliases per word, 512 stored words and 512 KiB for the file. Host persistence is
`~/.ctrlx/agents/main/vocabulary.json`; do not bypass validation by writing it.

For delegated collection, use the **built-in Vocabulary Orbiter**, not a generic
Agent with a newly invented brief. Direct, already confirmed additions can still
use `vocabulary apply` without starting an Agent.

1. Read `orbie vocabulary preset` for the bundled role and its input contract.
2. Write an input JSON file with `sourceID`, optional `kind` (defaults to
   `explicitCollection`), optional absolute `projectDirectory`, `terms` (1–64
   explicit spellings), and optional `aliases` (an object of original spelling to
   user-confirmed canonical spelling). Every alias key must occur in `terms`;
   alias chains/cycles and unconfirmed inferred mappings are not accepted.
   Example: `{"sourceID":"selection-1","terms":["Orbie","欧比"],"aliases":{"欧比":"Orbie"}}`.
3. Call `orbie vocabulary collect --request-id UUID --message-id UUID
   --plugin-id ENGINE [--provider-id PROVIDER] --file input.json`.
   The Host creates a fresh `Vocabulary Orbiter` in its private materials folder,
   writes fixed `AGENTS.md`/`CLAUDE.md` plus `INPUT.json`, and submits the fixed
   initial message through the ordinary tracked writer. `presetID` is `vocabulary`.
   The caller cannot replace the title, workspace, instructions or initial text.
4. Keep both UUIDs and the unchanged input. If `message` is null, creation is
   recorded but the Agent is not ready: inspect `agents show ID`, then repeat the
   same collect request when ready. If a response is lost, inspect the original
   receipt/history before retrying. A recorded failed/uncertain message is not
   permission to resubmit terminal bytes. Do not allocate replacement UUIDs blindly.
5. Wait for a verified `succeeded` receipt for the initial task or its linked
   automatic recovery retry, then call `orbie vocabulary apply-result ID
   --message-id UUID` with the **original task message UUID**. Recovery does not
   change that task ID or rewrite its initial failed receipt. The Host verifies
   the retry association, reads the fixed regular `COLLECTION.json` and requires
   a nonempty `RESULT.md`. It rejects
   changed source/kind/scope, invented terms or aliases, missing original spellings,
   symlinks and oversized results before updating the personal vocabulary.
   Applying the same result again is safe. Ordinary Orbiters cannot use this path.

The built-in worker only prepares the proposal and report; the Host performs the
validated update. Start a fresh preset instance for a new collection. Creation,
submission or the worker's report alone is not proof of application.
Use `orbie vocabulary snapshot
[--directory /absolute/project]` to inspect the bounded terms and alias hints
used by the same reader as voice input. The next recording reads the file once;
live recognition, accurate recognition and correction keep that snapshot even
if collection finishes during recording. Aliases are correction hints requiring
matching sound and meaning, never unconditional replacements. This Host's file
is not synchronized to iOS or another Mac. Automatic collection and scheduling
remain out of scope.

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
  Add `--task 'initial task'` or `--task-file /absolute/task.txt` to override
  this run's initial text (without attachments), and `--bindings /absolute/roles.json`
  to rebind roles for this run without changing the saved definition. Bindings
  are a JSON object keyed by role UUID; each value contains `hostID`, `windowID`
  and `paneID` UUIDs from a current Host snapshot. Task files are UTF-8, at most
  128 KiB; bindings files are at most 64 KiB. Refresh role/Agent identities before
  starting. These options do not bypass occupancy or native acceptance checks.
  A retry must keep the same task and bindings as well as the request UUID.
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
