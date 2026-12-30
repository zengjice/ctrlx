---
name: ctrlx-visual-explainer
description: Upgrade-safe CtrlX adapter for visual-explainer HTML diagrams and reports (zero-CDN, <=512 KiB, workspace <repo:...> delivery, --standalone fallback). Skip short/plain-text/Feishu tasks.
---

# CtrlX Visual Explainer

When asked for a visual explanation, diagram, architecture overview, diff/plan
review, project recap, comparison matrix, or HTML report—or when an answer would
otherwise be a dense text wall with a complex mechanism, multi-option trade-off,
or a table with 4+ rows or 3+ columns—deliver a self-contained HTML page instead
of ASCII art or a terminal text wall.

**Skip** for read-only lookups, short routine answers, quick code edits,
plain-text requests, or Feishu/Lark documents (which follow their own whiteboard
DSL workflow).

## Required delivery contract

1. Before authoring HTML, read [workflow](references/workflow.md) for upstream
   `visual-explainer` composition, `--standalone` fallback, and render options.
2. Save inside the active workspace (`outputs/visuals/<slug>.src.html` ->
   `outputs/visuals/<slug>.html`). Never write outside the workspace.
3. Compile and validate with [scripts/render-ctrlx.mjs](scripts/render-ctrlx.mjs)
   (never call upstream `--open`, never include external CDN resources in CtrlX
   Chat deliverables, and keep compiled HTML `<= 512 KiB`).
4. Reply with a concise 3–5 bullet TL;DR plus **only** the compiled CtrlX
   workspace marker on its own line: `` `<repo:outputs/visuals/<slug>.html>` ``.
   Never emit `<repo:...src.html>` in a reply: CtrlX Chat auto-previews every
   `.html` marker and renders uncompiled `.src.html` as a broken card.
