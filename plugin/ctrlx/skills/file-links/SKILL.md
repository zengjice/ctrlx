---
name: file-links
description: Use CtrlX repo references for local files and image/QR previews, including copying temporary images into the workspace. Replaces file:// and local Markdown links; not commands, code or web URLs.
---

# Workspace file references

For each local output or source location, write one CtrlX workspace marker
as **inline code** in your reply. Copy this raw
Markdown pattern, including the single backtick (U+0060) on EACH side of the
angle brackets. Omit the example fence.

```text
- Video `<repo:outputs/movie.mp4>`
- Cover `<repo:outputs/cover.jpg>`
- Notes `<repo:outputs/发布文案.md>`
```

Without the backticks, Markdown can hide the brackets and replace paths with
numbered links. List deliverables one per line outside tables to avoid clipping.
Never use bare paths, autolinks, Markdown link targets, duplicate parenthesized
links, `file://` or absolute image embeds, even if another skill suggests them.
Before sending, check each marker has all four delimiters in order (backtick,
opening angle bracket, closing angle bracket, backtick). Repair the reply only.

- Link existing items inside the **current agent session's workspace**.
  Use the current Git worktree root or, outside Git, the Agent's project/working
  directory from session context. Do not initialize Git to make links.
  Reuse read/write evidence. Verify only if unsure. If the root is unknown,
  run `git -C <session-directory> rev-parse --show-toplevel`.
  "Not a git repository" can mean unreadable metadata. Before falling back,
  check for `.git` markers (including files) in that directory and all ancestors.
  If present or checks fail, report the error. Later `cd` commands do not change
  the base. Never substitute the primary checkout, parent, home, another host
  or a container's filesystem.
- Use a root-relative path, never an absolute path, leading `./` or `..`.
  Root: `<repo:.>`. Folder: `<repo:outputs/final_films>` (one trailing `/` is accepted).
  Keep each complete marker on one source line. Visual wrapping is fine.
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

Mac and iOS offer zoomable previews for images (8 MiB, UTF-8 SVG up to 512 KiB)
and Mermaid files (64 KiB, 500 edges). Older clients open Files. Mermaid text
alone in the terminal has no preview. Let the user open the artifact. Do not
open browser tabs or switch workspaces to show it.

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
