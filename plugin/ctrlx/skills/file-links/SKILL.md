---
name: file-links
description: Use CtrlX repo references for local files and image/QR previews, including copying temporary images into the workspace. Replaces file:// and local Markdown links; not commands, code or web URLs.
---

# Workspace file references

CtrlX opens local files from inline-code references: `<repo:outputs/report.pdf>`.
Use this format for outputs and source locations, including when another skill
suggests `file://`, a local Markdown link or an absolute-path image embed.

Write each reference as one complete inline-code marker, for example
`<repo:outputs/report.pdf>`. Never emit bare `repo:outputs/report.pdf`, put the
reference in a Markdown link target, or append a duplicate link in parentheses.
Before sending, check that every reference retains both `<` and `>` inside its
code span; fix the reply itself, not the user's files.

- Link existing items inside the **current agent session's workspace** using
  `repo:` even when the directory is not a Git repository. In Git, the root is
  the current worktree root; outside Git, it is the Agent session's project/working
  directory supplied in session context. Do not initialize Git just to make links.
  Reuse evidence from your reads, writes or checks; verify only if unsure. If the
  root is unknown, run `git -C <session-directory> rev-parse --show-toplevel`.
  A "not a git repository" result can also mean unreadable Git metadata. Before
  using the non-Git base, confirm there is no `.git` marker in the session
  directory or its ancestors; worktree pointer files count too. Existing metadata
  or a failed check means report the error, not switch roots. A shell command's
  later `cd`
  does not change this base. Do not substitute the primary checkout, parent/home
  directory, or another machine/container's filesystem.
- Use a root-relative path, never an absolute path, leading `./` or `..`.
  Root: `<repo:.>`. Folder: `<repo:outputs/final_films>` (one trailing `/` is accepted).
  Keep both angle brackets and the complete marker on one source line; visual
  wrapping is fine. Do not truncate it or hide it in a Markdown link target.
  Put line/column numbers outside the marker: `<repo:src/main.swift>` (line 42).
- Encode spaces and reserved characters with UTF-8 percent encoding:
  `<repo:outputs/John%27s%20report.pdf>`. Encode literal `%` as `%25`;
  also encode `< > # ? : " ' \\ ( )`. Chinese may remain literal or be encoded.
- This applies only to user-facing references. Leave paths inside shell commands,
  code and configuration unchanged. Keep web URLs as ordinary web links; do not
  mark slash commands, examples, deleted/unverified items or files outside this workspace.

No CLI call or terminal escape is needed. The Host validates on click.

## Images, Mermaid diagrams and Markdown

For images, QR codes, screenshots and diagrams the user needs to view, save the
file inside the current workspace and reply with its `repo:` reference.
If a tool writes it outside the workspace (for example `/tmp` or `$TMPDIR`),
copy that specific file into the project's output directory, or `outputs/` if
none exists. Keep the original; use a real copy, not a symlink to an external
image. Verify the copy before linking it. Never relabel an external path as
`repo:` or use `..`. For a login QR, preserve its expiry and any web fallback.

Reuse existing image bytes; prefer PNG/JPEG for new raster images. Save Mermaid
as UTF-8 `.mmd` or `.mermaid` without fences. Do not create a Markdown wrapper
solely to display one image or diagram.

Mac and iOS clients with artifact previews open images, including UTF-8 SVG up to
512 KiB, and Mermaid references directly in a zoomable preview. The user chooses when to open it; do not open
browser tabs or switch their workspace just to display the artifact. Older
clients continue opening the file in Files. Plain Mermaid code printed only in
the terminal is not automatically rendered. Keep diagrams within 64 KiB and
500 edges; images use the existing 8 MiB preview limit.

For a document that combines prose, diagrams and images, save UTF-8 `.md` or
`.markdown` and reference that file. Its preview renders Markdown, fenced
`mermaid` blocks and workspace images together on Mac and iOS. Use image paths
relative to the Markdown file, such as `images/overview.png`; `../` is supported
only within the workspace root. Common static HTML (image tables, alignment,
inline formatting and `details`/`summary`) is sanitized and rendered. HTML images
share the same workspace-only loader and image limit. Web image URLs, scripts,
custom styles, embedded frames and media players are not rendered.
Keep the document within 512 KiB, with at most 16 diagrams and 24 unique images.
PNG/JPEG and the existing image formats are supported; SVG must be UTF-8 and
within 512 KiB. Each diagram retains the limits above. Do not create a separate
`.mmd` solely to duplicate a diagram already embedded in the document.
