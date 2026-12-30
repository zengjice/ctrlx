#!/usr/bin/env node
// Upgrade-safe CtrlX adapter around upstream visual-explainer's kit/render.mjs.
// Delegates compilation and visual checks to the unmodified upstream renderer
// using an atomic workspace-local temp output, or validates/adapts plain HTML
// in --standalone mode when upstream visual-explainer is not installed.

import { randomBytes } from "node:crypto";
import {
  existsSync,
  lstatSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { spawnSync } from "node:child_process";
import { homedir } from "node:os";
import { basename, dirname, join, relative, resolve, sep } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

export const CTRLX_MAX_HTML_BYTES = 512 * 1024;
export const UPSTREAM_INSTALL_HINT =
  "npx -y skills add nicobailon/visual-explainer --skill visual-explainer -g -y";

export const CTRLX_STYLE = `<style data-ctrlx-ve>
/* Offline Apple + CJK fallbacks (:where keeps specificity 0 so page :root rules always win) */
:where(:root) {
  --font-body: 'Geist', -apple-system, BlinkMacSystemFont, 'PingFang SC', 'Hiragino Sans GB', 'Noto Sans CJK SC', 'Segoe UI', sans-serif;
  --font-mono: 'Geist Mono', 'SF Mono', ui-monospace, Menlo, monospace;
}
:where(:root[data-register="blueprint"]) {
  --font-body: 'IBM Plex Sans', -apple-system, BlinkMacSystemFont, 'PingFang SC', 'Hiragino Sans GB', 'Noto Sans CJK SC', 'Segoe UI', sans-serif;
  --font-mono: 'IBM Plex Mono', 'SF Mono', ui-monospace, Menlo, monospace;
}
:where(:root[data-register="paper"]) {
  --font-body: 'Atkinson Hyperlegible Next', -apple-system, BlinkMacSystemFont, 'PingFang SC', 'Hiragino Sans GB', 'Noto Sans CJK SC', sans-serif;
  --font-mono: 'Atkinson Hyperlegible Mono', 'SF Mono', ui-monospace, Menlo, monospace;
  --font-display: 'Newsreader', 'Songti SC', 'Noto Serif CJK SC', Georgia, serif;
}
:where(:root[data-register="editorial"]) {
  --font-body: 'Instrument Sans', -apple-system, BlinkMacSystemFont, 'PingFang SC', 'Hiragino Sans GB', 'Noto Sans CJK SC', sans-serif;
  --font-mono: 'JetBrains Mono', 'SF Mono', ui-monospace, Menlo, monospace;
  --font-display: 'Instrument Serif', 'Songti SC', 'Noto Serif CJK SC', Georgia, serif;
}
/* CtrlX Chat injects data-theme and html{overflow-y:hidden}. Re-enable scrolling inside
   the 720px/expanded card and keep below-fold sections visible even if WebKit throttles IO. */
html[data-theme] { overflow-y: auto; }
html[data-theme].js-motion main > :not(.in) { opacity: 1; transform: none; }
html[data-theme].js-motion .ve-bars rect { transform: none; }
</style>`;

const TAG_ATTRS = String.raw`(?:[^>"']|"[^"]*"|'[^']*')*`;
const GOOGLE_FONTS_HOST_RE = /^(?:https?:)?\/\/fonts\.(?:googleapis|gstatic)\.com(?:\/|\?|$)/i;
const LINK_LINE_RE = new RegExp(`^[ \\t]*(<link\\b${TAG_ATTRS}>)[ \\t]*(?:\\r?\\n|$)`, "gim");
const LINK_INLINE_RE = new RegExp(`<link\\b${TAG_ATTRS}>`, "gi");

function findClaudeCacheRenderers(home) {
  const cacheRoot = resolve(home, ".claude/plugins/cache");
  if (!existsSync(cacheRoot)) return [];
  const found = [];
  const walk = (dir, depth) => {
    if (depth > 4) return;
    let entries;
    try {
      entries = readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      if (!entry.isDirectory()) continue;
      const full = join(dir, entry.name);
      if (entry.name === "visual-explainer") {
        for (const sub of ["kit/render.mjs", "skills/visual-explainer/kit/render.mjs"]) {
          const direct = join(full, sub);
          if (existsSync(direct)) found.push(direct);
        }
        walk(full, depth + 1);
      } else if (full.includes(`${sep}visual-explainer${sep}`)) {
        const direct = join(full, "kit/render.mjs");
        if (existsSync(direct)) found.push(direct);
        const nested = join(full, "skills/visual-explainer/kit/render.mjs");
        if (existsSync(nested)) found.push(nested);
        walk(full, depth + 1);
      } else {
        walk(full, depth + 1);
      }
    }
  };
  walk(cacheRoot, 0);
  // Deterministic preference: highest lexical version / path last -> pick newest first.
  return [...new Set(found)].sort((a, b) => b.localeCompare(a, undefined, { numeric: true }));
}

export function findUpstreamRenderer({ home = homedir(), env = process.env } = {}) {
  const explicit = env.VISUAL_EXPLAINER_DIR ? resolve(env.VISUAL_EXPLAINER_DIR, "kit/render.mjs") : null;
  const standard = [
    explicit,
    resolve(home, ".agents/skills/visual-explainer/kit/render.mjs"),
    resolve(home, ".gemini/config/skills/visual-explainer/kit/render.mjs"),
    resolve(home, ".gemini/skills/visual-explainer/kit/render.mjs"),
    resolve(home, ".claude/skills/visual-explainer/kit/render.mjs"),
    ...findClaudeCacheRenderers(home),
    resolve(home, ".codex/skills/visual-explainer/kit/render.mjs"),
    resolve(home, ".traex/skills/visual-explainer/kit/render.mjs"),
    resolve(home, ".config/opencode/skills/visual-explainer/kit/render.mjs"),
    resolve(home, ".pi/agent/skills/visual-explainer/kit/render.mjs"),
  ].filter(Boolean);

  for (const candidate of standard) {
    if (existsSync(candidate)) return candidate;
  }
  return null;
}

export function parseArgs(argv) {
  let allowCdn = false;
  let lint = false;
  let standalone = false;
  let hasOpen = false;
  let outputArg = null;
  let rootArg = null;
  let inputArg = null;
  let optionError = null;
  let afterDoubleDash = false;
  const forwarded = [];

  const readOptionValue = (optName, inlineValue, nextIndex) => {
    let val = inlineValue;
    if (val === undefined) {
      if (nextIndex >= argv.length) {
        optionError = `Missing value for ${optName}.`;
        return { value: null, consumedNext: false };
      }
      val = argv[nextIndex];
      if (!val || val.startsWith("-")) {
        if (val === "--open" || val.startsWith("--open=")) {
          hasOpen = true;
        }
        optionError = `Option ${optName} requires a path value, not "${val}".`;
        return { value: null, consumedNext: false };
      }
      return { value: val, consumedNext: true };
    }
    if (!val || val.startsWith("-")) {
      if (val === "--open" || val.startsWith("--open=")) {
        hasOpen = true;
      }
      optionError = `Option ${optName} requires a path value, not "${val}".`;
      return { value: null, consumedNext: false };
    }
    return { value: val, consumedNext: false };
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (!afterDoubleDash && arg === "--") {
      afterDoubleDash = true;
      continue;
    }
    if (afterDoubleDash) {
      if (inputArg === null) {
        inputArg = arg;
      } else {
        optionError = `Unexpected extra positional argument "${arg}".`;
        break;
      }
      continue;
    }
    if (arg === "--open" || arg.startsWith("--open=")) {
      hasOpen = true;
      continue;
    }
    if (arg === "--allow-cdn") {
      allowCdn = true;
      continue;
    }
    if (arg === "--standalone") {
      standalone = true;
      continue;
    }
    if (arg === "--lint") {
      lint = true;
      forwarded.push(arg);
      continue;
    }
    if (arg === "-o" || arg === "--output" || arg.startsWith("-o=") || arg.startsWith("--output=")) {
      if (outputArg !== null) {
        optionError = "Output option (-o/--output) may only be specified once.";
        break;
      }
      const eq = arg.indexOf("=");
      const optName = eq >= 0 ? arg.slice(0, eq) : arg;
      const inlineValue = eq >= 0 ? arg.slice(eq + 1) : undefined;
      const { value, consumedNext } = readOptionValue(optName, inlineValue, i + 1);
      if (optionError) break;
      outputArg = value;
      if (consumedNext) i++;
      continue;
    }
    if (arg === "--root" || arg.startsWith("--root=")) {
      if (rootArg !== null) {
        optionError = "Option --root may only be specified once.";
        break;
      }
      const eq = arg.indexOf("=");
      const inlineValue = eq >= 0 ? arg.slice(eq + 1) : undefined;
      const { value, consumedNext } = readOptionValue("--root", inlineValue, i + 1);
      if (optionError) break;
      rootArg = value;
      if (consumedNext) i++;
      continue;
    }
    if (!arg.startsWith("-") && inputArg === null) {
      inputArg = arg;
      continue;
    }
    forwarded.push(arg);
  }

  return { allowCdn, lint, standalone, hasOpen, inputArg, outputArg, rootArg, optionError, forwarded };
}

const HTML_NAMED_ENTITIES = {
  quot: '"',
  QUOT: '"',
  apos: "'",
  amp: "&",
  AMP: "&",
  lt: "<",
  LT: "<",
  gt: ">",
  GT: ">",
  colon: ":",
  sol: "/",
  bsol: "\\",
  lpar: "(",
  rpar: ")",
  semi: ";",
  comma: ",",
  Tab: "\t",
  NewLine: "\n",
};

function decodeHtmlEntities(value) {
  if (!value || !value.includes("&")) return value;
  return value.replace(/&(?:#[xX]([0-9a-fA-F]+);?|#([0-9]+);?|([a-zA-Z]+);)/g, (match, hex, dec, name) => {
    if (hex !== undefined || dec !== undefined) {
      const cp = Number.parseInt(hex ?? dec, hex !== undefined ? 16 : 10);
      if (Number.isFinite(cp) && cp > 0 && cp <= 0x10ffff && (cp < 0xd800 || cp > 0xdfff)) {
        return String.fromCodePoint(cp);
      }
      return "\uFFFD";
    }
    if (Object.hasOwn(HTML_NAMED_ENTITIES, name)) {
      return HTML_NAMED_ENTITIES[name];
    }
    return match;
  });
}

function parseAttributes(tagText) {
  const attrs = new Map();
  // Skip opening "<tagName" and optional trailing "/>" or ">".
  const inner = tagText.replace(/^<\s*[a-zA-Z][\w:-]*/, "").replace(/\/?\s*>$/, "");
  const re = /([a-zA-Z_:][\w:.-]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
  for (const m of inner.matchAll(re)) {
    const name = m[1].toLowerCase();
    const value = decodeHtmlEntities(m[2] ?? m[3] ?? m[4] ?? "");
    attrs.set(name, value);
  }
  return attrs;
}

function isExternalUrl(value) {
  return /^(?:https?:)?\/\//i.test(value.trim());
}

function stripCssComments(css) {
  // Replace comments with a single space to avoid gluing adjacent tokens (e.g. @import/*c*/url(...)).
  return css.replace(/\/\*[\s\S]*?\*\//g, " ");
}

function stripJsComments(js) {
  // Preserve strings and (possibly multi-line) template literals so "https://..."
  // or `https://...\n${v}` is never truncated as a line comment.
  return js.replace(
    /("(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*'|`(?:\\.|[^`\\])*`)|\/\*[\s\S]*?\*\/|\/\/[^\r\n]*/g,
    (match, literal) => (literal !== undefined ? literal : " ")
  );
}

function decodeJsString(raw) {
  if (!raw.includes("\\")) return raw;
  const jsonSafe = raw
    .replace(/\\x([0-9a-fA-F]{2})/g, "\\u00$1")
    .replace(/\\'/g, "'")
    .replace(/(?<!\\)"/g, '\\"');
  try {
    return JSON.parse(`"${jsonSafe}"`);
  } catch {
    return raw.replace(/\\\//g, "/");
  }
}

function findCssExternalUrls(cssText, sourceLabel) {
  const issues = [];
  const cleaned = stripCssComments(cssText);
  const urlRe = /url\(\s*(?:"([^"]*)"|'([^']*)'|([^)"'\s]+))\s*\)/gi;
  for (const m of cleaned.matchAll(urlRe)) {
    const target = (m[1] ?? m[2] ?? m[3] ?? "").trim();
    if (isExternalUrl(target)) {
      issues.push(`${sourceLabel} url(): ${target.slice(0, 120)}`);
    }
  }
  const importRe =
    /@import(?:\s+url\(\s*(?:"([^"]*)"|'([^']*)'|([^)"'\s]+))\s*\)|\s*"([^"]*)"|\s*'([^']*)'|\s+([^\s;)]+))/gi;
  for (const m of cleaned.matchAll(importRe)) {
    const target = (m[1] ?? m[2] ?? m[3] ?? m[4] ?? m[5] ?? m[6] ?? "").trim();
    if (isExternalUrl(target)) {
      issues.push(`${sourceLabel} @import: ${target.slice(0, 120)}`);
    }
  }
  const imageSetRe = /(?:-webkit-)?image-set\(([^;{}]*)\)/gi;
  for (const m of cleaned.matchAll(imageSetRe)) {
    for (const sm of m[1].matchAll(/"([^"]*)"|'([^']*)'/g)) {
      const target = (sm[1] ?? sm[2] ?? "").trim();
      if (isExternalUrl(target)) {
        issues.push(`${sourceLabel} image-set(): ${target.slice(0, 120)}`);
      }
    }
  }
  return issues;
}

const JS_IDENT = String.raw`[^\s,;{}()=*'"` + "`" + String.raw`]+`;
const JS_STR = String.raw`(?:"((?:\\.|[^"\\\r\n])*)"|'((?:\\.|[^'\\\r\n])*)')`;
const JS_STR_NONCAP = String.raw`(?:"(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*')`;
const STATIC_IMPORT_FROM_RE = new RegExp(
  String.raw`(?:^|[;\n\r{}])\s*import\b(?:\s*(?:${JS_IDENT}|\*\s*as\s+${JS_IDENT})(?:\s*,\s*(?:\*\s*as\s+${JS_IDENT}|\{[^};=]*\}))?|\s*\{[^};=]*\})\s*from\s*${JS_STR}`,
  "gm"
);
const STATIC_EXPORT_FROM_RE = new RegExp(
  String.raw`(?:^|[;\n\r{}])\s*export\b\s*(?:\*(?:\s+as\s+(?:${JS_IDENT}|${JS_STR_NONCAP}))?|\{[^};=]*\})\s*from\s*${JS_STR}`,
  "gm"
);
const BARE_IMPORT_RE = new RegExp(String.raw`(?:^|[;\n\r{}])\s*import\s*${JS_STR}`, "gm");
const DYNAMIC_IMPORT_RE = new RegExp(
  String.raw`\bimport\s*\(\s*(?:"((?:\\.|[^"\\\r\n])*)"|'((?:\\.|[^'\\\r\n])*)'|` +
    "`" +
    String.raw`((?:\\.|[^` +
    "`" +
    String.raw`\\$]|\$(?!\{))*)` +
    String.raw`)`,
  "g"
);

export function findExternalResourceViolations(html) {
  const issues = [];
  const withoutComments = html.replace(/<!--[\s\S]*?-->/g, "");

  // 1. Inspect each <script> element individually so an importmap never matches across </script>.
  const scriptRe = new RegExp(`<script\\b(${TAG_ATTRS})>([\\s\\S]*?)<\\/script>`, "gi");
  for (const m of withoutComments.matchAll(scriptRe)) {
    const attrs = parseAttributes(`<script${m[1]}>`);
    const body = m[2] || "";
    const src = attrs.get("src");
    if (src && isExternalUrl(src)) {
      issues.push(`external <script src>: ${src.slice(0, 120)}`);
    }
    const type = (attrs.get("type") || "").trim().toLowerCase();
    if (type === "importmap") {
      let parsedMap = null;
      try {
        parsedMap = JSON.parse(body);
      } catch {
        parsedMap = null;
      }
      if (parsedMap && typeof parsedMap === "object") {
        const visit = (val) => {
          if (typeof val === "string") {
            if (isExternalUrl(val)) issues.push(`external importmap: ${val.slice(0, 120)}`);
          } else if (Array.isArray(val)) {
            for (const item of val) visit(item);
          } else if (val && typeof val === "object") {
            for (const nested of Object.values(val)) visit(nested);
          }
        };
        visit(parsedMap);
      } else {
        for (const sm of body.matchAll(/"((?:\\.|[^"\\])*)"/g)) {
          let decoded = sm[1];
          try {
            decoded = JSON.parse(`"${sm[1]}"`);
          } catch {
            // Fall back to raw match if escape sequence is malformed.
          }
          if (isExternalUrl(decoded)) {
            issues.push(`external importmap: ${decoded.slice(0, 120)}`);
          }
        }
      }
    } else if (body) {
      const cleanedBody = stripJsComments(body);
      for (const re of [STATIC_IMPORT_FROM_RE, STATIC_EXPORT_FROM_RE, BARE_IMPORT_RE, DYNAMIC_IMPORT_RE]) {
        for (const em of cleanedBody.matchAll(re)) {
          const spec = decodeJsString(em[1] ?? em[2] ?? em[3] ?? "").trim();
          if (isExternalUrl(spec)) {
            issues.push(`external JS import: ${spec.slice(0, 120)}`);
          }
        }
      }
    }
  }

  // Also catch unclosed/self-closing external <script src="..."> if any.
  const withoutScripts = withoutComments.replace(scriptRe, "");
  for (const m of withoutScripts.matchAll(new RegExp(`<script\\b${TAG_ATTRS}>`, "gi"))) {
    const attrs = parseAttributes(m[0]);
    const src = attrs.get("src");
    if (src && isExternalUrl(src)) {
      issues.push(`external <script src>: ${src.slice(0, 120)}`);
    }
  }

  // 2. Inspect each <style> block individually.
  const styleRe = new RegExp(`<style\\b${TAG_ATTRS}>([\\s\\S]*?)<\\/style>`, "gi");
  for (const m of withoutScripts.matchAll(styleRe)) {
    issues.push(...findCssExternalUrls(m[1] || "", "external CSS"));
  }

  // 3. Inspect remaining HTML tags (excluding script/style bodies so string literals don't false-positive).
  const bodyOnly = withoutScripts.replace(styleRe, "");
  const tagRe = new RegExp(`<([a-zA-Z][\\w:-]*)\\b${TAG_ATTRS}>`, "g");
  for (const m of bodyOnly.matchAll(tagRe)) {
    const tag = m[1].toLowerCase();
    const attrs = parseAttributes(m[0]);

    if (tag === "link" || tag === "base") {
      const href = attrs.get("href");
      if (href && isExternalUrl(href)) {
        issues.push(`external <${tag} href>: ${href.slice(0, 120)}`);
      }
      if (tag === "link") {
        const imagesrcset = attrs.get("imagesrcset");
        if (imagesrcset) {
          for (const candidate of imagesrcset.split(",")) {
            const urlPart = candidate.trim().split(/\s+/)[0] || "";
            if (urlPart && isExternalUrl(urlPart)) {
              issues.push(`external <link imagesrcset>: ${urlPart.slice(0, 120)}`);
            }
          }
        }
      }
    } else if (["img", "source", "video", "audio", "iframe", "embed", "input", "track"].includes(tag)) {
      for (const attrName of ["src", "poster"]) {
        const val = attrs.get(attrName);
        if (val && isExternalUrl(val)) {
          issues.push(`external <${tag} ${attrName}>: ${val.slice(0, 120)}`);
        }
      }
      if (tag === "img" || tag === "source") {
        const srcset = attrs.get("srcset");
        if (srcset) {
          for (const candidate of srcset.split(",")) {
            const urlPart = candidate.trim().split(/\s+/)[0] || "";
            if (urlPart && isExternalUrl(urlPart)) {
              issues.push(`external <${tag} srcset>: ${urlPart.slice(0, 120)}`);
            }
          }
        }
      }
    } else if (tag === "object") {
      const data = attrs.get("data");
      if (data && isExternalUrl(data)) {
        issues.push(`external <object data>: ${data.slice(0, 120)}`);
      }
    } else if (["image", "use", "feimage"].includes(tag)) {
      for (const attrName of ["href", "xlink:href"]) {
        const val = attrs.get(attrName);
        if (val && isExternalUrl(val)) {
          issues.push(`external <${tag} ${attrName}>: ${val.slice(0, 120)}`);
        }
      }
    }

    const inlineStyle = attrs.get("style");
    if (inlineStyle) {
      issues.push(...findCssExternalUrls(inlineStyle, "external inline style"));
    }
  }

  return [...new Set(issues)];
}

export function findUncompiledSourceMarkers(html) {
  const markers = [];
  // Strip comments, style, pre, code, and textarea first so compiled kit styles
  // (<style data-ve-kit>), CSS comments mentioning <ve-*>, and code samples never false-positive.
  const withoutCommentsAndLiterals = html
    .replace(/<!--[\s\S]*?-->/g, "")
    .replace(new RegExp(`<(style|pre|code|textarea)\\b${TAG_ATTRS}>[\\s\\S]*?<\\/\\1>`, "gi"), "");

  // Before stripping <script> elements, catch uncompiled kit script tags (e.g.
  // <script src="../kit/kit.js" data-ve-kit></script>) while allowing compiled
  // inline <script data-ve-kit>...</script>.
  const scriptRe = new RegExp(`<script\\b(${TAG_ATTRS})>([\\s\\S]*?)<\\/script>`, "gi");
  let hasExternalKitScript = false;
  for (const m of withoutCommentsAndLiterals.matchAll(scriptRe)) {
    const attrs = parseAttributes(`<script${m[1]}>`);
    if (attrs.has("data-ve-kit") && (attrs.get("src") || "").trim()) {
      hasExternalKitScript = true;
      break;
    }
  }
  const stripped = withoutCommentsAndLiterals.replace(scriptRe, "");
  if (!hasExternalKitScript) {
    for (const m of stripped.matchAll(new RegExp(`<script\\b${TAG_ATTRS}>`, "gi"))) {
      const attrs = parseAttributes(m[0]);
      if (attrs.has("data-ve-kit") && (attrs.get("src") || "").trim()) {
        hasExternalKitScript = true;
        break;
      }
    }
  }
  if (hasExternalKitScript) {
    markers.push("<script src data-ve-kit>");
  }

  for (const m of stripped.matchAll(new RegExp(`<link\\b${TAG_ATTRS}>`, "gi"))) {
    const attrs = parseAttributes(m[0]);
    if (attrs.has("data-ve-kit")) {
      markers.push("<link data-ve-kit>");
      break;
    }
  }
  // Catch all real <ve-*> custom source tags (kit, plan, and future upstream tags).
  const customRe = /<(ve-[a-z][a-z0-9-]*)(?=[\s/>])/gi;
  const seen = new Set();
  for (const m of stripped.matchAll(customRe)) {
    const name = `<${m[1].toLowerCase()}>`;
    if (!seen.has(name)) {
      seen.add(name);
      markers.push(name);
    }
  }
  return markers;
}

function hasGitMarker(directory) {
  let current = realpathSync(resolve(directory));
  while (true) {
    const marker = join(current, ".git");
    try {
      lstatSync(marker);
      return { found: true, error: null };
    } catch (err) {
      if (err?.code !== "ENOENT") {
        return { found: true, error: `Could not inspect "${marker}": ${err?.message || err}` };
      }
    }
    const parent = dirname(current);
    if (parent === current) return { found: false, error: null };
    current = parent;
  }
}

export function detectSessionWorkspaceRoot(cwd = process.cwd()) {
  const resolvedCwd = realpathSync(resolve(cwd));
  const git = spawnSync("git", ["-C", resolvedCwd, "rev-parse", "--show-toplevel"], {
    encoding: "utf8",
    env: { ...process.env, LC_ALL: "C" },
  });
  if (!git.error && git.status === 0 && git.stdout.trim()) {
    return { ok: true, root: realpathSync(git.stdout.trim()) };
  }
  if (
    !git.error &&
    git.status === 128 &&
    (git.stderr || "").startsWith("fatal: not a git repository (or any")
  ) {
    const marker = hasGitMarker(resolvedCwd);
    if (!marker.found && !marker.error) {
      return { ok: true, root: resolvedCwd };
    }
    return {
      ok: false,
      error:
        marker.error ||
        `Git reported not a repository while a .git marker exists at or above "${resolvedCwd}".`,
    };
  }
  const detail = git.error
    ? git.error.message
    : (git.stderr || "").trim() || `git exited with status ${git.status}`;
  return {
    ok: false,
    error: `Could not verify the session workspace root via git (${detail}).`,
  };
}

function isWithinRoot(candidatePath, rootPath) {
  const prefix = rootPath.endsWith(sep) ? rootPath : `${rootPath}${sep}`;
  return candidatePath === rootPath || candidatePath.startsWith(prefix);
}

export function resolveWorkspaceOutput(outputPath, cwd = process.cwd()) {
  const ws = detectSessionWorkspaceRoot(cwd);
  if (!ws.ok) {
    return { ok: false, workspaceRoot: null, error: ws.error };
  }
  const workspaceRoot = ws.root;
  const absTarget = resolve(cwd, outputPath);
  const targetName = basename(absTarget);

  if (/\.src\.html?$/i.test(targetName)) {
    return {
      ok: false,
      workspaceRoot,
      error: `Output filename "${targetName}" must not end with .src.html; CtrlX Chat auto-previews every .html marker.`,
    };
  }

  // Reject an existing symlink or directory at the target path itself.
  try {
    const st = lstatSync(absTarget);
    if (st.isSymbolicLink()) {
      return {
        ok: false,
        workspaceRoot,
        error: `Output path "${outputPath}" is a symlink; refusing to write through symlinks.`,
      };
    }
    if (st.isDirectory()) {
      return {
        ok: false,
        workspaceRoot,
        error: `Output path "${outputPath}" is a directory; pass an HTML filename.`,
      };
    }
  } catch {
    // Target does not exist yet.
  }

  // Walk up using lstatSync (so dangling symlinks are caught, not skipped by existsSync).
  const parentDir = dirname(absTarget);
  let probe = parentDir;
  const pendingSegments = [];
  let probeStat = null;
  while (true) {
    try {
      probeStat = lstatSync(probe);
      break;
    } catch {
      const next = dirname(probe);
      if (next === probe) break;
      pendingSegments.unshift(basename(probe));
      probe = next;
    }
  }

  if (!probeStat) {
    return {
      ok: false,
      workspaceRoot,
      error: `Could not resolve output directory "${parentDir}".`,
    };
  }

  let canonicalAncestor;
  try {
    canonicalAncestor = realpathSync(probe);
  } catch (err) {
    return {
      ok: false,
      workspaceRoot,
      error: `Could not resolve output directory "${parentDir}" (possible dangling symlink): ${err.message}`,
    };
  }

  const canonicalParent = pendingSegments.length
    ? join(canonicalAncestor, ...pendingSegments)
    : canonicalAncestor;
  const canonicalTarget = join(canonicalParent, targetName);

  if (!isWithinRoot(canonicalParent, workspaceRoot) || canonicalTarget === workspaceRoot || !isWithinRoot(canonicalTarget, workspaceRoot)) {
    return {
      ok: false,
      workspaceRoot,
      error: `Output path "${outputPath}" resolves outside the active workspace (${workspaceRoot}); CtrlX <repo:...> links require a workspace-local path.`,
    };
  }

  const relPath = relative(workspaceRoot, canonicalTarget);
  return {
    ok: true,
    workspaceRoot,
    absTarget: canonicalTarget,
    parentDir: canonicalParent,
    relPath,
  };
}

export function encodeRepoPath(relPath) {
  return relPath
    .split(sep)
    .join("/")
    .split("/")
    .map((seg) =>
      Array.from(seg, (ch) => {
        const cp = ch.codePointAt(0);
        if (cp <= 0x7f) {
          // Match RepositoryFileLink.swift ASCII allowlist (keep segment separator '/' outside).
          return /^[A-Za-z0-9._~-]$/.test(ch)
            ? ch
            : "%" + cp.toString(16).toUpperCase().padStart(2, "0");
        }
        if (/[\p{White_Space}\p{Cc}\p{Cf}\p{Cs}]/u.test(ch)) {
          return [...Buffer.from(ch, "utf8")]
            .map((b) => "%" + b.toString(16).toUpperCase().padStart(2, "0"))
            .join("");
        }
        return ch;
      }).join("")
    )
    .join("/");
}

function isGoogleFontsLinkTag(tagText) {
  const href = parseAttributes(tagText).get("href") || "";
  return GOOGLE_FONTS_HOST_RE.test(href.trim());
}

export function adaptHtmlForCtrlx(rawHtml) {
  let strippedFonts = 0;
  let html = rawHtml.replace(LINK_LINE_RE, (full, tag) => {
    if (!isGoogleFontsLinkTag(tag)) return full;
    strippedFonts++;
    return "";
  });
  html = html.replace(LINK_INLINE_RE, (tag) => {
    if (!isGoogleFontsLinkTag(tag)) return tag;
    strippedFonts++;
    return "";
  });

  // Replace existing <style data-ctrlx-ve> in-place to guarantee byte-exact idempotency
  // regardless of indentation, line endings, or surrounding whitespace.
  const styleBlockRe = new RegExp(`(<style\\b${TAG_ATTRS}>)([\\s\\S]*?<\\/style>)`, "gi");
  let hasCtrlxStyle = false;
  for (const m of html.matchAll(styleBlockRe)) {
    if (parseAttributes(m[1]).has("data-ctrlx-ve")) {
      hasCtrlxStyle = true;
      break;
    }
  }
  if (hasCtrlxStyle) {
    let seen = false;
    html = html.replace(styleBlockRe, (full, openTag) => {
      if (!parseAttributes(openTag).has("data-ctrlx-ve")) return full;
      if (!seen) {
        seen = true;
        return CTRLX_STYLE;
      }
      return "";
    });
    return { html, strippedFonts };
  }

  let insertedAfterKit = false;
  html = html.replace(styleBlockRe, (full, openTag) => {
    if (!insertedAfterKit && parseAttributes(openTag).has("data-ve-kit")) {
      insertedAfterKit = true;
      return `${full}\n${CTRLX_STYLE}`;
    }
    return full;
  });
  if (!insertedAfterKit) {
    if (/<\/head>/i.test(html)) {
      html = html.replace(/<\/head>/i, `${CTRLX_STYLE}\n</head>`);
    } else {
      html = `${CTRLX_STYLE}\n${html}`;
    }
  }

  return { html, strippedFonts };
}

function validateAdaptedHtml(html, { allowCdn }) {
  const bytes = Buffer.byteLength(html, "utf8");
  const kib = (bytes / 1024).toFixed(1);
  const cdnIssues = allowCdn ? [] : findExternalResourceViolations(html);
  const sizeExceeded = bytes > CTRLX_MAX_HTML_BYTES;

  for (const issue of cdnIssues) {
    console.error(`  ✗ CtrlX CSP blocks ${issue}`);
  }
  if (sizeExceeded) {
    console.error(`  ✗ Compiled HTML is ${kib} KiB, exceeding CtrlX Chat's 512 KiB limit.`);
  }
  return { ok: !cdnIssues.length && !sizeExceeded, kib, bytes, cdnIssues, sizeExceeded };
}

function safeUnlink(path) {
  if (!path) return;
  try {
    if (existsSync(path)) unlinkSync(path);
  } catch {
    // Best-effort cleanup of temp file.
  }
}

function main() {
  const parsed = parseArgs(process.argv.slice(2));
  const { allowCdn, lint, standalone, hasOpen, inputArg, outputArg, rootArg, optionError, forwarded } = parsed;

  if (hasOpen) {
    console.error("✗ --open is disabled in CtrlX; deliver the compiled file with `<repo:...>` instead.");
    return 2;
  }
  if (optionError) {
    console.error(`✗ ${optionError}`);
    return 2;
  }
  if (!inputArg) {
    console.error(
      "usage: node render-ctrlx.mjs <page.src.html> [-o page.html] [--root <repo>] [--lint] [--no-check] [--allow-cdn] [--standalone]"
    );
    return 2;
  }

  const absInput = resolve(process.cwd(), inputArg);
  if (!existsSync(absInput)) {
    console.error(`✗ Input file not found: ${inputArg}`);
    return 2;
  }

  // Standalone mode: adapt & validate self-contained HTML without upstream visual-explainer.
  if (standalone) {
    const rawInput = readFileSync(absInput, "utf8");
    const uncompiled = findUncompiledSourceMarkers(rawInput);
    if (uncompiled.length) {
      console.error(
        `✗ --standalone refuses uncompiled visual-explainer source markers (${uncompiled.join(", ")}).\n` +
          `  Install upstream visual-explainer and run without --standalone:\n` +
          `  ${UPSTREAM_INSTALL_HINT}`
      );
      return 2;
    }

    const { html, strippedFonts } = adaptHtmlForCtrlx(rawInput);

    if (lint) {
      const check = validateAdaptedHtml(html, { allowCdn });
      if (!check.ok) {
        console.error("✗ CtrlX compatibility check failed; nothing written.");
        return 1;
      }
      console.log(
        `✓ CtrlX standalone lint passed: ${check.kib} KiB / 512 KiB · ${allowCdn ? "CDN check bypassed (--allow-cdn)" : "0 external CDNs"}${strippedFonts ? ` · stripped ${strippedFonts} Google Fonts link(s)` : ""}`
      );
      return 0;
    }

    const resolvedOutputArg =
      outputArg ?? (/\.src\.html?$/i.test(inputArg) ? inputArg.replace(/\.src(\.html?)$/i, "$1") : inputArg);
    const target = resolveWorkspaceOutput(resolvedOutputArg);
    if (!target.ok) {
      console.error(`✗ ${target.error}`);
      return 1;
    }

    const check = validateAdaptedHtml(html, { allowCdn });
    if (!check.ok) {
      console.error("✗ CtrlX compatibility check failed; existing output preserved.");
      return 1;
    }

    mkdirSync(target.parentDir, { recursive: true });
    const tempOut = join(
      target.parentDir,
      `.${basename(target.absTarget)}.${process.pid}.${randomBytes(4).toString("hex")}.tmp.html`
    );
    try {
      writeFileSync(tempOut, html, "utf8");
      renameSync(tempOut, target.absTarget);
    } finally {
      safeUnlink(tempOut);
    }

    console.log(
      `✓ CtrlX standalone adapted: ${check.kib} KiB / 512 KiB · ${allowCdn ? "CDN check bypassed (--allow-cdn)" : "0 external CDNs"}${strippedFonts ? ` · stripped ${strippedFonts} Google Fonts link(s)` : ""}`
    );
    console.log(`  CtrlX marker: \`<repo:${encodeRepoPath(target.relPath)}>\``);
    if (!findUpstreamRenderer()) {
      console.log(`  Tip: install upstream visual-explainer for full kit diagrams: ${UPSTREAM_INSTALL_HINT}`);
    }
    return 0;
  }

  // Upstream mode: require upstream visual-explainer renderer.
  const upstream = findUpstreamRenderer();
  if (!upstream) {
    console.error(
      "✗ Upstream visual-explainer renderer not found.\n" +
        `  Install it with:\n  ${UPSTREAM_INSTALL_HINT}\n` +
        "  Or author plain zero-CDN HTML and run with --standalone."
    );
    return 2;
  }

  const upstreamBaseArgs = [absInput, ...forwarded, ...(rootArg ? ["--root", rootArg] : [])];

  if (lint) {
    const run = spawnSync(process.execPath, [upstream, ...upstreamBaseArgs], { stdio: "inherit" });
    if (run.error) {
      console.error(`✗ Failed to invoke upstream renderer (${upstream}): ${run.error.message}`);
      return 1;
    }
    return run.status ?? 1;
  }

  const rawOutputArg =
    outputArg ?? (/\.src\.html?$/i.test(inputArg) ? inputArg.replace(/\.src(\.html?)$/i, "$1") : null);
  if (!rawOutputArg) {
    console.error("✗ Name the source <name>.src.html, or pass -o <name>.html.");
    return 2;
  }

  // Enforce session workspace containment BEFORE creating directories or invoking upstream.
  const target = resolveWorkspaceOutput(rawOutputArg);
  if (!target.ok) {
    console.error(`✗ ${target.error}`);
    return 1;
  }

  mkdirSync(target.parentDir, { recursive: true });
  const tempOut = join(
    target.parentDir,
    `.${basename(target.absTarget)}.${process.pid}.${randomBytes(4).toString("hex")}.tmp.html`
  );

  try {
    const run = spawnSync(process.execPath, [upstream, ...upstreamBaseArgs, "-o", tempOut], {
      stdio: "inherit",
    });
    if (run.error) {
      console.error(`✗ Failed to invoke upstream renderer (${upstream}): ${run.error.message}`);
      return 1;
    }
    const upstreamCode = run.status ?? 1;
    if (upstreamCode !== 0 || !existsSync(tempOut)) {
      console.error("✗ Upstream render failed; existing output preserved.");
      return upstreamCode || 1;
    }

    const raw = readFileSync(tempOut, "utf8");
    const { html, strippedFonts } = adaptHtmlForCtrlx(raw);
    const check = validateAdaptedHtml(html, { allowCdn });
    if (!check.ok) {
      console.error("✗ CtrlX compatibility check failed; existing output preserved.");
      return 1;
    }

    // Write adapted bytes to the same temp file, then atomically replace target.
    writeFileSync(tempOut, html, "utf8");
    renameSync(tempOut, target.absTarget);

    console.log(
      `✓ CtrlX adapted: ${check.kib} KiB / 512 KiB · ${allowCdn ? "CDN check bypassed (--allow-cdn)" : "0 external CDNs"}${strippedFonts ? ` · stripped ${strippedFonts} Google Fonts link(s)` : ""}`
    );
    console.log(`  CtrlX marker: \`<repo:${encodeRepoPath(target.relPath)}>\``);
    return 0;
  } finally {
    safeUnlink(tempOut);
  }
}

const isMain = (() => {
  try {
    return import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href;
  } catch {
    return false;
  }
})();

if (process.argv[1] && isMain) {
  process.exit(main());
}
