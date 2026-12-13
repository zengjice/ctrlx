# Room notes, cache and Relay checks

These commands target the Mac that owns the selected CLI socket. They do not
select a paired Host through the Viewer UI. New methods check
`system.capabilities` first and ask for a Host update when unsupported.

## Room notes

Run `ctrlx notes rooms --json` to discover persistent Room UUIDs and names,
including Rooms containing only resource tabs. Prefer the returned UUID for
subsequent operations. `--room NAME_OR_UUID` is explicit; otherwise use `--pane`
or the calling `$TMUX_PANE`. There is no active-UI fallback outside a terminal.

```sh
ctrlx notes list --room ROOM_UUID --status active --limit 20 --json
ctrlx notes show NOTE_UUID --room ROOM_UUID
ctrlx notes add --room ROOM_UUID --id NEW_NOTE_UUID --text 'Remember to check the result' --json
ctrlx notes add --room ROOM_UUID --image /absolute/screenshot.png --json
ctrlx notes update NOTE_UUID --room ROOM_UUID --revision REVISION_UUID --text-file /absolute/note.txt --json
ctrlx notes status NOTE_UUID pending --room ROOM_UUID --revision REVISION_UUID --json
ctrlx notes status NOTE_UUID done --room ROOM_UUID --revision REVISION_UUID --json
ctrlx notes status NOTE_UUID active --room ROOM_UUID --revision REVISION_UUID --json
ctrlx notes reminder NOTE_UUID 2026-12-13 --room ROOM_UUID --revision REVISION_UUID --json
ctrlx notes reminder NOTE_UUID clear --room ROOM_UUID --revision REVISION_UUID --json
ctrlx notes list --room ROOM_UUID --due --json
ctrlx notes delete NOTE_UUID --room ROOM_UUID --revision REVISION_UUID --json
```

`note` aliases `notes`. List supports `--offset` and `--status all|active|pending|done`.
It returns previews, status, image counts, `reminder_date` (YYYY-MM-DD or null),
`is_due`, current `revision` and `next_offset`;
it does not transfer image data. Show prints plain text; `--json` returns the
complete requested note, including its ordered `content`. Updates, status changes,
reminder changes and deletion require the revision just read. Refresh after a conflict; do not
blindly retry a stale edit. Reuse `--id` and unchanged content when retrying creation.

`reminder` changes only the calendar day; it preserves text, images and status.
Use the returned revision for the next write. `--due` uses the Host's local day
and excludes completed notes. Reminders change card appearance; no notification
is scheduled.

For image notes, preserve ordering and data through the exported content:

```sh
ctrlx notes export NOTE_UUID --room ROOM_UUID --output note-content.json
ctrlx notes update NOTE_UUID --room ROOM_UUID --revision REVISION_UUID --content-file /absolute/note-content.json --json
```

Text-only updates of image notes are rejected. `--content-file` takes content
JSON from export, not a whole `show --json` envelope. It is exclusive with text
and image flags. Text and content file paths, and `--image` paths, are on the
socket-owning Host; relative paths are expanded by the CLI. Export's output is
local to the CLI process. Text files must be UTF-8. PNG/JPEG inputs are bounded
to 8 MiB each; total encoded content is bounded to 16 MiB. Use `--text-file`
instead of inline text over 64 KiB. Full-note reads allow 48 MiB responses so
text, ordered content and image data fit; listing has a 512 KiB response budget.

Notes are user records, not automatically supplied task instructions. Read or
change them for the user's requested work; do not mark notes done just because
an Agent turn or Workflow step ended. These commands never paste into a terminal
or submit a task to an Agent. Confirmed Room closure removes its notes; renames
and tab changes preserve them.

## Cache and Relay

```sh
ctrlx cache info --json
ctrlx cache clean --kind files --json
ctrlx cache clean --kind network --json
ctrlx cache clean --kind all --json
ctrlx relay speed-test --json
ctrlx relay speed-test --server wss://relay.example.com --json
```

File cleanup only removes expired downloaded copies using the same lease-aware
policy as Settings. It does not remove source files or build caches. Network
cleanup clears cached responses. These are Host-wide commands and reject Room,
window and pane selectors; `--socket` still selects the app instance.

Relay defaults to the Host's configured URL and its existing, server-scoped
credentials. No credential is printed or accepted on the command line. Output
includes connection time, latency samples/average, jitter, upload/download Mbps
and measurement time. One CLI measurement runs at a time, with up to 90 seconds
for the measurement and a 110-second command deadline. The test transfers up to
8 MiB counted against metered Relay quota; do not run it as routine discovery.
