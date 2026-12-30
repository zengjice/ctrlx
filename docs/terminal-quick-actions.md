# Terminal quick actions

## Codex hook approval

**Trust and Refresh Hooks** is available in Codex tab context menus on Mac Host
and Mac Viewer, and in the iOS tab's More menu. It approves all pending hooks,
including other plugins and configuration sources. The Host drives Codex's native
`/hooks` → `t` interaction only from an idle empty composer and recognized panel,
then reopens the panel to verify persisted trust and returns to the conversation.
If already trusted, it refreshes this conversation through an enabled, trusted
CtrlX `UserPromptSubmit` hook: off, then back on, reopening the native panel after
each change to confirm both saved states. Disabled and other plugins' hooks are not
toggled. An interrupted refresh attempts restoration while the same process,
selection and human-input ownership remain valid; otherwise it reports the hook
to check. Recognized panels close before queued human input is released, so
Return cannot accidentally toggle a hook. Feedback distinguishes new approval,
confirmed refresh, and older Hosts' unconfirmed results. The optional refresh
request/result fields preserve approval-only behavior for older Viewers.
Host tmux 3.6a is supported: opening `/hooks` uses a private `paste-buffer -p`
and Return in one guarded queue when paste-mode metadata is unavailable. Panel
keys and composer readback accept this missing metadata while retaining process,
foreground command, pane identity, cursor, size, copy-mode and human-input checks.
An explicitly disabled paste mode remains blocked. The compatibility runs on the
Host for local, Mac Viewer and iOS actions; only the Host needs this update.
Cached Working status does not disable this repair action. When it is still
Working, each `/hooks` entry first checks the running Codex process's unique
writable rollout, verifies its conversation header and latest native turn end,
then captures the live empty composer again. Missing/ambiguous ownership,
incomplete records, a newer turn, busy footer, pending forms or drafts block input.
The check runs only on request and does not overwrite lifecycle state or add polling.
This menu change requires updating the operating Mac/iOS client as well as the
Host; an older Viewer still disables the action locally from cached Working state.
See [Codex hook approval](plugins/codex.md#approving-changed-hooks-without-leaving-the-conversation)
for input checks and compatibility limits.

## Agent Terminal and Chat presentation

Codex, Claude Code and Antigravity panes can switch between Terminal and Chat
without replacing the running process. The mode is saved per Host and workspace
pane. Both renderers stay mounted after Chat first opens, retaining scroll position,
text selection and local drafts; changing mode does not focus the Chat editor.
On iOS, changing the draft's conversation identity recreates only the native
composer, keeping the old IME composition and undo history out of the new editor.
Text bindings retain their original draft key, so delayed callbacks cannot overwrite
another conversation. Refreshing the same draft preserves its active composition.

On Mac, the single-pane mode picker sits at the trailing edge of the tab strip.
Split tmux panes retain compact individual mode headers. Agent management is
available by right-clicking the Terminal or Chat content, or a terminal tab; the same
identity-checked actions work in detached windows and Mac Viewer. Chat hides the
terminal status/shortcut bar. Its replies and composer share an 880-point maximum
width; the plain assistant reply style is scoped to Agent Chat, preserving Orbie.

On iOS, both modes retain the Notes, Files, Browser, Simulator, New Tab, Fork,
Fit and Close Tab shortcuts, subject to their existing capability and connection
checks. The tools scroll horizontally when needed; the mode picker stays pinned
on the right. Agent management also remains in More. Mac retains the shared
workbench toolbar and content context menu in both modes.

The Chat composer includes files/photos, voice, saved quick phrases, native
commands and the verified current model/effort. On Mac and iOS the model button
shows the catalog display name and confirmed effort, like Orbie; an unverified
selection displays **Model & Effort** rather than guessing a default. Files are staged as private
Host temporary files. The editor shows removable filename chips; absolute references
are added only to the submitted message. Image-only messages are supported, and
attachments survive local draft restoration and process-to-conversation migration.
Native Paste supports clipboard images and rich note image content on Mac and iOS;
regular text retains native text editing. The shared attachment budget is 512 KiB
per batch. Uploads remain bound to the original process, directory and draft. Voice and phrases also
only edit the draft. Native commands are inserted without Return into a verified
empty, idle terminal, then switch to Terminal for the user to finish. Workflow
ownership, pending sends and process/conversation changes still block unsafe
native input. Switching scope or hiding the pane cancels pending input tools.

Question and approval controls refresh independently of native history and model
loading. Claude Code and Antigravity use the shared structured response form;
request, process and conversation identity are checked on the Host when answering.
Codex questions carry their full text and options independently of the working
state. Chat renders the shared question form and submits through the verified
native question surface, including free-text answers. The Host serializes this
human action with terminal input and checks the request, process, conversation,
surface and draft before each write. Unknown layouts or existing notes require
Terminal; submissions are never replayed automatically. Hosts without question
content retain the **Answer in Terminal** entry. Resolved questions retire their
forms. Native history displays question calls and readable correlated replies
instead of the internal reply envelope. These fields extend wire version 2;
older Hosts ignore the controls-only hint and return their usual snapshot.

These additions use Agent Chat wire version 2. Older Hosts retain Terminal;
update both the Host and viewing client to use this Chat presentation. The existing
uncertain-send receipt and explicit Stop Waiting behavior is unchanged.

## Mac appearance

Settings → Appearance uses one preset for the app and terminal: **Light** pairs
the light app with Codex Light, **Dark** pairs the dark app with Anysphere Dark,
and **Solarized Light** / **Solarized Dark** pair the matching app appearance
with the existing Solarized terminal palette. **System** switches between Light
and Dark when macOS changes appearance. Font, size and sidebar highlighting
remain on the same page. Existing named terminal palettes migrate to their
matching presets; legacy Default Dark uses the previous app appearance.

## Mac tab actions

Selected tabs keep a 3-point accent underline in both light and dark appearances.
The selected tab group adds a checkmark and a thicker full-color outline, while
retaining its group color. Local, Viewer and detached workbenches share these
indicators, including each side of a split; selection does not rely on background
shading alone.

Click a collapsed tab group's title to activate the member shown there: the
currently selected member, otherwise the last selected member on that side of
the workbench. A group without a valid selection history opens its first member.
Click the group's down arrow to show its tab list without changing the selected
tab. Double-clicking the title no longer opens the list. VoiceOver's **Show Tabs**
action also opens the list. This applies to automatic and manual groups on Host, Mac
Viewer and detached workbenches; the iOS expansion gesture stays unchanged.

The workbench toolbar follows the iOS tab toolbar: choose existing Files,
Browser or Simulator tabs, create tabs from **+**, Fork, fit the terminal, and
close the selected tab. These actions follow the focused side of a split and
also work in detached workbenches. **Close Tab** uses the existing tab close
confirmation, rather than closing the whole session.

Terminal content right-click contains Agent management, copying terminal text,
adding photos and fitting the viewport. Chat content right-click contains selected
text copying and the same Agent management actions; the composer retains its editing menu.
Resource navigation stays in the workbench toolbar. **Fit Screen** resizes the
right-clicked terminal window to its current Mac split/scene viewport, including
in a detached workbench or Mac Viewer. It affects the Host and other Viewers, and
is disabled when the remote Host does not support terminal Fit.

Fullscreen Codex owns transcript scrolling on Mac Host and Mac Viewer. Vertical
wheel gestures send SGR wheel events even when the mirrored alternate buffer has
no mouse-mode flags yet; they never fall back to composer-history arrow keys.
Without mouse-mode flags, horizontal-dominant gestures still pan locally,
including with Option.
Shift bypass and disabled mouse reporting scroll only the local buffer without
sending input. Inline Codex and other terminal applications keep their existing
scroll routing. This behavior requires updating the Mac display client.

Creation choices live in the toolbar and tab strip's **+** picker.
Terminal tab titles expose the same Agent management menu as the content
right-click menu; it remains available in Terminal and Chat. Double-click
rename, split buttons and dragging into another window remain.
Opening Git from **+** places it at position 0, including an already open Git
tab. Selecting its existing tab title preserves a later user drag. New human
Files tabs form a block after Git, with a newly opened tab after the existing
ones. This also repairs old layouts with human Files scattered after terminals,
while preserving the Files' relative order and explicit groups. Their shared
order is saved on the Host before the open response, so a shared layout cannot
move them back to the end.
Opening one does not change the placement of Agent-owned Files groups.
Subsequent user dragging and saved ordering remain available.

The main Mac toolbar's **Needs Attention** button sits after account quotas and
combines this Mac with paired Hosts. It shares iOS's pending-item filtering:
questions use a question mark, other attention uses a bell, and the badge counts
pending entries. One connected, resolvable item opens directly; otherwise a list
separates **Waiting for You** from unread **Completed** items. Workflow issues
open their run; Agent entries use the existing identity-checked navigation.

Agent Tab titles use the same orange question mark for pending questions and bell
for other unread attention. Mac group headers aggregate their member terminals,
so hidden tabs keep their badge; a question takes priority over a completion.
The iOS current terminal title also shows its window's attention beside the name.
Reading a completed terminal clears its bell through the existing acknowledgement
flow; viewing a pending question does not dismiss the question.

In the iOS swipe-up Tabs list, selected checkmarks align with group counts. A
manual group's trailing **×** ungroups it, while a tab's **×** closes that tab
through the existing close/confirmation flow. Automatic Agent resource groups
retain their source ownership and have no Ungroup action. Selection/expansion
and the trailing action have separate touch targets of at least 44 points.

## iOS terminal More menu

Agent actions start with **Exit and Resume**, then **Log Out and Log In**.
The final actions are **Copy Terminal Text**, **Trust and Refresh Hooks** (Codex),
then **Close Tab**. Chat retains its existing text-copy controls. Items keep
their existing visibility and availability rules. Logout uses the Host's existing
logout-and-resume flow and requires its advertised support; custom API Providers
show the Host's "Do not log out" message and keep the Agent running.
**Log Out and Log In** is red and opens a confirmation alert
after the action list closes. It runs only after confirmation; Cancel does nothing.
Its alert has a separate presenter so Close Tab/Session, error and Hook Approval
alerts remain available on the same workbench.

The terminal toolbar's **More** button opens a scrollable action list. Secondary
choices such as **Fork** open from their list rows. The list refreshes when
action targets, labels, availability or selection change. It closes before
opening the next form or running the chosen action, and closes if its source
terminal goes away. Yolo actions, Copy Terminal Text and Session Info use the
pane selected by the user. Closing a tab asks for a fresh confirmation if its
scope changes between tab and session. Agent completions remain unread until
the live terminal is visible again, including while its text snapshot or the
Log Out and Log In confirmation is open.
Restart request IDs are created when an action is chosen.

On iOS, tap the page title to open Tabs, or double-tap a terminal/Agent title to
rename that tab. The shortcut row includes **Close Tab** (`×`), using the same
Host close checks and confirmation. **Rename Tab** and the **New Tab**
submenu are omitted from More; creation remains in the shortcut row's `＋` menu.

## Mac terminal content menu

Right-click the content of an Agent or Terminal tab for the same tab actions
as right-clicking its title, including **Fork**, **Rename Tab**, and **Open Files**.
Agent context menus end with **Close Tab**. **Trust and Refresh Hooks** appears
immediately before it when available, with **Copy Terminal Text** before that in
terminal content menus. This ordering applies to Mac Host, Viewer and detached
workbenches. The tab-strip and toolbar close buttons remain available.

The content menu also offers **New Agent…**,
**New Terminal**, **New Files**, **New Browser**, **New iOS Simulator**, and
**Open Git**, followed by **Add Photos…** and **Fit Terminal**. Creation uses the same actions and
Host capabilities as the tab strip's **＋** picker; Open Git remains local-only.
This works in the main workbench, split panes and detached workbenches on Mac
Host and Viewer. The clicked pane supplies the Host, session and current directory,
even when another pane has keyboard focus. New tabs follow the existing picker’s
placement and selection rules. Fit targets the clicked terminal's tmux window.
Open Git retains the explicitly chosen directory for rendering, changed-file
counts and background refresh; another pane's directory cannot retarget it.
In **Add Photos…**, click a thumbnail to zoom in and use its checkmark to select it.
**Add** inserts the selected photos into the clicked terminal's input. You can
cancel while CtrlX prepares the images. Once it starts sending, the picker
stays open until CtrlX receives a result or times out.

Opening the native menu preserves text selection and sends no terminal input.
Hold **Option** while right-clicking to bypass it and pass the click to a terminal
application with mouse reporting enabled. The native prompt editor retains its
own editing menu. A disconnected or replaced source cannot run stale menu actions.

## Mac keyboard shortcuts

**Settings → Keyboard Shortcuts** lists the application shortcuts in one place.
Click a binding to record a replacement, clear it to disable it, or restore its
default. Changes are device-local, persist across relaunch, and apply immediately
to menus, Host/Viewer browsers and detached workspaces. Application bindings require
Command. Conflicting CtrlX bindings and standard macOS editing/window shortcuts
are rejected without replacing the old binding. Orbie's existing optional global
shortcut is configured on this page and retains its previous saved value.
Updated defaults apply directly to actions without an override. Saved custom or
disabled bindings are retained. If a new default conflicts with a saved custom
binding or the Orbie global shortcut, the custom binding wins and that default
stays unassigned until the user chooses another key.

The File, Edit, View and Window menus show the current shortcuts. New-session,
new-terminal, session-search and voice buttons also show them in their help text.
Commands target the active workbench
window. Tab navigation, new terminals and close-tab follow the last focused side
of its split; voice input follows the focused native terminal endpoint.
New terminal tabs use the selected Files directory on the focused side, then the
source terminal's current directory. Local workspaces fall back to the retained
Git directory, then the home directory, without taking the other side's Files path.

| Default shortcut | Action |
|---|---|
| Command-Shift-N | Open the local New Room picker |
| Command-Shift-T | Open the current Room's New Tab picker (Agent, Terminal, Files, Browser, iOS Simulator, and local Open Git) |
| Command-T | Create a shell below the focused terminal pane in the same tab; bottom : top starts at 1:5 |
| Command-F | Fork in place with source settings; show source left and Fork right at 1:1 |
| Command-N | Create a note for the current Room, ready to paste |
| Command-J | Show / hide the current Room's note cards; in the editor, save and return to the list |
| Command-P | Search local and paired-Host sessions, then switch with Return |
| Command-R | Reload the Browser in the focused split; otherwise refresh sessions |
| Command-L | Focus and select the active Browser's address |
| Command-[ / ] | Go back / forward in the active Browser |
| Command-1…9 | Select any tab by its visible order within the focused split |
| Command-Option-Left / Right | Select the previous / next tab within that split |
| Command-Option-Up / Down | Select the previous / next session in sidebar order |
| Command-W | Close the focused tab; the final terminal tab asks to close its session |
| Command-Shift-M | Start / stop voice input; stop inserts without submitting |
| Command-Shift-F | Find in Files |
| Command-/ | Toggle the status bar |
| Command-Option-P | Show Sessions from the menu bar menu |
| Command-+ / - / 0 | Increase / decrease / reset terminal font size |

Tab shortcuts include terminals, Git, Files and Browser tabs, follow drag-reordered
positions, and wrap within the focused split. Command-Shift-[ / ] is no longer
bound. Navigation keeps Command-Option; file search and voice use Command-Shift.
Terminal arrows remain navigation keys in both normal and application-cursor
mode, including after Exit and Resume; they do not become literal A/B/C/D text.
Command-Shift-T opens the same **＋** picker from Terminal, Chat and resource tabs,
including remote Rooms and detached workbenches. It initially selects New Agent;
use Up/Down and Return to choose, or Escape to cancel and return to the previous
focus. Opening the picker creates nothing and sends no terminal input. Creation
retains the existing Host capabilities and tab-placement rules. The File menu and
**＋** help show its configured binding; it is unavailable without a selected Room.
The **＋** stays fixed at the leading edge while tabs scroll horizontally, in both
single-column and split workbenches, so the picker always has a visible anchor.
Command-T inherits the focused terminal's directory and focuses the new bottom
pane. It requires a visible terminal; remote Hosts must advertise split sizing.
Rich-text and control-sequence copy remain menu actions without default shortcuts.
The standard macOS copy/paste, Settings, Quit and window-management shortcuts,
plus Return/Escape inside dialogs, retain their normal behavior.

### Room notes

The **Notes** button sits immediately before **Files** in the Mac and iOS Agent
toolbars and opens the Room's card list directly. Choose **New Note** from the
toolbar's **+** menu to open the editor. Both reuse the Mac note shortcuts'
editor/card list, including split and detached workbenches.
The Host stores one collection per persistent Room ID. Mac Host, Mac Viewer and
iOS share that collection over the existing encrypted command connection; note
contents are not automatically sent to the Agent. Renaming the Room or switching tabs keeps
the same collection. Older Hosts show an update-required message without receiving
unsupported commands. Open lists refresh when the Host announces a note revision.
Closing a terminal tab keeps the Room's notes while another terminal or Host resource remains.
A confirmed Room closure removes its notes. A remote disconnect keeps saved notes on the Host. A draft that cannot be saved
stays open with its error; retry after reconnecting. Concurrent changes to the same
note are reported rather than overwriting another device's edit. Cleanup waits for
a Host snapshot that confirms a complete catalog.

Existing pane-scoped notes migrate automatically when their persistent pane identities
can be resolved to a Room. Notes from multiple tabs merge by update time, retaining
each note's ID, text and timestamps. Pending collections remain in the archive until
their Host and Room can be identified; repeated discovery does not import them again.
Existing Mac Viewer-local Room notes transfer when that Room's notes are first
opened. IDs and timestamps are retained, retries are deduplicated (including after
a transferred note was deleted), and local copies are removed only after Host
confirmation. Unreadable archives are preserved.

Remote collection reads and legacy imports use 256 KiB data chunks; successful
writes return only an acknowledgement. Concurrent edits invalidate an unfinished
read so it can refresh from one consistent revision. Notes and clipboard contents
are excluded from command diagnostics. A Viewer write over the 512 KiB encoded
request budget is rejected before sending or saving; its draft stays open for
shortening or editing on the Host. Existing large notes remain readable and can
migrate in chunks without truncation.

Updated Hosts advertise incremental notes synchronization. The Viewer sends hashes
of its cached note bodies and receives a complete ordered catalog with only changed
bodies included; status changes do not transfer image data again. Image edits use
content-checked patches that reference unchanged images within the same note, while
new images still use bounded chunks. Concurrent text edits are rejected and retries
remain idempotent. Read tokens are scoped to the requesting Viewer and Room, and
any mutation invalidates unfinished reads. Older Hosts retain the full-read/write
path without requiring an archive migration. Serialization and image thumbnail
generation run outside the UI actor; card thumbnails are reused until their image
changes. Write receipts also suppress duplicate refreshes from delayed broadcasts.

Hosts also advertise on-demand note reads. The list first downloads only text
previews, timestamps, status and content identifiers; visible cards fetch bounded
JPEG previews independently. Opening or copying a note downloads only that note's
original content, with up to four version-checked pages in flight. A bounded,
connection-local memory cache reuses original bodies and previews across panel
opens. Status-only edits keep the body cache; changed content invalidates it, and
disconnecting or changing Hosts clears it. Original PNG/JPEG data is never replaced
by a thumbnail. Old Hosts retain the existing full-collection read protocol.
Their downloaded responses also seed bounded small previews for the first pages
of both Active (including Pending Acceptance) and Done, so filtering the card list
can reuse images whose original bodies no longer fit in the cache.

A new note opens with the editor focused. Paste text or an image at the caret,
including between existing text, and use **Save & Close**. Mac and iOS share the
same inline content. Image-only notes also save; selecting an image allows normal
Copy, Cut and Delete, and undo restores removed content. Copying a whole note or
an editor selection preserves its inline image data, not just its text summary.
Pasting into a Workflow task imports every copied image as a real attachment and
inserts the readable note text at the caret. Pasting into an Agent terminal writes
images on that terminal's Host and inserts their paths with the surrounding text
in order; Viewer uploads use the existing bounded image transport. The paste
shares the keyboard FIFO so later typing or Send cannot overtake its images.
iOS keeps the existing image-upload confirmation preference for rich note paste.
The card list previews the first image. PNG/JPEG bytes are retained; other clipboard image formats are
converted to PNG. Each image is limited to 8 MiB and the encoded note to 16 MiB;
size or connection errors retain the draft. Image writes use the same bounded
chunk transport as reads, with one atomic save after the final chunk. Older Hosts
require an update to accept images. Older Viewers can read text summaries but
cannot overwrite image notes. Image archives use a version older Hosts refuse
to rewrite, preserving their contents after a downgrade.

The Mac and iOS editors also offer **Add Images → Photo Library… / Choose image files…**,
reusing the shared photo picker and image-file preparation, including format conversion
and transfer-size optimization. Selected images are appended to the current draft in
selection order and saved through the existing Host-backed note transfer. Preparing a
batch shows progress and can be cancelled. A failed or cancelled batch leaves the
original draft intact; saving and switching notes wait until the import finishes or
is cancelled. Existing per-image and note-size limits still apply.

The editor's Copy and **Save & Close** actions are matching icon-only buttons:
two documents for Copy and a downward arrow into a tray for saving and closing.
They retain accessible labels and Mac tooltips.
New and saved notes share the same toolbar order: Add Images, Status, Copy,
Delete, then Save & Close. Copy works on an unsaved draft; Delete becomes
available after its first save. On Mac, drag the note window by its title or
the empty part of its header. It stays above its owning workbench window and
keeps its position when switching between the list and editor or reopening it
for the same Room.
After the editor successfully copies a note, a **Copied** bubble appears above
the Copy button and its icon briefly changes to a checkmark on Mac and iOS.
The feedback clears after two seconds; another click restarts that interval.
It does not intercept editing or other controls, and a failed copy shows the
existing error without success feedback.
Use **Save & Close** to finish;
on Mac, **Escape** and **Command-Return** also save and close. **Command-S** saves
without closing. **Command-N** saves the current draft before opening the next
blank note, and **Command-J** saves and returns to the list with that note
selected. A list's **Command-C** copies the selected note, including its images.
**Command-J** on the list hides it and returns focus to the original content.
Reopening the same Room reuses its panel, filter, page and selected card; switching
Rooms saves and releases the old panel. On iOS, pulling the
sheet down uses the same save-and-close flow, including image notes. A failed save
keeps the editor and its draft open for retry. An empty draft is skipped.
Closing only the notes panel preserves saved notes. The list fans out colored
cards, with a short opening animation that respects Reduce Motion.
The editor uses the selected card's colored paper and accent stripe; new notes
start with the leading card's pink. Both surfaces adapt to light and dark mode.
Long note text and inline images scroll inside the editor's available viewport;
the title, reminder and save controls remain outside it. On iOS, content scrolling
takes priority within the notes sheet, and the viewport shrinks with the keyboard
instead of growing with the note. The sheet's header/drag indicator still offers
the existing save-and-close dismissal.

On Mac and iOS, click **Remind on** in an editor without a date to add today;
there is no separate Add date button. Use the native date picker to choose
another day, or the clear button to remove it and restore the **Remind on** button.
The date saves with the normal save/close shortcuts. It is a calendar day rather
than a timestamp, so its displayed day stays the same across time zones.
On that local day, active and pending-acceptance cards use distinct red paper,
a red border and a **Due** date label. They stay highlighted when overdue; Done
cards are not highlighted, and restoring one makes its date apply again. Visible
cards recheck the day every minute. There are no system, push or in-app reminder
notifications. Changing only the date preserves the body, images and status;
concurrent date edits are rejected and a failed save keeps the draft for retry.
Hosts advertise date support separately. Older Hosts keep the date control
disabled and receive no unsupported date writes/imports. Archives containing
dates use version 6 so older Hosts refuse to overwrite metadata they cannot read.

Use Left/Right to choose a card and Return to open it, or click it. Existing text
starts selected for Command-C. On iOS, swipe left in the card area to select the
next card or right for the previous card. Each swipe advances one card and crosses
page boundaries automatically; the first and last cards stop at the list ends.
Tapping still opens a note, and long presses keep their context menu. Vertical
drags remain available for the sheet's dismissal gesture.
On Mac, hover selection follows the fan's stable
card centers, so a raised neighboring card cannot block the center card.
Status-button hit areas keep priority, so moving onto a card's corner control
keeps that card selected even when the paper overlaps another card.
Notes advance from **Active** to **Pending Acceptance** to **Done**. The gray
lower-right button shows a hollow circle, clock, or filled checkmark for the
current state. The first click keeps the note in the active list with a
**Pending Acceptance** label and gray paper (red while its reminder is due); the second moves it to Done. The editor and card
context menu offer the same next-state action alongside Copy.
New notes show the same **Active** status button in the shared editor toolbar.
It is disabled for an empty draft. Clicking it saves the new note and advances to
**Pending Acceptance** (or **Done** on an older Host supporting only completion).
Saving normally keeps the default **Active** status. A failed save or status change
keeps the draft available for retry without creating a second note.
If another device deletes an open note, its status becomes **Unavailable** and
cannot be changed; the editor keeps its draft available to copy.
Changing status saves any editor changes first. Done moves the note out of the active list;
it never deletes text or images. **Delete Note** in the editor and **Delete** in
the card context menu permanently remove a saved note, including its images,
from every device after confirmation. Cancel keeps the note; a failed deletion
keeps the editor draft. Permanent deletion is available in every status and is
separate from the status button. The trash-style **Done Notes** button at the lower-right
of the list shows the completed count and opens the retained notes, even when no
active notes remain. Open a completed note to read/edit it, or choose **Restore**
to return it to Active. Status is stored on the Host and shared across Mac and
iOS, including image notes. Existing active/done notes keep their state. An
archive containing pending-acceptance notes uses version 5 so older Hosts cannot
rewrite and lose the new state. Older Hosts retain their supported Done/Restore
buttons; pending acceptance requires an updated Host and is never sent without
its advertised capability. Pending local notes are retained if an older Host
cannot import them.
Large collections use pages to keep every card reachable. Command-W closes the
notes panel before closing the underlying tab.

Mac terminal and Git content areas also support two-finger trackpad swipes: move
fingers left for the previous (left-hand) tab and right for the next (right-hand)
tab, regardless of the macOS natural-scrolling preference. Each completed
horizontal gesture switches at most one tab, using the same navigation groups and
boundary behavior as Command-Option-Left / Right.
In a split, it targets the side where the gesture began, provided that side
supports tab switching. Browser, Files and Simulator content areas keep
horizontal gestures for their embedded content and do not switch workspace tabs.
Local, remote Viewer and detached workspaces share this behavior. Vertical
scrolling and the tab strip's own overflow scrolling remain unchanged. Hold
Option while scrolling to use the content's existing horizontal scrolling
instead. Short or cancelled swipes and momentum do not switch tabs.
The entire terminal status bar is excluded using its actual layout bounds,
including Commands, Quick Phrases, voice, model/effort buttons and session details.
Horizontal scrolling there scrolls the model strip; its customization button stays
fixed at the trailing edge. This also applies to each split and detached window.

Closing the selected terminal tab on Mac or iOS selects the first remaining
terminal tab in that strip, ahead of any interleaved Files or browser tabs.
On iOS, selection and input follow pane/window identities across tmux renumbering
and either ordering of the close reply and state push. Background tab closes
preserve the selection; split panes and detached workbenches keep their own
eligible tabs. Closing the final terminal asks to close the session when no
independent resource remains. The Host checks the requested scope when closing
the tab. If closing only the tab would now end the session, the session stays
open and iOS refreshes it for a new confirmation. If another terminal or
independent resource appears after a session close was confirmed, the Host also
requires a new confirmation. Closing a terminal tab requires an updated Host.
Running-process warnings remain in the same dialog.

The iOS recovery cache distinguishes a previously observed window disappearing
within the same Host/tmux incarnation from a pending window after restart. A live
close saves the first surviving tab instead of waiting indefinitely for the closed
window. Session disappearance within that same incarnation returns to the session
list; reconnect/restoration gaps retain their saved navigation.

Mac workbench titlebars use a compact, non-interactive session title and native
flexible toolbar space. Double-clicking the empty area follows the same macOS
window action as the area beside the traffic lights, including the system's
minimize or do-nothing preference. Main and detached windows share this layout;
toolbar controls and terminal content keep their own click handling.

Session search follows the sidebar order and matches session names, displayed
titles and Host names. Up/Down choose a result, Return switches, and Escape
cancels. Offline Hosts are shown but cannot be selected. The main workspace owns
session creation/switching; detached workspaces retain their session ownership.
Command-Shift-N opens the existing local Room picker in a dialog, including when
the sidebar is collapsed. Escape or Command-W closes either session picker
without closing a terminal underneath it.
Voice input is available with a visible status bar and a usable terminal target.
Command-backtick is left to macOS window switching. Standard copy/paste and
Command-comma settings remain, and no application-wide Control or Escape handler
intercepts ordinary terminal input. Escape remains local to open panels.

Command-C copies the terminal's local selection first. In a recognized Codex
pane with no local selection, it forwards Command-C unchanged as CSI-u so Codex
can copy its own composer/transcript selection through the existing clipboard
path. This applies to local and remote Mac terminals, only in the focused pane;
it never substitutes Control-C or forwards copy to an ordinary shell.
Antigravity mouse drags and double/triple clicks also establish a local text
selection, including inside its prompt box. Command-C copies that selection;
CtrlX's automatic copying on release follows its copy-on-select setting. Native
mouse events still reach Antigravity. A plain click keeps its normal cursor/menu
behavior and does not copy.
Terminal copy/paste handles plain Command-C and Command-V. Combinations with
additional Control, Option or Shift modifiers continue to application shortcuts,
including custom bindings such as Command-Option-V.

## Status bar

Mac Host and Viewer status bars also show model and reasoning-effort shortcuts
for the tab's **locally focused pane**, scoped by Host and the current native
window's focus router. Without a visible, mounted focus target belonging to this
tab, the strip uses the tab's active pane. It never borrows another tab or Host's
focus, or searches sibling panes for an Agent when the selected pane is a shell.
Main, detached and split workspaces use the same horizontally scrolling,
fixed-height strip. Switching the target recreates the strip's transient state,
so an old pane's async result cannot replace the new pane's model list or error.
Without Provider defaults, every discovered model and the selected model's
supported efforts is initially visible, except for custom Codex Providers as
described below. The current choice has a tinted background and checkmark.
Model and effort buttons use the same regular bordered controls, callout font and
minimum label height as Commands and Quick Phrases; the selected choice keeps its accent color.
Right-click a button to hide it, or open the adjacent customization popover to
change several checkboxes without reopening it. Changes apply immediately; Done,
Escape or clicking outside closes the popover. It scrolls vertically when needed.
The current choices are labelled Current and cannot be hidden. Display settings
remain editable while the Agent is working. These display preferences are
shared per persistent window: the Host saves the authoritative configuration and
pushes edits to connected Mac Viewers through existing session-state updates.
The last edit accepted by the Host wins; revisions prevent delayed replies from
rolling back a newer configuration. No extra polling is added.
With workspace recovery enabled, the Host saves hidden IDs, creation-time defaults
and revision in its presentation snapshot. Recovery maps persistent window IDs to
the current tmux server without overwriting edits to already restored tabs.
The in-memory preference key is Host/window, without a tmux server generation.
Model display entries include runtime and conversation; changing either retires
the previous entry, and asynchronous discovery rechecks the captured Agent.
On upgrade, the Host's saved configuration is authoritative; existing Viewer-local
settings are not uploaded automatically. A Viewer connected to an older Host
continues to save its own configuration locally, scoped to pairing and Host identity.
Successful refresh prunes closed tabs without publishing an observation
change when no entries were removed. The current choice always remains visible.

**Provider defaults:** Settings → Agents → Codex/Claude Code → Providers has a
Model Shortcuts button for the current CLI configuration, official login and each
custom Provider. It reads the native CLI's model catalog without opening a
conversation. Checkboxes persist hidden model/effort IDs on the Host; newly
discovered IDs remain visible. The setting affects the shortcut strip's display,
not the Agent's launch model or reasoning effort.
New Agent tabs and the first Agent tab in a new session copy the actual selected
Provider's defaults once. An omitted Provider uses the Host's configured default;
when that also follows the CLI, it uses the current CLI configuration's defaults.
Custom Codex Providers without saved button preferences initially hide None and
show the other effort buttons. The verified current effort always remains visible,
including None when active. The custom catalog lists all generic effort levels
without confirming endpoint support; Model Shortcuts can explicitly enable None.
Official login and current CLI configuration keep their existing defaults, and an
explicitly saved selection (including all buttons) takes precedence.
Later Provider edits affect future tabs only. Each tab keeps its own creation
snapshot for Restore Defaults.
Fork tabs that keep the source Provider also copy the source tab's model
shortcut preferences. Selecting a different Provider copies its defaults once.
The explicit Current CLI configuration choice uses the CLI configuration's
defaults. Resume keeps the tab's existing display behavior.
Workspace recovery restores the saved tab settings rather than reading today's
Provider defaults. Older snapshots without display settings retain the existing
all-buttons behavior; recovery does not change the Agent's active model or effort.
The Host applies defaults locally and includes an optional, stable-pane-scoped
snapshot in the creation response for compatibility with older Mac Viewers. New
Viewers use the shared Host preferences; older clients retain their local behavior.
Restore Defaults never changes the Agent's model.

The optional `AgentModelProviding` plugin capability owns discovery, native input
and confirmation. Codex CLI compatibility is checked by querying and decoding
its `debug models` catalog, rather than requiring an exact CLI release number.
Unknown discovery-CLI identity, failed discovery and incompatible catalogs report distinct
reasons; discovery errors include the metadata helper's version. Isolated native
checks cover catalog discovery and session-only model/effort switching in Codex CLI
0.164.0, 0.165.0 and 0.173.0. Claude Code's native adapter was verified on 2.1.310;
other versions must provide compatible metadata and recognized native picker,
effort and session-only confirmation controls rather than match that exact version.
Codex reads `debug models` with the running process's configuration;
Claude performs a metadata-only SDK initialize handshake with no prompt, tools,
hooks or persisted conversation. Claude preserves both `--flag value` and
`--flag=value` forms of model, effort and setting-source selectors, including
an empty setting-source value. Both use the exact target process environment
and directory; secrets stay on the Host. A Codex `--profile` launch currently
requires native `/model` instead. If a CLI update removes the executable of a
still-running Agent, model discovery reads the original startup information from
the kernel. It uses an available original launch path or the same CLI found in
that process's PATH, with the original configuration selectors, environment and directory.
The metadata helper's executable/version are separate from the running invocation;
its version is never assigned to the old process. Process-instance checks remain
in force before and after discovery. Failed refreshes retain a valid catalog
for the same process with a nonblocking warning, cleared by a successful refresh.
A failed or empty version probe is not cached as an unsupported runtime. Ordinary
reads retry it, so an existing tab can recover after a CLI update without restarting
the Agent or requiring an explicit catalog refresh. Successful version probes remain
cached until the executable's file metadata changes.
A missing/incompatible helper recommends native `/model` without requiring a
conversation restart. Recovery launch recording retains its separate executable checks.
Claude sessions with a forced
`CLAUDE_CODE_EFFORT_LEVEL` or custom `--settings` also use their native controls. Unsupported interfaces
show a reason rather than inventing a model list.

Visible strips refresh current state every three seconds; **Refresh Models**
reloads the capability catalog. Host and Viewer reads for the same pane share
in-flight work, and ordinary polling reuses the short-lived process snapshot.
Switching tabs displays the cached buttons immediately and waits at least 300 ms
before reading, so tabs passed through briefly do not start discovery. A successful
client read remains fresh for three seconds; returning to that pane waits only
the remaining interval, without extending freshness. Occluded and minimized native
windows pause polling; visible split columns keep polling regardless of keyboard
focus. System process-tree parsing runs on the concurrent executor rather than
the main actor.
Catalogs (including unsupported-runtime reasons) are cached per running Agent;
a later terminal-read failure does not discard a discovered catalog. Actual
model changes still require fresh process detection and all input checks.
The client retains the last confirmed buttons during refresh and transient errors,
including when returning to a tab. Ordinary polls update only changed display
state, without disabling buttons or showing progress. Initial discovery and manual
catalog refresh still show progress. A click during an ordinary poll waits for the
Host's read to finish, then performs fresh write validation; cached display data
never bypasses process, pane, input or expected-selection checks. Cached readiness
and earlier read errors do not disable known choices: clicking rechecks the live
Host state, shows **Switching…** immediately, and disables further switches until
the request finishes. A rejected or failed switch opens **Model Change Failed**
with the reason; the user can retry after resolving it. Background refreshes do
not open or dismiss this alert. Read failures show their reason in the
strip/popover and retry after 15 seconds; manual refresh remains available.
Switch requests are not retried after a timeout or ambiguous result. Codex has
one narrow exception: a new native `Model '…' is unavailable` rejection for the
requested model can mean its running TUI still holds an older catalog than
`debug models`. The Host opens `/model` and waits up to five seconds for the
requested model's row to appear in the native picker. Only then does it dismiss
the picker and retry the session-only command once, with the same identity and
input checks. Old transcript errors, an unrecognized menu, a missing target,
human input or a second rejection stop the attempt. This does not restart Codex
or save a global model default. A replacement pane or plugin
cannot inherit another target's confirmed state. Debug Mode logs identification,
catalog, terminal and Viewer
response durations/errors under `com.jicezeng.ctrlx.agent-models`, without process
environments or terminal contents. Last-turn telemetry is never treated as current
selection. Codex shortcuts require a readable model and effort in its native
status line. If a custom status line hides them, the Host rejects switching
with an explanation before sending any command. Restore the
status fields or use native `/model`. Claude can establish an unknown selection
through its native picker. Native manual changes are reflected when their
current state is visible.

`python3 scripts/tests/run_codex_model_refresh.py` exercises this stale-catalog
case against the installed Codex in a private tmux server and temporary home,
using a loopback model catalog without user credentials or conversation prompts.
It runs the production adapter and checks the single retry, unchanged process,
native status readback and unchanged global configuration.

Model and effort shortcuts also work with tmux 3.6a on the Host. When the server
cannot expose `bracket_paste_flag`, the Host verifies the native empty composer
and submits the validated single-line `/model` command with `paste-buffer -p`,
letting tmux add paste delimiters according to the terminal's actual mode. The
private buffer is consumed and deleted; paste and Return share a guarded command
queue. Foreground command, cursor, size, copy mode, pane/process identity and
human-input checks still apply. Servers that expose an explicitly disabled paste
mode remain blocked; tmux 3.7+ retains the single-write submission. This fallback
also applies to user-requested hook approval, including Mac/iOS Viewer
requests executed on the Host. Automatic workflows retain their explicit
input-mode requirement. Only the Host needs the compatibility fix;
updating a Viewer alone does not change the Host's behavior.

Only an idle Agent with an empty native composer can accept a switch. Questions,
approvals, drafts and external editors prevent it. The Host checks stable pane
and process identity, uses the same input queue as human typing, and abandons a
sequence when human input intervenes. It never clears a draft, interrupts a task,
or queues a model change for later. Codex uses session-only `/model ...
--reasoning=...`; Claude selects in the native picker with **s**, not Enter, so it
does not save a global default. Supported effort is retained when changing
models; otherwise the target model's default applies. A successful response
requires native readback. On failure, inspect the terminal before retrying.
Viewer requests use the `supportsAgentModelControls` capability and existing
encrypted command channel; old Hosts reject the feature, and Relay is unchanged.

macOS offers **Commands** (`/`) and **Quick Phrases** as labeled, bordered buttons
on the left side of the terminal's bottom status bar, for both local and Viewer
windows. Commands, Quick Phrases and the wider voice input button share a
32-point height including native padding, with their icons centered vertically;
session details and telemetry sit on the right. In narrow splits, labels collapse
to icons with the same height and accessible names, leaving room for the voice
input button without widening the terminal; details fall back to
the session/window identifier, then hide together with their spacing if the
identifier cannot fit. Local and Viewer windows use the same complete status-bar
component. The status bar keeps the same height across widths
and focus changes. They follow Settings → General →
Show status bar. Both open button-grid popovers above their buttons without
resizing the terminal. Click a bare command or saved phrase to send literal text,
a host-side 200 ms pause, and one Return. Argument-entry commands instead insert
the command and a trailing space without Return; add arguments and explicitly
send from the terminal. Existing terminal input is never cleared automatically.

- The target is the last focused native terminal in this panes scene, including
  a pane in the right-hand workbench split. The popover shows its host, session,
  window name and pane ID. It never infers the target from the left selected tab
  or from a remote tmux client's active pane.
- Only the focused window's status bar shows the controls. Other visible terminal
  windows reserve the same space, preventing focus changes from resizing terminals;
  their hidden controls cannot be clicked or accessed by VoiceOver. Unparseable
  remote layouts retain the same window-level status bar as tiled layouts.
- Commands use the same curated agent catalog as iOS; this is not live capability
  discovery. Unsupported agents have no command catalog. Working agents are not
  disabled just because a turn is running.
- Phrases work in ordinary shells too. **Add Phrase** saves without sending;
  right-click a phrase on Mac or long-press it on iOS for **Edit** and **Delete**.
  Editing reuses the add editor with the saved text prefilled; Save keeps its
  current position without sending, while Cancel leaves it unchanged.
  Drag a phrase to the left or right half of another tile on Mac or iOS to
  insert it before or after that tile. A vertical line marks the insertion edge.
  The marker is an overlay: hovering never changes layout or saves/syncs an order,
  and leaving the tile or completing a drop clears it. Reordering saves on drop, even
  offline, without sending terminal input or closing the panel. VoiceOver offers
  **Move Earlier** and **Move Later** actions. The library is local-first and shared across
  windows and hosts. Optional, explicitly enabled pairing sync merges libraries
  between Macs and iPhones (see below).
- Disconnection, stream bootstrap, external editors and blocking agent forms
  prevent sending, not phrase management. Switching terminal, typing into it or
  destroying its native view invalidates the captured action; it cannot silently
  move to another pane or submit twice.

On iOS, the first-row **+ / Attachments** menu owns image input (Photo Library,
image files, Camera and Paste Image); there is no duplicate image button at the
top right. **Confirm Before Sending Images** in Settings → Keyboard & Input is
device-local and off by default. All four sources then prepare/compress and insert the images
directly, without Return. Turning it on restores the compressed-image review
sheet. A failed upload opens that sheet with the remaining images and error for
manual retry. Preparation and sending retain the original pane/input identity;
switching targets cancels the batch rather than redirecting it. Capable Viewers
attach this identity to `SendDroppedFiles`; the Host checks it on receipt and
atomically with the final tmux paste. Both clients need the updated upload path;
Hosts without workspace input identity retain legacy behavior.

Photo Library opens the in-app **Recent Photos** browser with non-empty smart
albums (Screenshots, Favorites, Selfies, Live Photos, Panoramas) and user albums;
there is no separate System Photo Picker option across iOS terminal attachments,
Room Notes, Workflow image inputs, or Agent Chat / Orbie. On iOS, tapping a
thumbnail opens an edge-to-edge dark preview overlay inside the picker sheet
supporting horizontal swipe browsing across the album, progressive loading with
inline retry, 1x–6x pinch and animated double-tap zoom, single-tap chrome
toggling, and 1x drag-down dismissal back to the grid (scrolling to the last
viewed photo). Numbered selection badges (`1, 2, 3…`), a selected-photos strip,
and direct **Add** / **Add (N)** submission work inside preview (tapping **Add**
with an empty selection adds the current photo directly). In selected-only
preview mode (`Preview`), deselecting the last photo returns to the grid. Agent
Chat / Orbie preserves the active photo picker across transient authorization
scene deactivation and re-validates permission and target binding on return.

The iOS **Tabs** sheet supports native long-press dragging within **Windows**
and **Files**. Terminal/Agent windows use the same Host `MoveTmuxWindows` command
as Mac, updating tmux and connected viewers. The selected pane survives changed
window indexes; disconnected or pending window reorders are disabled, and failed
moves show an error. Files ordering is viewer-local and saved with its workspace.
Recovery applies that order to matching Host tab UUIDs as their catalog arrives;
new tabs follow the saved tabs without resetting live reorders.

Use the left and right edges of a Mac tab, or the top and bottom edges of an iOS
Tabs row, to reorder. The insertion line marks the resulting position in that
ordering level, including drops at the end. A highlighted outline marks
grouping over the center of a tab or over a group header. On iPad, two Tabs
sheets for the same Host session can accept each other's drags.

On iOS, Files, Browser and Simulator tabs have a fixed bottom navigation bar,
separate from their content gestures. Tap the source Agent/Terminal name to return
to its exact pane, swipe horizontally to follow the existing group order (left:
next, right: previous), or swipe up / tap Tabs to open the existing tab picker.
Moving past either group edge returns to the source. Independent tabs follow the
mixed top-level tab order and offer Tabs. Opening one from a terminal link or
shortcut remembers that pane in the iOS session workspace, including when you
leave and re-enter the session. The return button leaves
the resource open, with its Host ownership and permissions intact.
The bar keeps its space during control/readonly changes and annotation; annotation
and modal presentation suspend its actions. It sits above the keyboard and system
Home area. Completed single-finger swipes cancel the touched button; short,
diagonal, reversed and cancelled gestures do not navigate. Content pinch, pan,
selection and remote input remain inside the preview, outside this bar.

On iOS, swipe up from the native session/window status row (for example `cm:1`)
or the first input-control row to open that same **Tabs** sheet. A short, centered
capsule above the status text mirrors the sheet's drag indicator and makes the
status bar's swipe gesture visible. Swipe down from
either row to hide the keyboard; an already hidden keyboard stays hidden. The
title button and explicit keyboard controls remain available. These gestures
exclude terminal content (including an Agent's footer), the second-row shortcut
accessory and text editors. A deliberate vertical swipe cancels the button under
the finger; horizontal overflow scrolling, ordinary taps and held repeat buttons
keep their existing behavior. Recording and open quick-action panels suspend
these navigation gestures. Each completed swipe performs at most one action.

Validation (2026-10-19): `TerminalBarSwipePolicyTests` and
`TerminalWindowSwipePolicyTests` passed (8 tests, 30 cases), as did the iOS
Simulator Debug build. An isolated iOS 27 fixture reused the production gesture,
status row and keyboard bar with stubbed sends: native touch checks covered
button cancellation, overflow scrolling, held buttons, actual keyboard dismissal,
draft preservation and the excluded regions/presentation states. This was not
a paired-Host or physical-iPhone acceptance run.

A single tap in an empty terminal input surface
shows/hides the keyboard; with draft text, it places the cursor and opens the
keyboard (or keeps it open), so editing can resume after hiding it. Native
Codex placeholder text is recognized as empty without adding a CtrlX placeholder.
Double-tap copy/paste remains unchanged. Terminal input controls always use the
bottom bar; the legacy Top Right layout and its position setting are removed.

The Quick Phrases and Commands buttons open a shared **in-page overlay**, not a system
sheet. The overlay covers terminal content without contributing to its layout:
opening, switching and closing it leave the native first responder, keyboard
intent and second-row shortcut accessory in place. Tap the same toolbar button
again, outside the panel or Close to dismiss; the other button switches panels
directly. Panel toggles remain usable in **Add/Edit Phrase**, while terminal-key
buttons stay disabled. Only entering **Add/Edit Phrase** borrows input focus for its native editor;
returning restores the terminal's existing keyboard intent. Both tiled windows
and standalone terminal views use the same presentation state and target checks.
Embedded panes receive editor focus suspension separately from external suspension.
Entering Add/Edit therefore does not advance the captured input revision or close
its own panel. Real queued input, target changes, and external copy/link/preview
surfaces still invalidate captured actions.
The overlay uses plain headers and local state for its phrase editor, with no
nested navigation stack, navigation destinations or environment dismiss action.
Closing a panel or cancelling/saving its editor cannot pop the session route.
Both panels share a rounded Liquid Glass surface on iOS 26+, falling back to
ultra-thin material on older systems. Only the overlay moves 24 points and fades
over 0.2 seconds, without an extra shadow layer; it no longer slides its full
height across the live terminal. The animation never wraps the terminal or keyboard rows. Reduce Motion uses a
fade only, and Reduce Transparency uses an opaque, legible surface. The phrase
editor hides its Form background so it does not obscure the shared material.

## Session list status icons

Mac Host, Mac Viewer and iOS use sparkles for idle sessions, a spinner while
working, and an orange bell when attention is needed. Plain terminals without
a CLI state override retain their terminal icon.

## iOS model controls

Agent tabs have an independent **Model** button in the bottom input toolbar's
first row, after `$` as the last built-in control before the custom-button
divider. It uses the same capsule style as the other
input-toolbar controls. Its
**Model** and **Effort** tabs use the same in-page overlay, backdrop, Close action
and adaptive button grid as `/` Commands. It does not add an entry inside the
Commands panel or borrow terminal focus. After Host confirmation, the panel
shows the updated selection and stays open until the user closes it. Failures
stay in the panel with an actionable alert.
Selected Model and Effort choices use a tinted fill, accent border and checkmark
with primary text. The current selection remains legible even though it cannot
be selected again; unavailable alternatives stay visually dimmed.

The panel reads the Host's existing `AgentModelControls` catalog and respects its
per-window shortcut visibility preferences; the current model and effort remain
visible. Model changes preserve a supported effort or use the new model's default.
**Refresh Models** reloads the catalog. Unsupported Hosts show an update reason.
Reads and writes capture the Host, Agent, input revision and stable pane identity;
each opening has its own lifetime so late results cannot update or dismiss a
different panel. Changes carry the observed runtime and selection for Host-side
validation and are never retried automatically.

## iOS resource shortcuts

The Files, Browser and Simulator shortcuts on Agent, Terminal and resource pages
only select existing tabs. Source-linked pages list resources from their source
window; independent pages list the session's independent resources. One tab opens
directly; multiple tabs appear in a menu. Empty shortcuts are disabled and never
create resources. All three icons are plain viewing icons, including the current
page's own type. A **New Tab** (`＋`) menu before Fork offers Agent, Terminal, Browser,
Files and iOS Simulator. Agent and Terminal creation use this menu instead of
separate toolbar buttons. New resource tabs are independent on supported Hosts;
older Hosts keep explicit pane-scoped creation, with unavailable actions disabled.
Hosts that only support the default pane simulator can create its first device
through this menu; another device requires the separate creation capability.
The first-device check uses the actual target pane and its primary simulator,
so another pane's device or a non-primary device does not hide the entry.
The Tabs panel retains its explicit creation actions. Resource pages keep their
Return to Source and Close controls and use the same five-item creation menu.

## iOS settings organization

The Settings home groups connection, preferences and other
settings. **Hosts & Connection** contains connection controls, automatic connection,
device name, paired Hosts and the Relay address. **Appearance & Terminal** keeps
app appearance separate from terminal colors/font. **Keyboard & Input** contains
keyboard placement/entry, Agent Quick Input and image-upload confirmation.
**Voice Input**, **Quick Phrase Sync** and **New Session Defaults** have dedicated
pages. The global Debug Mode remains on the home
page. **About CtrlX** groups version/device information, provenance and licenses.

On iOS, Voice Input shows language and correction availability before provider
configuration. Model testing and recording evaluation are collapsed by default;
privacy and API-credit descriptions remain beside their controls. Mac voice
settings retain their existing presentation. Navigation does not change preference
keys/defaults, credentials, device-name commit behavior or voice-test cancellation.

## Context-aware voice input

Mac (Local/Viewer) and iOS use the same preview-then-insert contract. One click
starts on-device recognition; a second click on the microphone finishes
correction and inserts one literal text batch **without Return**. Partial results
stay in the local preview: they never insert or backspace text in the terminal.
Esc, cancelling the preview, switching targets, editing in the terminal,
disconnection or leaving the view cancels that recording.

Mac Local and Viewer also support **hold to talk**: hold the microphone or a
blank cell beside the current terminal prompt for 350 ms, then release to finish
and insert without Return. Shaded blank padding belonging to the prompt also
works. Native placeholder text is not replaced or covered; instructions are in
the microphone's tooltip. Ordinary clicks, double-clicks and selection drags
keep their normal behavior. Unknown prompt layouts, scrollback, marked text and
existing selections do not arm a terminal hold; the microphone remains available.
Releasing during permission preparation cancels the pending recording. iOS keeps
its existing tap-to-start/tap-to-stop interaction.

Both clients show the same compact inline strip: a stage label, at most two lines
of live text (keeping the latest end visible), and a close button. There is no
title, destination description, instruction paragraph or separate stop button.
The Mac strip overlays the terminal just above its status bar; it creates no
popover/window and does not acquire first responder. The iOS strip overlays the
terminal above its input controls; native reply fields show it below their editor.
Neither terminal overlay changes the terminal's size. The strip remains visible
during correction; cancelling it discards the recording without inserting text.
If neither corrector can run, the recognized text is still inserted once without
Return. With the app-wide **Debug Mode** enabled in settings
(Mac: **General**; iOS: the main settings page),
only after the input surface accepts it, the same strip shows
**Voice Input**, explaining that context-aware correction was unavailable
and pointing to Voice Input settings. A rejected correction similarly identifies
that the original transcription was kept. An accepted unchanged response is not
a failure. Debug Mode belongs to the application's general settings, is device-local
and off by default on both Mac and iOS. Voice completion feedback is currently its
only consumer; it is not a voice-specific setting.
When off, successful insertion closes the strip without a completion/correction
notice or retained transcript-review evidence. Recording previews and permission,
recording or insertion errors remain available regardless of this setting.
The notice does not reopen recording, steal focus or intercept terminal
Escape; dismiss it with its close button, or start another recording to clear it.
Empty recordings (including whitespace or control-only results) skip correction
without a failure notice; native reply fields do not change the draft or report
a successful insertion. Cancelled recordings and failed insertions never claim
that uncorrected text was inserted.
Mac Escape interception is active during model preparation, recording and finalization,
and scoped to the recording's native window; inactive controls and other windows keep their
normal Escape behavior. App deactivation or switching native windows cancels it.
Only system authorization waits are exempt from native-window cancellation; an asset
download is not an authorization wait. The captured native window, app foreground
and input target are revalidated immediately before starting microphone audio.
Audio engine configuration changes that stop the engine, iOS audio interruptions,
and live recognition errors end recording with an explicit error and no insertion.
Before requesting permissions or preparing speech models, iOS queries CallKit's
current call list. An ongoing system-reported call shows the occupied-microphone
alert directly from the button action, without starting recording. The check is
repeated after authorization; ending the call allows a fresh explicit retry.
Apps that do not register their calls with the system still use activation errors
and the input delivery check below.
If iOS rejects microphone activation because a call or Siri owns the audio session,
both recognition paths show an actionable **Voice Input** alert: end the call or
stop the other app's recording, then try again. Recording interruptions also explain
that a call or another app may be using audio. The failed recording is cancelled;
retry is an explicit tap after the microphone becomes available. Other startup
errors retain their original description. Audio playback alone does not trigger
an occupied-microphone warning. Successful engine startup is not sufficient:
both recognition paths also check the input tap during the first three seconds.
After a 500 ms hardware warmup, at least 250 ms of exactly zero PCM triggers the
alert promptly, without waiting for the full deadline. No callbacks or too few
samples retain the three-second deadline. Recording is cancelled and an alert
explains that CtrlX is not receiving microphone audio
and a call or another app may be using it. This check does not wait for speech
recognition text or apply a volume threshold; quiet nonzero microphone samples
are accepted. Its deadline is cancelled on normal stop and cannot affect a later
recording. See Apple's
[audio-session activation contract](https://developer.apple.com/documentation/avfaudio/avaudiosession/setactive(_:options:)).
Observers are removed before normal stop; queued notifications from a previous
recording cannot cancel a new one.
iOS toolbar/hardware Escape cancels active dictation before forwarding terminal
input, including when the preview belongs to the parent multi-pane view.
The result is bound to the captured Host/pane and local input revision; Mac also
checks its native endpoint/focus revision. Switching away and back does not revive
it. Delivery consumes the result before enqueueing, so duplicate completion
observers or a failed enqueue cannot retry it. Ordinary shells are supported.
Pending agent forms and external editors disable dictation into the terminal.
There is no global hotkey or extra Host/Relay command. After any nonempty successful
insertion in Debug Mode, the strip offers **Transcripts → Copy Debug JSON** to export the recognition drafts
and alternatives, the recording-start context snapshot (pane metadata, terminal
background and native-editor draft when available), contextual vocabulary,
correction text/outcome/model/fallback, and the final inserted text. Context is
the captured snapshot, not the final formatted model prompt; correctors may trim
it to fit their budgets.
Unchanged, unavailable and rejected corrections retain this diagnostic report too.
Separate original/live/second-pass text copies remain available after changed
corrections, rejected corrections or an incomplete second pass.
JSON is formatted only on explicit copy and uses the local clipboard. It never
replaces or resends terminal input. Evidence stays in memory until dismissal,
cancellation, leaving the input surface or starting another recording; it is not
written to history.

`CtrlxCommon` owns `VoiceInputController`, `TerminalVoiceInputSession`, the preview,
typed context snapshot, SpeechAnalyzer/legacy recognizers, vocabulary, candidate
assembly, correction prompts/policy/provider client and settings component.
Platform adapters only capture their context and enqueue the finalized text
through the existing input route. The old iOS voice shadow-document diff/rewrite
adapter is removed; the UIKit keyboard's caret synchronizer is unchanged. App-wide recording
ownership prevents two windows from racing the microphone, including asynchronous
analyzer cleanup. iOS alone configures `AVAudioSession`; Mac uses its local audio
input and declares microphone/speech usage plus the hardened-runtime audio-input
entitlement.

Both clients create a fresh `VoiceInputContextSnapshot` once at recording start
through the shared `VoiceInputContext.terminalSnapshot` builder:

- Pane metadata: session/window names, command and current path, from pane state.
- Terminal background: recent text from the focused buffer. The shared extractor
  copies at most 512 tail rows and preserves soft wraps. Output, history and unsent
  text can be mixed here; this is **not** an authoritative Agent draft.
- Existing input draft: supplied only by native reply fields that own the actual
  bound text. It is read-only context, never repeated or rewritten in the result.

The combined context is limited to 12,000 characters, prioritizing an actual native
draft, then metadata and recent output. This is not 12,000 characters per source.
There is no polling, full-scrollback copy, extra Host history, filesystem scan or
cache of previous dictation. A second recording may see previous unsent text in
terminal background, but CtrlX does not claim to know the remote Agent's full
current draft or changes made from another client. Local revision checks prevent
local stale insertion, not cross-device draft conflicts.

**Dictation Language** is a device-local preference (`voiceInputLanguage`), defaulting
to System Language. Explicit Chinese, English and Japanese choices are available.
The selected locale is resolved once at recording start and used by live recognition,
the accurate pass, provider prompts and on-device correction availability. Changing
settings during a recording does not change that recording's language.

The shared vocabulary includes CtrlX terms (`Agent`, `CLI`, `CtrlX`, `Orbie`,
`Orbiter`, `Provider`, `Proxy`, `Question`, `Room`, `Tab`, `Workflow`,
`Workflow Run`), agent/dev terms (`Antigravity`, `Gemini`, `Handoff`, `MCP`,
`AGENTS.md`, `HTTP`, `Linux`, `Markdown`, `SOCKS5`, `release`, plus common Git
terms such as `main`, `master`, `develop`, `diff` and `rebase`), and short
Chinese UI/domain terms (`会话`, `标签页`, `自适应`, `配对`, `自定义`,
`语音输入`, `并发`, `端侧`, `算力`, `隐私`)—86 built-in terms in total—and adds
at most eight short, deduplicated terms from the captured session/window names
and the current directory's basename (at most 94 ≤ 100 terms). It never mines
arbitrary terminal or chat output or scans files. Live recognition, the accurate
second pass and correction use the same per-recording vocabulary; switching
sessions cannot carry old project terms into a new recording.

In Orbie and Agent Chat views, recording start reads only the verified,
current-session in-memory snapshot: it attaches `Current path:` when the active
instance has a working directory (so project-scoped personal vocabulary and the
directory basename work in chat too) and appends a bounded excerpt of recent
loaded chat messages as read-only background context under the shared 12,000-character
budget (`inputDraft` still has highest priority). Unverified or stale snapshots
are never read, no extra Host/network request is made, chat text is never mined
for ASR vocabulary, and target changes continue to cancel active recording.

Mac also reads explicitly collected personal words from
`~/.ctrlx/agents/main/vocabulary.json` asynchronously before recording starts.
Orbie delegates explicit terms to the built-in Vocabulary Orbiter via
`vocabulary collect`. The Host verifies its receipt and proposal before
`vocabulary apply-result` merges it atomically, preserving spellings, sources and optional absolute project
scope. The shared reader prioritizes matching project words, then global words
and built-ins, with at most 100 canonical terms. Alias hints enter correction
context; they never trigger literal search-and-replace. Updates affect the next
recording, and an unreadable file reports an error before microphone startup.
`orbie vocabulary snapshot --directory /project` inspects the same selection
logic. Host personal words are not yet synchronized to Viewers; general voice
correction and recognizer selection otherwise keep their existing behavior.

Correction explicitly covers Chinese/English code-switching: for example, in a
branch-merge request, `将本地妹分支合入` can become `将本地 main 分支合入` when
pronunciation and sentence meaning agree. Vocabulary is evidence, not a replacement
dictionary: ordinary Chinese (`我妹妹`, `还没合入`), Chinese terminology (`主分支`)
and explicitly named branches must not be rewritten just because context mentions
`main`. Both provider and on-device correction use these shared instructions. They
reconstruct technical names across Chinese/Latin phonetic fragments and review
garbled Chinese by pronunciation, word boundaries and the action/object/location
relationship of the whole sentence. English-looking spans are not automatically
literal code. Captured context can supply spelling, but cannot invent intent or
force an unrelated project name. These rules do not add a per-project substitution
dictionary or globally rewrite the user's words.

The accurate recognizer retains up to three distinct drafts. Presentation
variants compete for the same slot before pruning, so changing punctuation,
spacing or case alone cannot crowd out a different spoken word in ordinary
prose. The first spelling wins and technical literals remain distinct. Both
correction routes highlight an alternative vocabulary term with up to six
spoken characters on each side. They also suggest `Question` near a question
mark and `Mac` in a platform phrase. These optional clues share the existing
request and never trigger a direct replacement. The model
benchmark includes the two examples and checks preservation of names such as
`Max`, `Pro Max` and `Creation`.

Provider correction explicitly disables thinking (`thinking.type=disabled`) and
omits `reasoning.effort`, following the
[Ark reasoning contract](https://docs.volcengine.com/docs/ark/responses-api-deep-thinking?lang=zh).
Correction blocks terminal insertion, so provider calls must prioritize responsiveness.
Even low-effort reasoning can add several seconds to an utterance.
The request uses the selected model and produces the corrected utterance directly.
Text-only fixture results are not proof of end-to-end speech accuracy. Ambiguous
fragments can still be corrected incorrectly, and a model can still propose changes
rejected by the literal/intent checks below.
The recognizer choice is unchanged; supplying vocabulary does not guarantee speech
biasing. `绘画` is never globally replaced with `会话`; meaning and context must agree. Apple documents `AnalysisContext.contextualStrings` for
[`DictationTranscriber`](https://developer.apple.com/documentation/speech/analysiscontext/contextualstrings).
Compare recognizers on the same recorded speech before changing their priority.

On iOS/macOS 26+, SpeechAnalyzer uses SpeechTranscriber where available, otherwise
DictationTranscriber; older systems retain on-device SFSpeechRecognizer support.
Correction tries the configured provider (if any); only an unavailable/failed
attempt falls back to the on-device model. An accepted unchanged response is still
a success. A response rejected by validation preserves the recognition result
without asking another model to rewrite it. Provider requests place the fixed rules in
Responses API `instructions`, separately from the fallible drafts and read-only context
in `input`; this follows the [Ark system-instructions contract](https://docs.volcengine.com/docs/ark/responses-api-text-generation?lang=zh). Cancellation never starts a fallback
or delivers a late result. Terminal insertion flattens newlines and removes control
characters. Speech models may require a first-use asset download.

Correction reserves room for the complete original utterance and its output before
adding optional evidence. The on-device route uses the model's context size and,
on 26.4+, its tokenizer; 26.0–26.3 use a conservative UTF-8 byte budget. It trims
older terminal context first (retaining explicit draft/metadata when possible), then
drops optional phonetic hints. If the original cannot fit, it stays unchanged. Provider output
budgets start at 512 tokens and grow with transcript size up to 8,192 tokens;
oversized requests are skipped, not shortened. Explicitly incomplete/failed provider
responses are never inserted.
Legacy-budget regressions include the bundled 145-character utterance with production
vocabulary, both without context and with long terminal output; prompt changes must
leave room for the complete utterance and its response reserve.

Shared validation rejects altered literal numbers, versions, addresses, paths,
flags, assignments, backtick-delimited code, code-shaped identifiers and common
unquoted command/subcommand pairs (for example `git status`), using ASCII
identifier boundaries so tokens directly adjacent to CJK characters (such as
`AGENTS.md更新了`, `release/20261229分支` or `执行git reset命令`) remain
protected. It also rejects large omissions (at least eight content characters
lost and less than 75% retained), changed explicit negation/condition/restriction
markers and changed guarded actions. A bare version with Chinese digit names can
change script without changing its value (`V二` → `V2`); multi-digit numbers with
ASCII units may add or remove horizontal spacing (`800SAE` ↔ `800 SAE`, `500ms`
↔ `500 ms`) while keeping both the number and unit identical. When the original
transcript contains no code literals, a model may restore a filename (e.g.
`AGENTS.md`) or branch name (e.g. `release/20261229`) only when the original has
explicit phonetic/digit fragments and the vocabulary or read-only context
provides spelling or branch-prefix evidence; commands, absolute/relative paths
and unbacked tokens remain rejected. These deliberately conservative checks are
not a semantic guarantee: the original is retained when a correction is rejected,
and legitimate paraphrases may be rejected.

A nonempty accurate pass does not automatically win. Lost intent markers, or a
substantially shorter result with missing live clauses, retain the live transcript.
When an independent recognition candidate (live pass or raw alternatives before
punctuation deduplication) corroborates a contiguous Chinese intent marker in the
same adjacent character context (never by fixed string index), transcript
selection deterministically removes the stray mid-word punctuation (e.g.
`又不。能` → `又不能`) while preserving raw `primary` and `live` transcripts for
diagnostics; uncorroborated clause splits (e.g. `这不，能用了`) are never merged.
Repeated identical clauses alone do not force the longer result. Both recognition
versions remain available as evidence for correction and for the recovery menu.
This is an omission guard, not proof that the live recognizer is always right.

One narrow exception covers `现在没工作区已经提交了`. An aligned second
recognition of `main` in a Git subject can resolve the ambiguous `没`. The
selected branch stays protected during model correction. Commas between
Chinese clauses may vary, but moving the negation to a different action
invalidates the match during both selection and correction. When
only an approximate sound such as `may` or `ma` is available, the original
remains the fallback. A model may restore `main` only with matching speech
evidence, the vocabulary term and unchanged surrounding content. A terminal
mention alone cannot authorize this change. Real negations such as `还没提交`
and `没工作区可以用` stay protected.

Mac and iOS **Settings → Voice Input** use the same component
for provider credentials, model choices and bundled-sample model tests. Existing
iOS preference keys (`voiceCorrectionProvider`, `voiceCorrectionModelID`,
`voiceCorrectionTestedModelIDsByProvider`) and Keychain accounts are unchanged.
Settings and credentials stay device-local; no credential sync is added. If a
provider is configured, transcript candidates and bounded terminal or chat
context are sent directly to it for correction; microphone audio is not uploaded.
An empty model stays unselected (**Select a Model**) across settings preparation,
saving an API key and restoring recommendations until the user picks a model or
saves tested winners; saving a key without enabling consent or picking a model
surfaces an explicit orange warning state. On iOS, sharing debug logs uses a
`FileRepresentation` backed by a unique temporary directory with the fixed
filename `ctrlx-voice-debug.jsonl` and file protection.
The settings section separately reports provider credential readiness and
on-device correction availability, including unsupported devices, disabled Apple
Intelligence, missing models and unsupported languages. A saved key is labelled
configured, not verified; selecting a model alone does not configure correction.
These checks run on opening settings and returning to the app, without a provider
request. Runtime notices follow the actual correction outcome, not the settings
snapshot. Missing/unreadable credentials remain distinct from model availability.
When correction finishes as `unavailable`, Debug JSON and JSONL logs (schema 1)
record a stable redacted `correction.unavailableReason` distinguishing provider
consent disabled, missing model, missing/unreadable API key, consent revocation,
provider request failure, and on-device unavailability/budget/output limits.

Bundled model tests include mixed-language Git terms and ordinary-Chinese/branch-name
counterexamples (even with Git context), already-correct input, negation/conditions, literals,
irrelevant or instruction-like context and long utterances. Scores penalize differences
from complete reference transcripts, not just missing/incorrect keywords; unchanged
and intent-sensitive fixtures require a full match apart from punctuation, spacing
and letter case. Scores are fixture checks, not a general measure of semantic accuracy.
The fixture set also includes mixed Apple configuration terms, a `case13`/`todo`/
`新评测集`/`ARKbff` task request with spelling-only project context, and spoken
versions. Counterexamples require already-correct project names and literal filenames
to remain unchanged despite conflicting context. Context in these fixtures is synthetic;
it does not establish what was visible during the original recording.
They evaluate the model's actual output: a rejected correction does not earn credit
for the production pipeline's safe fallback to the original draft.

The shared preview distinguishes preparation, recording, recognition finalization,
accurate on-device transcription, provider correction and on-device correction.
`VoiceInput` diagnostics record monotonic elapsed time per stage and whether final
input was enqueued, with one recording ID. Accepted corrections log whether text
changed; rejected corrections log a reason, distinct from unavailable/error cases.
New stage/outcome logs contain no audio or transcript. Enqueued means accepted by
the local FIFO, not acknowledgement that a remote Agent received the text.
An explicitly copied debug report records `transcription.usedLiveFallback`
and, for a rejected correction, `correction.rejectionReason`. The rejected
model response is never used as the inserted text.

Regression coverage lives in `CtrlxCommonTests/Voice*` (including injected
recognition/correction through the production controller),
`CtrlxServerFeatureTests/TerminalVoiceInputRequestTests.swift`,
`CtrlxServerFeatureTests/MacVoiceInputCancellationTests.swift` and the existing iOS
phase/input tests. `MacVoiceInputPressTests` covers prompt hit areas and preserved
mouse/selection routing. `python3 scripts/tests/test_mac_voice_input_inline.py` exercises
the production microphone/preview views and native mouse dispatch in an isolated
AppKit process with fake recognition: stable viewport/focus, no popup window,
microphone stop, narrow-layout cancel and Escape (no microphone, credentials or
real terminal input). Real microphone, permission prompts
and recognition quality remain Mac/iPhone device acceptance checks.

For device acceptance, use an isolated test session, not an active task. Test a
short utterance, a long mixed Chinese/English utterance, project names, literal
paths/ports and negation (e.g. “只检查，不要提交，除非测试通过”). Check a second
recording before sending the first, then manual edits/IME composition, target
switching, cancellation and disconnection during correction. Expect no terminal
bytes during preview and one final text insertion without Return. Compare actual
speech with the live, accurate and corrected text; bundled text-only model scores
do not measure recognition accuracy. Capture stage timings separately for cold
asset preparation, recording finalization and correction before changing timeouts.

### Voice quality evaluation

The bundled provider benchmark is a **text correction** test, not an ASR accuracy
measurement. Models failing any critical preservation sample (intent/conditions,
literals, explicit branch names, unrelated context or full-utterance retention)
are listed with failed sample IDs but cannot be saved as winners. Eligible models
rank by score, then residual errors and processing time. **Cancel Model Test**,
leaving settings or deactivating the app cancels the task and its in-flight request;
no further samples/models start. Completed models may remain visible, labelled
with the cancelled status.

On iOS/macOS 26+, **Voice Input → Evaluate a Recording** provides a repeatable local
comparison. Choose a short CAF/M4A/WAV (or another Apple-supported audio file), enter
the exact reference transcript (up to 4,000 characters), and optionally supply topic
context. It replays that same file through the production progressive recognizer
and accurate recognizer, applies the production transcript selection rule, and
optionally invokes the configured correction pipeline. Correction is **off by
default**; enabling provider correction may consume API credits. Evaluation requests
speech authorization but never microphone authorization and does not record audio.

The report includes each transcript and alternatives, language/OS/vocabulary,
selected fallback, correction outcome/model, processing times, unmatched reference
characters, missing domain terms, and intent/literal preservation. Unmatched
characters can also represent substitutions: inspect the actual transcripts before
calling them omissions. `configuredCorrectionModel` records the requested model;
`correctionModel` records the model that produced the accepted or rejected candidate
(`on-device` for Apple Intelligence), and is absent if no candidate was evaluated.
`correctionDidFallback` records whether an unavailable provider led to an on-device
attempt, including when that fallback was also unavailable. A rejected candidate
retains the original transcript and sets `correctionRejectionReason`.
Replay timings measure file processing, not real-time
microphone latency. Export JSON to retain the report; it includes reference,
transcripts and optional context, but no API key or audio. Reports are otherwise
memory-only. Closing settings, cancelling, or backgrounding the app stops evaluation.
The existing text tests and injected file-runner tests validate this workflow without
opening a microphone, invoking a paid provider, or claiming measured ASR improvement.
Use the same consented recording, reference and context across languages/models to
collect real quality evidence; record actual microphone latency separately.

## iOS custom input buttons

The first input row places `$`, then **Model** on Agent tabs, before the divider
and device-local custom buttons. **Add Button** (`＋`) ends the horizontal scroll
area. Send remains pinned outside it.
On Agent tabs, a fixed **Space** (`␣`) button sits immediately before Delete.
Each tap sends one Space key through the existing input queue, without Return
or auto-send. It shares the other terminal keys' input-availability checks.
All built-in first-row buttons, including Voice and Send, share a 44-point width
at the default text size and scale together with Dynamic Type. Custom buttons
keep content-sized widths; recording and loading states do not widen the row controls.
Add Button opens the same in-page overlay, without a settings page. Choose a name
and either single-line literal text or one special key (Tab, Home, End, Ctrl+C,
etc.). The text action's **Auto Send** switch defaults on for new buttons:
it queues literal text, the existing host-side 200 ms pause and one Return.
Turning it off enters only the text, allowing further editing before tapping
Send. Each button persists its own choice; existing buttons retain their saved
behavior. Special keys send only the selected key and have no Auto Send switch.
No action clears an existing terminal draft. Text cannot contain newlines or
terminal controls. Saving a button never executes it.

Tap a custom button to execute; long-press it to delete directly, without sending
on release. Horizontal scrolling cancels the long press, and built-in buttons are
not deletable. VoiceOver also offers Delete. Creation/deletion remain available
offline, while execution uses the active pane's existing keyboard FIFO and the
same connection, readiness, input-revision and blocking-form checks as phrases.
The add editor suspends terminal input and returns the existing keyboard intent
when closed, cancelled or saved. It has no nested navigation stack.

The library is shared by all iOS windows, including ordinary shells, and persists
under `terminalCustomButtons.v1`. It is independent of Quick Phrase Sync; this
first version has no editing, reordering or synchronization, and requires no new
Host or Relay command.

## Implementation boundaries

### Agent identity and command-panel availability

The Mac and iOS `/` buttons always open their panels. If the current pane has no supported
agent identity, the panel explains why no catalog is available; it never guesses
Codex from a window title or reuses another pane's agent. Host metadata arriving
while that explanation is open restores the matching catalog only for the same
host, pane and local input revision. Connection/readiness/editor/blocking-form
checks still apply when sending; opening the panel grants no send permission.
Changing targets or editing terminal input invalidates the captured panel.

Opening an unidentified **local Mac** command panel also requests one fresh,
manifest-driven process snapshot, bypassing the one-second snapshot cache. This
reuses the Host's reconciliation and viewer updates; it does not send terminal
input, guess an agent from the command line or window title, or add a polling
loop. Remote panels wait for Host metadata as before. The ten-second background
scan remains a fallback for manual launches and resumes whose hooks are absent,
disabled, or late. Detection includes an agent that replaces the pane's shell
with `exec`.

Session-end suppression is tied to the observed old agent process IDs, not the
pane ID alone. A different process in the same pane can be identified without
waiting for a scan to observe an empty shell. If no process was observed before
the end event, the Host does not create a blanket suppression for unknown future
processes. Failed probes leave both identity and suppression unchanged. Hook
states remain authoritative; opening a panel grants no send permission.

On the Mac Host, Codex's session-end monitor uses
`PluginHost.agentPanesIfAvailable()`. A failed, cancelled or unsupported process
probe is `nil`, not an empty list: it preserves identity, correlation and the
previous live baseline until a successful probe. Only a confirmed absence can
end a session. This prevents a temporary probe failure from clearing the agent
on all viewers (or requesting pane closure). The legacy sidecar listing API is
unchanged. This fix requires updating the Host Mac for identity stability and
iOS for the always-openable explanation; no Relay deployment is needed.

### Curated command catalogs

Both clients use `AgentQuickCommand.commands(for:)` as the display order and
send allowlist. Keep the agents' lists independent: matching command names do
not guarantee matching behavior. The current catalog was checked against Codex
CLI 0.162.1 and Claude Code 2.1.276 plus their official command references:
[Codex](https://learn.chatgpt.com/docs/developer-commands?surface=cli) and
[Claude Code](https://code.claude.com/docs/en/commands).

- **Codex (46):** `/model`, `/status`, `/usage`, `/fast`, `/personality`, `/plan`,
  `/goal`, `/compact`, `/resume`, `/fork`, `/rename`, `/agent`, `/diff`, `/review`,
  `/ps`, `/permissions`, `/skills`, `/mcp`, `/plugins`, `/theme`, `/keymap`,
  `/statusline`, `/experimental`, `/debug-config`, `/ide`, `/vim`, `/apps`,
  `/hooks`, `/memories`, `/copy`, `/import`, `/feedback`, `/init`, `/app`, `/side`,
  `/raw`, `/title`, `/pets`; **Session Actions:** `/new`, `/clear`, `/archive`,
  `/delete`, `/approve`, `/stop`, `/logout`, `/exit`.
- **Claude Code (75):** `/model`, `/status`, `/usage`, `/effort`, `/fast`, `/plan`, `/goal`,
  `/compact`, `/autocompact`, `/context`, `/resume`, `/branch`, `/fork`, `/rename`, `/diff`,
  `/review`, `/permissions`, `/skills`, `/mcp`, `/plugin`, `/reload-skills`,
  `/reload-plugins`, `/config`, `/theme`, `/output-style`, `/memory`, `/hooks`,
  `/tasks`, `/help`, `/advisor`, `/artifacts`, `/copy`, `/export`, `/import`,
  `/feedback`, `/bug`, `/ide`, `/chrome`, `/color`, `/desktop`, `/mobile`, `/passes`,
  `/powerup`, `/privacy-settings`, `/radio`, `/rate-limit-options`, `/recap`,
  `/release-notes`, `/remote-control`, `/remote-env`, `/sandbox`, `/scroll-speed`,
  `/skill-doctor`, `/teleport`, `/tui`, `/focus`, `/upgrade`, `/usage-credits`,
  `/voice`, `/web-setup`, `/workflows`, `/statusline`, `/doctor`, `/debug`, `/init`,
  `/insights`, `/security-review`, `/simplify`; **Session Actions:** `/background`,
  `/rewind`, `/clear`, `/stop`, `/login`, `/logout`, `/exit`.

`AgentCommandSection` partitions the same send allowlist for both clients,
preserving order with nonempty sections and stable section/command IDs.
Session/account actions are separated at the bottom by a **Session Actions**
heading and red-tinted buttons. They still send immediately on a single click;
CtrlX does not add a confirmation or suppress the agent's own dialogs.
These actions can reset a conversation, remove a transcript, stop work, exit or
change host credentials. They retain the same target/input/availability checks
as ordinary commands; `/approve` cannot bypass an open blocking form.

`AgentQuickCommand.submission(for:)` owns the per-agent input policy and
`AgentCommandRequest.keys` binds it to the captured agent. Mac Local, Mac Viewer
and iOS all send those keys through their existing ordered queues. In both
catalogs, **`/goal` inserts `/goal ` without Return**, allowing an objective or
subcommand to be entered. This is a deliberate button policy: a manually entered
bare `/goal` still inspects the goal in either agent. All other existing entries
retain their useful bare invocation (picker, toggle, inspection or action);
optional inline arguments alone do not force insert-only behavior. No new
commands are added by this change. Mac hover help and both clients' accessibility
hints describe the action. Closing the panel retains the terminal's input target
and focus; pending-form, connection and stale-input guards still apply.

Codex `/fast` changes the service
tier and can increase usage. Model, account, version and feature flags may still
limit commands on the actual host; the panel does not discover capabilities or
promise that every command can execute during a running turn.

Claude's `/plugin` remains singular, not Codex's `/plugins`. In the checked
baseline, bare `/effort`, `/autocompact` and `/output-style` open configuration
choices; `/rename` auto-generates a session name; `/branch` switches to a copy
of the conversation while preserving the original. `/diff` inspects changes,
and `/review` starts a review without adding `--fix` or `--comment`.
`/reload-skills` and `/reload-plugins` pick up pending changes without restarting;
CtrlX never appends `--force` to bypass Claude's plugin-reload warning.

Claude's `/fork` starts a background copy rather than switching into a normal
branch; `/fast` has additional cost and account restrictions. Setup/repair
workflows such as `/statusline`, `/doctor` and `/init`, plus code-editing
`/simplify`, are now explicit user-invoked buttons, not automatic tasks.
`/remote-control`, `/chrome`, `/desktop` and other integrations retain Claude's
own semantics; CtrlX does not replace them with its Relay or Agent Browser.

Removed Claude entries (`/agents`, `/vim`, `/pr-comments`, `/ultraplan`), duplicate
aliases, required-inline-argument entries (`/mention`, `/add-dir`, `/batch`,
`/deep-research`, `/subtask`), Codex's Windows-only sandbox setup and hidden
credential-bearing `/heapdump` stay out. Claude's provider-specific setup and
other-terminal configuration commands are not generic CtrlX shortcuts. This is
a curated built-in catalog, not enumeration of every bundled/custom skill.

The Claude expansion was checked against the installed 2.1.276 command
definitions as well as the reference above. Updating Claude on a viewer Mac
does not update the agent on its remote hosts; those hosts need a compatible
Claude version too. Updating these built-in lists requires the Mac/iOS client
update, not a Relay deployment or phrase-library synchronization.

The Mac command grid scrolls within a capped height; its header and target label
stay visible. iOS retains its existing scrollable overlay and keyboard behavior.
Catalog tests cover both agents independently, including commands accepted by
one agent but rejected by the other, stable section order and complete coverage,
direct Return submission and stale-target guards. Tests construct requests and
inspect key sequences; they never execute logout/reset/delete/exit against a
real agent or change account credentials.

### Shared models and routing

`CtrlxCommon/Models` owns `AgentCommandMenu`, `QuickPhraseStore` and
`TerminalPhraseContext` for both platforms. `QuickPhraseStore` migrates the existing
`terminalQuickPhrases.v1` array into `terminalQuickPhrases.v2`, preserving IDs and
order and leaving v1 intact as a backup. The same authoritative key loads existing
v2 libraries and writes schema v3 on the next change, adding per-record edit versions.
Older apps reject v3 instead of stripping edit metadata on downgrade. Unreadable
authoritative data fails closed instead of falling back to an obsolete v1 library.

`TerminalQuickActionRouter` is scene-local and tracks native first-responder
events. Each mounted coordinator provides an endpoint backed by its **existing**
`KeystrokeCoalescer`; the local path retains its serial task chain and the remote
path retains its `KeystrokeDebouncer`. No additional queue, tmux resize, rendering
change or SwiftTerm fork change is involved.

## Optional device sync

On **both Mac and iOS**, open **Settings → Quick Phrase Sync**. Each paired device
has **one local switch**, covering every connection to it, regardless of terminal
Host/Viewer roles. Remote Access, Remote Hosts and Manage Hosts contain no phrase
sync controls. Both devices must allow sync; there is no master or role priority.
For reciprocal Office/Home pairings this means two switches total, not four.

Devices are grouped by the SHA-256 fingerprint of their paired Curve25519 public
key, never by device name or pair ID. The short fingerprint shown with each row distinguishes
same-name devices. Missing/malformed keys remain isolated per pairing. Renaming
does not change consent. Another pairing to the same key inherits that device's
choice; a new key does not inherit the replaced pairing's permission. Removing one
route keeps the other routes' consent; removing the last route clears the choice.

New devices default off. For upgrades, both pairing lists are loaded **before**
migrating old per-pair choices. Unanimous choices carry forward. Mixed choices show
**Needs confirmation → Review…**, preserving each old connection's behavior until
the user explicitly enables or disables all routes. They are never merged with OR,
which could turn two mismatched legacy gates into a new sharing path. Choices are
local permissions, not synchronized phrase records. Older peers may still require
their original per-pair switches; the wire protocol is unchanged.

Rows distinguish local off, confirmation needed, not connected, waiting for the
other device, unsupported peer, and connected/both sides enabled. These reflect
the actual version/consent handshake, **not a delivery acknowledgement**. A usable
route wins over an offline reverse route; individual errors remain visible. Status
clears on disconnect and ignores a superseded connection's late reset.

The setting applies to the **whole phrase library**, not the currently visible
session. Merged phrases also propagate through other opted-in devices. Turning a
device off stops direct sharing, but does not erase downloaded phrases or block
indirect propagation through other devices. Only enable sharing within a trusted
group. Built-in agent commands have no separate sync switch.

Both app clients need this implementation. `PeerHelloMessage.quickPhraseSync` is
an optional versioned capability/consent offer. Older clients ignore it and
continue working locally; no new message types are sent to them. The existing
Qcloud relay forwards the opaque encrypted envelope, so **no relay redeployment
is required**. Neither the relay nor a new cloud service stores the phrase library.

`QuickPhraseSyncSession` sends a separate, end-to-end-encrypted `quickPhraseSync`
message only after the version handshake. Until both sides opt in, frames contain
consent only, no phrases. Connection epochs bind messages to the current handshake;
disconnect clears peer consent and cancels pending work. Plaintext sync messages
are rejected by both clients. Notification-only connections don't opt into sync.
After E2EE establishes and the peer's public key is saved, Host and Viewer refresh
the sync session's device identity before hello. This replaces a new pairing's
empty-key placeholder without requiring an app restart. A changed key resets the
sync epoch and peer consent; the replacement identity uses its own local consent.
Repeated announcements of the same key preserve the current sync handshake.
Sync offer v2 requires versioned-edit support on both devices. Legacy v1 and
unknown peers receive no frames and show an update hint; local phrase management
and ordinary terminal access remain available.

Changes are saved immediately offline. On connection, both peers exchange and merge
their records; additions/edits/deletions while connected are pushed without polling.
An iPhone in the background/offline catches up when its connection resumes; this
does not claim background/iCloud synchronization. Sync never dispatches terminal
commands or changes terminal size, rendering, scroll position, or input queues.

Records have stable UUIDs and immutable original ordering, with versioned text.
Deletion is a permanent tombstone for the observed IDs (not an array removal),
so stale snapshots cannot resurrect them. Identical text saved independently is
displayed once; deletion marks all currently known aliases. Explicitly saving
the same text again creates a new addition. This is an observed-remove merge,
not wall-clock last-writer-wins, and requires no device clock synchronization.

An edit atomically updates all known text aliases, keeping their IDs and visible
slots. A logical revision increments beyond the accepted edits; a random UUID
deterministically breaks concurrent ties. Offline edits of the same phrase
converge to **one version**, regardless of arrival order or device clocks. There
is no per-edit history growth, and stale snapshots cannot restore older text.
Deletion wins against even an unseen offline edit of that same ID. An unchanged
save is a no-op; invalid/duplicate text or capacity failure leaves the old phrase
intact. A stale editor whose captured text changed reports an error instead of
silently overwriting a remote edit. Explicitly re-adding a deleted phrase still
creates a new ID.

User-defined order is a separate optional snapshot, not a mutation of an
record's original `order`. It is stored in the same library and encrypted
sync frame. Higher logical revisions win; a UUID deterministically breaks ties
between concurrent offline reorders. The next local reorder increments the
accepted revision. New, unranked phrases append; known duplicate-text aliases
move together, and tombstones still prevent resurrection. A stale or record-only
snapshot never resets an accepted order. Reordering neither changes consent nor
needs a Relay deployment.

Snapshots are atomic and bounded: at most 4,096 records including tombstones and
512 KB of encoded library JSON including ordering, leaving room for encryption/base64 within the relay's
1 MB limit. Unsupported/corrupt or over-limit data reports an error instead of
overwriting local data. Tombstones are not automatically pruned (offline peers
may still carry the deleted addition). At capacity, save/merge fails visibly.

Regression coverage: `AgentCommandMenuTests`, `QuickPhraseTests`, `QuickPhraseEditingTests`, `QuickPhraseReorderingTests`, `QuickPhraseDeviceSyncTests`,
`QuickPhraseDeviceSettingsTests` (real Mac settings load/pair/unpair), `QuickPhraseSyncTests`
(including all 16 reciprocal legacy combinations and a four-device cycle),
`QuickPhraseSyncTransportTests` (real local WebSockets with both production clients/E2EE),
`TerminalQuickActionRouterTests`, `LocalKeystrokeInputTests`, and
`KeystrokeDebouncerTests`. When manually checking the UI, cover local and remote
split panes, focus changes while a popover is open, adding/editing/deleting phrases while
offline, typing after closing the editor, and sending with an existing draft.

### Antigravity command catalog

AGY 1.5.27 has a curated Commands catalog, including native model/effort, usage,
permissions, hooks/plugins, artifacts, tasks and Credits. Native authentication
can make individual commands unavailable (for example Credits in Gemini API-key
mode). `/plan `, `/goal ` and `/rename ` insert an editable argument prefix;
other entries follow their verified native invocation. Codex-only `/fast`,
`/review` and `/status` are not advertised for AGY.
