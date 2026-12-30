# CtrlX Visual Explainer Workflow

This adapter pairs with unmodified upstream **`visual-explainer`** so upstream
updates (`npx skills update -g` or plugin updates) apply cleanly without losing
CtrlX compatibility. Never modify upstream `visual-explainer` files.

## 1. Choose upstream or `--standalone` mode

Check whether upstream `visual-explainer` is installed on this machine (checked
automatically by `scripts/render-ctrlx.mjs` across `$VISUAL_EXPLAINER_DIR`,
`~/.agents/skills/visual-explainer`, `~/.gemini/config/skills/visual-explainer`,
`~/.gemini/skills/visual-explainer`, `~/.claude/skills/visual-explainer`,
`~/.claude/plugins/cache/`, `~/.codex/skills/visual-explainer`,
`~/.traex/skills/visual-explainer`, `~/.config/opencode/skills/visual-explainer`,
and `~/.pi/agent/skills/visual-explainer`):

- **Upstream installed (preferred):** Read the installed upstream
  `visual-explainer/SKILL.md` and only the upstream `references/*.md` files you
  need (`kit.md`, `style-guide.md`, `diagrams.md`, `motion.md`, `plans.md`).
  Author `outputs/visuals/<slug>.src.html` using upstream's offline kit
  primitives (`<link rel="stylesheet" href="kit.css" data-ve-kit>`, `<ve-flow>`,
  `<ve-bars>`, `<ve-waffle>`, `<ve-stack>`, `<ve-ask>`, offline
  `<pre class="mermaid">`, inline SVG, and steppers).
- **Upstream not installed (`--standalone` fallback):** Author a clean,
  self-contained single-file HTML draft at `outputs/visuals/<slug>.src.html`
  using inline CSS, inline SVG, and vanilla inline JS (no `<link data-ve-kit>`
  or `<ve-*>` source tags), then atomically publish it to
  `outputs/visuals/<slug>.html` with `--standalone` (so an existing deliverable
  is preserved if validation fails). You may mention that installing upstream
  `visual-explainer` (`npx -y skills add nicobailon/visual-explainer --skill visual-explainer -g -y`)
  unlocks the full figure kit.

## 2. CtrlX runtime constraints

- **Workspace containment:** Write only inside the current session's workspace
  root (default `outputs/visuals/<slug>.src.html` -> `outputs/visuals/<slug>.html`).
  Use lowercase ASCII kebab-case slugs to avoid percent-encoding clutter.
  `render-ctrlx.mjs` rejects paths outside the active workspace (including
  symlink escapes) before writing and preserves any existing target file on
  failure.
- **Zero external CDNs (CtrlX Chat CSP):** CtrlX Chat renders `<repo:...html>`
  in a sandboxed iframe with `csp: { cdnOrigins: [] }`, and external
  `<link rel="stylesheet" href="https://...">` triggers an error banner.
  - Never add external `<script src>`, `<link href>`, `<img src>`, `srcset`,
    `<iframe src>`, CSS `@import`/`url()`, or CDN `importmap` entries.
  - Avoid CDN-backed `Chart.js`, `three.js`, `KaTeX`, or `MathJax` for CtrlX
    Chat deliverables.
  - Only pass `--allow-cdn` if the user explicitly requests a browser-only page
    (for example WebGL/three.js) and tell them it requires a browser tab rather
    than CtrlX Chat inline preview.
- **Size cap:** Compiled HTML must be `<= 512 KiB` (CtrlX Chat inline HTML cap).
- **No auto-open:** `--open` is forbidden and rejected by `render-ctrlx.mjs`. Do
  not open external browsers or browser tabs unasked.
- **Typography & scrolling:** Set `<html lang="zh-CN" ...>` (matching the user's
  language). `render-ctrlx.mjs` automatically strips upstream Google Fonts links,
  adds zero-specificity Apple + CJK offline font fallbacks, and restores iframe
  scrolling (`html[data-theme]`) inside CtrlX Chat.

## 3. Compile and verify

Run `scripts/render-ctrlx.mjs` resolved relative to this skill's `SKILL.md`:

```bash
# Upstream visual-explainer source -> compiled CtrlX HTML
node <skill-dir>/scripts/render-ctrlx.mjs outputs/visuals/<slug>.src.html

# Standalone zero-CDN HTML without upstream visual-explainer (preserves existing <slug>.html on failure)
node <skill-dir>/scripts/render-ctrlx.mjs --standalone outputs/visuals/<slug>.src.html -o outputs/visuals/<slug>.html
```

Supported flags:

- `-o <path>`: explicit workspace-local output path (must not end with `.src.html`).
- `--root <repo>`: repository root for `<ve-flow>` state-machine models.
- `--lint`: validate without writing an output file.
- `--no-check`: skip upstream Playwright visual inspection when explicitly needed.
- `--allow-cdn`: allow external resource URLs for explicitly browser-only pages.
- `--standalone`: adapt and validate a self-contained HTML source without
  invoking upstream `kit/render.mjs` (rejects uncompiled `<link data-ve-kit>` /
  `<ve-*>` source elements). Passing `<slug>.src.html` publishes atomically to
  `<slug>.html` (or `-o <path>`); passing an existing `<slug>.html` re-validates
  and re-processes in place idempotently.

Fix every `✗` reported by upstream or CtrlX checks and re-run until exit code is
`0`. Because publishing is atomic, any failed run leaves an existing
`outputs/visuals/<slug>.html` untouched.

## 4. Deliver in CtrlX

- **Default (CtrlX Chat + Browser):** Write a 3–5 bullet TL;DR in the reply and
  place **only** the compiled marker on its own line:
  - `` `<repo:outputs/visuals/<slug>.html>` ``
  - Never include `<repo:...src.html>` in the reply.
- **Pure-TUI Markdown fallback (only on request):** Clicking `<repo:...html>` in
  CtrlX TUI opens Files as plain text, while `<repo:...md>` opens CtrlX's rich
  Markdown + Mermaid preview window. Only generate a companion `.md` if the user
  explicitly asks for Markdown or pure-TUI preview.
- **Browser viewing (only on request):** Open in `ctrlx browser` only if the
  user explicitly asks for a browser tab.
