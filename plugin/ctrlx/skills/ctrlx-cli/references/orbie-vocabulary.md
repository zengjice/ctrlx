# Personal vocabulary

Read this Host's personal vocabulary with `ctrlx orbie vocabulary show`.
For every update, including one confirmed word, use the built-in Vocabulary
Orbiter. Only pass terms explicitly supplied or selected by the user and
confirmed corrections. Never mine terminals, chat history or the clipboard.
Never prepare the proposal yourself or edit the vocabulary file.

1. Read `ctrlx orbie vocabulary preset` for the bundled role and its input contract.
   Require `enabled: true`. Otherwise point to Manage Orbiters → Enable Vocabulary
   Assistant and wait for user confirmation. Never enable it yourself.
2. Prepare the dispatch input JSON (up to 32 KB) with `sourceID`, optional `kind` (defaults to
   `explicitCollection`), optional absolute `projectDirectory`, `terms` (1–64
   explicit spellings), and optional `aliases` (an object of original spelling to
   user-confirmed canonical spelling). Every alias key must occur in `terms`.
   Omit alias chains, cycles and unconfirmed guesses.
   For example, `{"sourceID":"selection-1","terms":["Orbie","欧比"],"aliases":{"欧比":"Orbie"}}`
   records a confirmed alias.
3. Call `ctrlx orbie vocabulary collect --request-id UUID --message-id UUID
   --plugin-id ENGINE [--provider-id PROVIDER] --file input.json`.
   The Host creates an isolated batch in its private materials folder,
   writes fixed `AGENTS.md`/`CLAUDE.md` plus `INPUT.json`, and submits the fixed
   initial message through the ordinary tracked writer. `presetID` is `vocabulary`.
   The caller cannot replace the title, workspace, instructions or initial text.
4. Keep both UUIDs and the unchanged input. If `message` is null, creation is
   recorded. Inspect `ctrlx orbie agents show ID` for readiness, then repeat the
   same collect request when ready. If a response is lost, inspect the original
   receipt/history before retrying. A recorded failed/uncertain message is not
   permission to resubmit terminal bytes. Do not allocate replacement UUIDs blindly.
5. Wait for a verified `succeeded` receipt for the initial task or its linked
   automatic recovery retry, then call `ctrlx orbie vocabulary apply-result ID
   --message-id UUID` with the **original task message UUID**. Recovery does not
   change that task ID or rewrite its initial failed receipt. The Host verifies
   the retry association, reads the fixed regular `COLLECTION.json` and requires
   a nonempty `RESULT.md`. It rejects
   changed source/kind/scope, invented terms or aliases, missing original spellings,
   symlinks and oversized results before updating the personal vocabulary.
   Applying the same result again is safe. Ordinary Orbiters cannot use this path.

The built-in worker prepares the proposal and report. The Host performs the
validated update. Each batch has its own receipt and shares the saved assistant’s chat. Creation,
submission or the worker's report alone is not proof of application.
Use `ctrlx orbie vocabulary snapshot
[--directory /absolute/project]` to inspect the bounded terms and alias hints
used by the same reader as voice input. The next recording reads the file once.
Live recognition, accurate recognition and correction keep that snapshot even
if collection finishes during recording. Aliases are correction hints requiring
matching sound and meaning, never unconditional replacements. This Host's file
is not synchronized to iOS or another Mac. Automatic collection and scheduling
remain out of scope.
