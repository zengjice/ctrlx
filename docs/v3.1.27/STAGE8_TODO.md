# Stage 8: wider native interaction

- [x] Reproduce native edit, overwrite and append permission menus and their outcomes.
- [x] Add only observed permission forms, preserving exact command/file/rule text.
- [x] Verify long/wrapped options, consecutive questions and narrow terminal navigation.
- [x] Investigate native denial-with-feedback and implement only a verified route.
- [x] Add stale-request, cursor and existing-form regression controls.

Native agy 1.5.27 fixtures: edit/overwrite/append allow and deny; 44/60/100-column
questions, multi-select and two separate consecutive ask_question calls. Exact
file payload whitespace remains covered. Deny interrupts the native round; no
separate feedback field was observed, so allowsCustomInstructions stays false.
Evidence: `.build-local/diagnostics/agy-support-next/native-*/`.
