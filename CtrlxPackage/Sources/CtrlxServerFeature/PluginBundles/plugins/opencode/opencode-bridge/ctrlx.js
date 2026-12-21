/**
 * CtrlX ↔ opencode ingress bridge.
 *
 * This is an opencode *plugin* (auto-loaded from ~/.config/opencode/plugin/).
 * opencode removed config-based shell hooks (the old `experimental.hook`), so
 * the only robust way to observe session lifecycle is a plugin that subscribes
 * to the event bus and forwards the events CtrlX cares about to CtrlX's
 * Unix-domain *ingress socket*.
 *
 * Channel note: the ingress socket uses a 4-byte big-endian length prefix +
 * JSON body (NOT the sidecar's Content-Length framing). The frame's JSON is
 * snake_case (`plugin_id`, `context`, `payload`) — that's the ingress contract.
 *
 * The CtrlX sidecar's `install` rewrites the two placeholder tokens below
 * with the real ingress socket path and plugin id (the opencode process does
 * not inherit CtrlX's env, so they must be baked in). When the tokens are
 * left un-substituted (e.g. running this file straight from the repo for a
 * smoke test) it falls back to CTRLX_INGRESS_SOCK / CTRLX_PLUGIN_ID env
 * vars, then to CtrlX's default conventions.
 */
import net from "node:net"
import os from "node:os"
import path from "node:path"
import fs from "node:fs"
import { randomUUID } from "node:crypto"

// --- Baked-in identity (install substitutes these exact tokens) ---------------
const RAW_SOCK = "__CTRLX_INGRESS_SOCK__"
const RAW_ID = "__CTRLX_PLUGIN_ID__"
const RAW_OTLP = "__CTRLX_OTLP_ENDPOINT__"
const BRIDGE_VERSION = "0.3.1"
const RAW_WORKFLOW_DIR = "__CTRLX_OPENCODE_WORKFLOW_DIR__"
const RAW_SKILLS_DIR = "__CTRLX_OPENCODE_SKILLS_DIR__"
const WORKFLOW_DIR = RAW_WORKFLOW_DIR.startsWith("__CTRLX")
  ? process.env.CTRLX_OPENCODE_WORKFLOW_DIR || ""
  : RAW_WORKFLOW_DIR

const SOCKET_PATH = RAW_SOCK.startsWith("__CTRLX")
  ? process.env.CTRLX_INGRESS_SOCK || path.join(os.homedir(), ".ctrlx", "state", "ingress.sock")
  : RAW_SOCK
const PLUGIN_ID = RAW_ID.startsWith("__CTRLX")
  ? process.env.CTRLX_PLUGIN_ID || "opencode"
  : RAW_ID
// CtrlX's loopback OTLP receiver (issue #617). Baked in at install like the
// socket path (the port is whatever the receiver actually bound that launch);
// the env fallback serves repo smoke tests. Empty → telemetry disabled (the
// receiver failed to bind, or the bridge predates OTLP support).
const OTLP_ENDPOINT = RAW_OTLP.startsWith("__CTRLX")
  ? process.env.CTRLX_OTLP_ENDPOINT || ""
  : RAW_OTLP

// Optional: set CTRLX_OPENCODE_DEBUG=1 to record every event type this bridge
// sees (and which it forwards) — handy for confirming opencode's event names on a
// new version. Lands next to the sidecar's stderr.log so `ctrlx plugin logs
// opencode` neighbours find it.
const DEBUG = !!process.env.CTRLX_OPENCODE_DEBUG
const DEBUG_LOG =
  process.env.CTRLX_OPENCODE_DEBUG_LOG ||
  path.join(os.homedir(), ".ctrlx", "state", "plugins", PLUGIN_ID, "logs", "bridge-debug.log")

// The lifecycle events CtrlX maps. Forward a *broad* allowlist that covers
// both the current server names (`permission.asked`) and the names still
// declared in the published SDK types (`permission.updated`) so we stay correct
// across opencode versions; the sidecar parses whichever actually arrives.
const FORWARD = new Set([
  // session.created / session.updated carry info.parentID — the ONLY events that
  // do (session.status / session.idle omit it, opencode #30043). The sidecar uses
  // them to learn which sessions are task-tool subagents so it can drop their
  // busy/idle churn and only notify when the MAIN session finishes (issue #670).
  "session.created",
  "session.updated",
  "session.deleted",
  "session.status",
  "session.idle",
  "session.error",
  "permission.asked",
  "permission.updated",
  "permission.replied",
  "permission.v2.asked",
  "permission.v2.replied",
  "question.asked",
  "question.replied",
  "question.rejected",
  "question.v2.asked",
  "question.v2.replied",
  "question.v2.rejected",
])

function debug(line) {
  if (!DEBUG) return
  try {
    fs.mkdirSync(path.dirname(DEBUG_LOG), { recursive: true })
    fs.appendFileSync(DEBUG_LOG, `${new Date().toISOString()} ${line}\n`)
  } catch {
    /* never break opencode over a debug write */
  }
}

/**
 * Write one length-prefixed frame to CtrlX's ingress socket.
 *
 * Returns a Promise that resolves once the frame has flushed (socket closed) or
 * the attempt gave up (CtrlX not running / timeout) — never rejects. Callers
 * go through enqueue() below, never call this directly — frame ORDER matters.
 */
function forward(event, context) {
  return new Promise((resolve) => {
    if (!context.TMUX_PANE) return resolve() // no pane → nothing to route
    let sock
    let settled = false
    const done = () => {
      if (settled) return
      settled = true
      resolve()
    }
    try {
      const body = Buffer.from(
        JSON.stringify({ plugin_id: PLUGIN_ID, context, payload: event }),
        "utf8",
      )
      const prefix = Buffer.allocUnsafe(4)
      prefix.writeUInt32BE(body.length, 0)

      sock = net.createConnection({ path: SOCKET_PATH })
      sock.on("connect", () => {
        sock.write(Buffer.concat([prefix, body]), () => {
          try {
            if (context.CTRLX_INGRESS_ACK !== "1") sock.end()
          } catch {}
        })
      })
      sock.on("close", done) // frame flushed + server hung up
      // Consume the Host's receipt ACK. Leaving the socket paused would hold
      // the FIFO until timeout even though the Host already accepted the frame.
      sock.on("data", () => {
        done()
        sock.end()
      })
      sock.on("error", () => {
        // CtrlX not running / socket gone — drop silently.
        try {
          sock.destroy()
        } catch {}
        done()
      })
      sock.setTimeout(5000, () => {
        try {
          sock.destroy()
        } catch {}
        done()
      })
    } catch {
      try {
        sock && sock.destroy()
      } catch {}
      done()
    }
  })
}

// FIFO send chain — every ingress frame flows through here. forward() opens a
// fresh socket per frame, and opencode dispatches plugin `event` hooks WITHOUT
// awaiting them (`void hook.event(...)`, packages/opencode/src/plugin/index.ts),
// so two in-flight frames could otherwise flush out of order. Order matters:
// the sidecar must see a child's `session.created` before that child's own
// busy/idle churn to know it's a subagent (issue #670). Hook bodies DO start
// synchronously in event order, so chaining each send onto the previous one
// preserves bus order end-to-end. forward() never rejects → the chain can't wedge.
//
// summaryPromise (idle frames only): the turn-summary fetch result, awaited
// INSIDE the chain step — never before enqueueing. Awaiting it in the hook body
// instead would let a new turn's `busy` frame overtake the still-fetching idle
// frame, and the sidecar would see busy→idle and fire a spurious "finished".
// The promise never rejects and self-times-out (fetchIdleSummary), so it can't
// wedge the chain.
const ingressState = globalThis[Symbol.for("ctrlx.opencode.ingress")] ??= {
  sequence: 0,
  pending: Promise.resolve(),
}
function enqueue(event, context, summaryPromise, sequence) {
  const ordered = { ...event, sourceSequence: sequence ?? ++ingressState.sequence }
  ingressState.pending = ingressState.pending.then(async () => {
    let payload = ordered
    if (summaryPromise) {
      const summary = await summaryPromise
      // Copy — the same event object is dispatched to every subscribed plugin.
      if (summary) payload = { ...ordered, properties: { ...(event.properties || {}), ctrlxSummary: summary } }
    }
    return forward(payload, context)
  })
  return ingressState.pending
}

// --- Turn summaries -----------------------------------------------------------
// opencode's idle events carry no text, so at turn end the bridge fetches the
// session's messages via the in-process SDK client (works even though the
// server listens on a unix socket — the client dispatches in-process) and
// attaches the last assistant message's visible text to the idle frame as
// properties.ctrlxSummary. The sidecar surfaces it as doneWorking's summary
// and the notification body, matching Claude Code's lastAssistantMessage.
//
// BUSY_IDS gates the fetch to real turn ends (a session-switch idle has no new
// text worth fetching); CHILD_IDS skips task-tool subagent idles, whose
// lifecycle the sidecar drops anyway (issue #670). Both mirror the sidecar's
// WORKING/CHILD tracking — kept bridge-side purely to avoid pointless fetches.
const CHILD_IDS = new Set()
const BUSY_IDS = new Set()
const ASSISTANTS = new Map()
const SUMMARY_MAX = 300
const SUMMARY_TIMEOUT_MS = 2000

/** The last assistant message's visible text, trimmed for a notification body. */
function lastAssistantText(entries) {
  if (!Array.isArray(entries)) return undefined
  for (let i = entries.length - 1; i >= 0; i--) {
    const entry = entries[i]
    if (!entry || !entry.info || entry.info.role !== "assistant") continue
    const text = (Array.isArray(entry.parts) ? entry.parts : [])
      .filter((p) => p && p.type === "text" && typeof p.text === "string" && !p.synthetic && !p.ignored)
      .map((p) => p.text)
      .join("\n")
      .trim()
    if (text) return text.length > SUMMARY_MAX ? `${text.slice(0, SUMMARY_MAX - 3)}…` : text
    return undefined // last assistant message had no text (e.g. pure tool call)
  }
  return undefined
}

/** Resolves to the session's summary text, undefined on any failure. Never rejects. */
async function fetchIdleSummary(client, sessionID) {
  if (!client || !client.session || typeof client.session.messages !== "function") return undefined
  try {
    const res = await Promise.race([
      client.session.messages({ path: { id: sessionID } }),
      new Promise((resolve) => setTimeout(resolve, SUMMARY_TIMEOUT_MS)),
    ])
    if (!res) return undefined // timeout
    // hey-api clients wrap the body in {data}; tolerate a bare array too.
    return lastAssistantText(Array.isArray(res) ? res : res.data)
  } catch {
    return undefined // summaries are best-effort — never break the idle frame
  }
}

// --- OTLP telemetry (issue #617) ----------------------------------------------
// opencode has no usable native OTEL export, but this bridge already sees every
// `message.updated` on the event bus — and a completed AssistantMessage carries
// everything CtrlX's meter surfaces (tokens, cost, model, latency). Emit ONE
// OTLP/JSON log record per completed assistant message, straight to CtrlX's
// loopback receiver (`POST /v1/logs`, plain fetch — no SDK, no third-party
// plugin, no user-set OPENCODE_* env vars). This never goes through the ingress
// socket: telemetry is the OTLP channel, and message.updated fires on every
// streaming metadata change — far too chatty to forward.
//
// The attribute keys mirror Claude Code's `api_request` vocabulary exactly, so
// the host aggregates them with the same additive per-message semantics (the
// manifest's `otlp` declaration maps the `opencode.` namespace onto it).
// `session.id` is opencode's OWN session id (`info.sessionID`, "ses_…"): the
// host stamps a pane's telemetry join key from the sessionID the sidecar
// reports in its PluginEvents, and for every real opencode event that IS the
// opencode session id — the pane id is only reported by the synthetic launch
// frame, before any turn. Stamping the pane id here would therefore join only
// until the first turn's `session.status busy` re-stamps the key, and never
// again. Bonus: the meter follows the ACTIVE opencode session in the pane, and
// switching sessions resets the visible meter exactly like Claude's `/clear`
// (the receiver keeps each session's running totals, so switching back
// restores them on the next completed message).

// Assistant-message ids already exported, so a post-completion re-emit of
// `message.updated` can't double-count a turn. Bounded FIFO (Sets iterate in
// insertion order).
const OTLP_EMITTED = new Set()
const OTLP_EMITTED_CAP = 512

function emitTelemetry(info, context) {
  if (!OTLP_ENDPOINT || !context.TMUX_PANE) return
  if (!info || info.role !== "assistant") return
  // `time.completed` ONLY (live-verified as the final-tally signal). Emission
  // is deduped by message id, so a broader trigger (e.g. `finish`) that could
  // fire before the final token/cost tally would freeze this message's
  // contribution at the early values forever.
  const completed = info.time && info.time.completed
  if (!completed || !info.id || OTLP_EMITTED.has(info.id)) return
  // opencode's session id — the join key (see the header comment). The pane-id
  // fallback covers a hypothetical message without one; such records only join
  // before the first turn.
  const sessionID = info.sessionID || context.TMUX_PANE
  OTLP_EMITTED.add(info.id)
  if (OTLP_EMITTED.size > OTLP_EMITTED_CAP) {
    OTLP_EMITTED.delete(OTLP_EMITTED.values().next().value)
  }

  const tokens = info.tokens || {}
  const cache = tokens.cache || {}
  const int = (v) => (typeof v === "number" && isFinite(v) ? Math.max(0, Math.round(v)) : 0)
  const attributes = [
    { key: "event.name", value: { stringValue: "opencode.api_request" } },
    { key: "session.id", value: { stringValue: sessionID } },
    // opencode's reasoning tokens are folded into output — matching Claude's
    // api_request, where thinking tokens are billed/reported as output tokens.
    { key: "input_tokens", value: { intValue: int(tokens.input) } },
    { key: "output_tokens", value: { intValue: int(tokens.output) + int(tokens.reasoning) } },
    { key: "cache_read_tokens", value: { intValue: int(cache.read) } },
    { key: "cache_creation_tokens", value: { intValue: int(cache.write) } },
    // opencode computes cost itself (a plain number on the message).
    { key: "cost_usd", value: { doubleValue: typeof info.cost === "number" && isFinite(info.cost) ? info.cost : 0 } },
  ]
  if (info.time && typeof info.time.created === "number" && typeof info.time.completed === "number") {
    attributes.push({ key: "duration_ms", value: { intValue: int(info.time.completed - info.time.created) } })
  }
  if (info.modelID) {
    attributes.push({ key: "model", value: { stringValue: String(info.modelID) } })
  }

  const body = {
    resourceLogs: [{ scopeLogs: [{ logRecords: [{ eventName: "opencode.api_request", attributes }] }] }],
  }
  debug(`otlp api_request message=${info.id} session=${sessionID} pane=${context.TMUX_PANE}`)
  // Fire-and-forget: telemetry must never break opencode. The receiver is
  // loopback-local, so a failure means CtrlX is gone — drop silently.
  try {
    fetch(`${OTLP_ENDPOINT}/v1/logs`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    }).catch(() => {})
  } catch {
    /* fetch unavailable or sync throw — never break opencode */
  }
}

// Synthetic lifecycle frames CtrlX understands (handled by the sidecar's
// translate_event): one when opencode loads this bridge (≈ TUI start → the
// session appears as idle), one when opencode disposes it (≈ TUI quit → the
// session is removed). opencode itself emits no event on a fresh idle launch or
// on exit, so these are the bridge's own signal.
const LIFECYCLE_STARTED = { id: "ctrlx-started", type: "ctrlx.lifecycle.started", properties: {} }
const LIFECYCLE_STOPPED = { id: "ctrlx-stopped", type: "ctrlx.lifecycle.stopped", properties: {} }

function workflowBridge(client, context) {
  if (!context.TMUX_PANE || !WORKFLOW_DIR || !path.isAbsolute(WORKFLOW_DIR)) return undefined
  const sessions = new Map()
  let pending = Promise.resolve()
  const data = res => res?.data
  const call = (method, args) => method.call(client.session, { ...args, signal: AbortSignal.timeout(3000) })
  const enqueueWork = operation => {
    pending = pending.then(operation).catch(error => debug(`workflow: ${String(error)}`))
    return pending
  }
  const text = parts => (Array.isArray(parts) ? parts : [])
    .filter(p => p?.type === "text" && !p.synthetic && !p.ignored && typeof p.text === "string")
    .map(p => p.text).join("\n")
  const stamp = value => new Date(value).toISOString()
  function append(state, entry) {
    fs.appendFileSync(state.file, JSON.stringify(entry) + "\n", { mode: 0o600 })
  }
  async function session(id) {
    if (!/^ses_[A-Za-z0-9]+$/.test(id)) return undefined
    const info = data(await call(client.session.get, { path: { id } }))
    if (!info || info.id !== id || info.parentID) return undefined
    if (!sessions.has(id)) {
      fs.mkdirSync(WORKFLOW_DIR, { recursive: true, mode: 0o700 })
      const file = path.join(WORKFLOW_DIR, `${id}-${context.OPENCODE_RUN_ID}.jsonl`)
      fs.writeFileSync(file, JSON.stringify({ type: "session", id, version: 1 }) + "\n", { flag: "wx", mode: 0o600 })
      sessions.set(id, { file, prepared: new Map(), users: new Set(), completed: new Set() })
    }
    return sessions.get(id)
  }
  async function commit(sid, id) {
    const state = sessions.get(sid)
    const prepared = state?.prepared.get(id)
    if (!prepared || state.users.has(id)) return
    // chat.message runs before persistence and before other plugins may edit
    // the prompt. Read back the committed SDK record after this hook returns.
    let entry
    for (let attempt = 0; attempt < 30; attempt++) {
      entry = data(await call(client.session.message, { path: { id: sid, messageID: id } }))
      if (entry?.info?.id === id && entry.info.role === "user" && entry.parts?.length >= prepared.length) break
      entry = undefined
      await new Promise(resolve => setTimeout(resolve, 50))
    }
    if (!entry || entry.info.sessionID !== sid || !text(entry.parts)) return
    const content = text(entry.parts)
    append(state, { type: "user", id, sessionId: sid, timestamp: stamp(entry.info.time.created), content })
    state.users.add(id)
    state.prepared.delete(id)
  }
  async function prepare(input, output) {
    const sid = input.sessionID
    const id = output.message?.id
    if (!/^msg_[A-Za-z0-9]+$/.test(id ?? "")) return
    const state = await session(sid)
    if (!state || state.prepared.has(id) || state.users.has(id) || !text(output.parts)) return
    state.prepared.set(id, output.parts)
    // Receipt first: the Host blocks completion until the committed SDK row
    // below confirms the exact input. Never await that row inside chat.message,
    // which OpenCode invokes before it can persist the user message.
    await enqueue({ type: "ctrlx.workflow.submitted", properties: { sessionID: sid, nativeTurnID: id, transcriptPath: state.file, text: text(output.parts) } }, context)
    enqueueWork(() => commit(sid, id))
  }
  async function settle(sid, expected, sequence) {
    const state = sessions.get(sid)
    if (!state || !expected) return
    const entries = data(await call(client.session.messages, { path: { id: sid } }))
    if (!Array.isArray(entries)) return
    const end = entries.findIndex(e => e?.info?.id === expected.id && e.info.parentID === expected.parentID)
    if (end < 0) return
    const isExplicit = entry => entry?.info?.role === "user" && Boolean(text(entry.parts))
    let start = end
    while (start >= 0 && !isExplicit(entries[start])) start--
    const user = entries[start]
    if (!user || !state.users.has(user.info.id) || state.completed.has(user.info.id)) return
    let next = start + 1
    while (next < entries.length && !isExplicit(entries[next])) next++
    const turn = entries.slice(start, next)
    const parents = new Set(turn.filter(e => e.info?.role === "user").map(e => e.info.id))
    const last = turn.filter(e => e.info?.role === "assistant" && parents.has(e.info.parentID)).at(-1)
    if (last?.info?.id !== expected.id) return
    if (!last?.info?.time?.completed || (!last.info.error && (!last.info.finish || last.info.finish === "tool-calls"))) return
    const statuses = data(await call(client.session.status, {}))
    if (!statuses || (next === entries.length && statuses[sid] && statuses[sid].type !== "idle")) return
    const children = data(await call(client.session.children, { path: { id: sid } }))
    if (!Array.isArray(children) || children.some(child => statuses[child.id] && statuses[child.id].type !== "idle")) return
    // A subsequent explicit input is a different turn, so it must not erase
    // this observed end. Within the same turn, retries still hold completion.
    const current = data(await call(client.session.status, {}))
    if (!current || (next === entries.length && current[sid] && current[sid].type !== "idle")
        || children.some(child => current[child.id] && current[child.id].type !== "idle")) return
    const error = last.info.error
    const content = error ? error.data?.message || error.message || error.name || "OpenCode failed" : text(last.parts)
    const status = error ? "failed" : "succeeded"
    append(state, { type: "result", id: last.info.id, sessionId: sid, parentId: user.info.id, timestamp: stamp(last.info.time.completed), status, content })
    state.completed.add(user.info.id)
    await enqueue({ type: "ctrlx.workflow.completed", properties: { sessionID: sid, nativeTurnID: user.info.id, transcriptPath: state.file, text: content, status } }, context, undefined, sequence)
  }
  return {
    message: prepare,
    committed: info => { if (info?.role === "user") enqueueWork(() => commit(info.sessionID, info.id)) },
    activity: (input, parentId) => {
      enqueueWork(async () => {
        const state = sessions.get(input.sessionID)
        if (!state?.users.has(parentId) || typeof input.callID !== "string" || typeof input.tool !== "string") return
        append(state, { type: "activity", id: input.callID, parentId, sessionId: input.sessionID, content: input.tool, timestamp: new Date().toISOString() })
      })
    },
    idle: id => {
      const expected = ASSISTANTS.get(id)
      const sequence = ++ingressState.sequence
      enqueueWork(() => settle(id, expected, sequence))
    },
    flush: () => pending,
  }
}

function createRootSessionTracker() {
  let activeID = null
  let state = "unknown" // "unknown" | "switching" | "verified"
  let epoch = 0
  let onChange = null
  const retired = new Set()
  const isValidID = (id) => typeof id === "string" && /^ses_[A-Za-z0-9]+$/.test(id)
  const notify = () => {
    if (typeof onChange === "function") {
      try { onChange({ activeID, state, epoch }) } catch {}
    }
  }
  return {
    setListener(fn) {
      onChange = fn
      notify()
    },
    noteChild(id) {
      if (!id) return
      CHILD_IDS.add(id)
      if (activeID === id) {
        activeID = null
        state = "unknown"
        epoch++
        notify()
      }
    },
    activate(id, options = {}) {
      if (!isValidID(id) || CHILD_IDS.has(id)) return
      const explicit = !!options.explicit
      if (explicit) {
        retired.delete(id)
      } else if (retired.has(id)) {
        // Background progress/retry from a previously retired root must NOT
        // reclaim control after a newer root was created or explicitly selected.
        return
      }
      if (activeID === id && state === "verified") {
        // Still notify so a control server that failed a previous disk publish
        // can retry writing the current snapshot once the filesystem recovers.
        notify()
        return
      }
      if (activeID && activeID !== id) retired.add(activeID)
      activeID = id
      state = "verified"
      epoch++
      notify()
    },
    clearIfCurrent(id) {
      if (id && activeID === id) {
        retired.add(id)
        activeID = null
        state = "switching"
        epoch++
        notify()
      }
    },
    invalidate() {
      if (activeID) retired.add(activeID)
      activeID = null
      state = "switching"
      epoch++
      notify()
    },
    snapshot() {
      return { activeID, state, epoch }
    },
  }
}

function startControlServer(client, context, sessionTracker) {
  if (!context.TMUX_PANE || typeof process.getuid !== "function") return undefined
  if (!client?.session || typeof client.session.get !== "function" || typeof client.session.update !== "function") {
    return undefined
  }
  const uid = process.getuid()
  const ctlDir = path.join("/tmp", `ctrlx-agent-ctl-${uid}`)
  const sockPath = path.join(ctlDir, `opencode-${process.pid}.sock`)
  const statePath = path.join(ctlDir, `opencode-${process.pid}.state.json`)
  let publishedEpoch = -1
  const unlinkStateFile = () => {
    try {
      const existingState = fs.lstatSync(statePath)
      const isSafeFile =
        typeof existingState.isFile === "function"
          ? existingState.isFile()
          : !existingState.isSocket?.()
      if (existingState.uid === uid && isSafeFile) fs.unlinkSync(statePath)
    } catch {}
  }
  const writeStateFile = (snap) => {
    const targetEpoch = snap?.epoch ?? 0
    if (publishedEpoch === targetEpoch) return true
    const tmpPath = `${statePath}.tmp.${randomUUID()}`
    try {
      const payload = JSON.stringify({
        pid: process.pid,
        runID: context.OPENCODE_RUN_ID || "",
        state: snap?.state || "unknown",
        sessionID: snap?.activeID || null,
        epoch: targetEpoch,
      })
      fs.writeFileSync(tmpPath, payload, { mode: 0o600 })
      try { fs.chmodSync(tmpPath, 0o600) } catch {}
      fs.renameSync(tmpPath, statePath)
      publishedEpoch = targetEpoch
      return true
    } catch {
      try { fs.unlinkSync(tmpPath) } catch {}
      // Never leave an earlier verified session snapshot on disk after a failed
      // transition: revoke the stale file so Host fails closed until republished.
      unlinkStateFile()
      publishedEpoch = -1
      return false
    }
  }
  try {
    fs.mkdirSync(ctlDir, { recursive: true, mode: 0o700 })
    const dirStat = fs.lstatSync(ctlDir)
    if (dirStat.uid !== uid || (dirStat.mode & 0o077) !== 0 || !dirStat.isDirectory()) return undefined
    try {
      const existing = fs.lstatSync(sockPath)
      if (existing.uid === uid && existing.isSocket()) fs.unlinkSync(sockPath)
    } catch {}
    unlinkStateFile()
  } catch {
    return undefined
  }
  sessionTracker?.setListener(writeStateFile)

  const unwrap = (res) => (res && typeof res === "object" && "data" in res ? res.data : res)
  const validTitle = (title) =>
    typeof title === "string" &&
    title.length > 0 &&
    title.length <= 200 &&
    Buffer.byteLength(title, "utf8") <= 1000 &&
    !/[\x00-\x1f\x7f]/.test(title)

  const handleRequest = async (req) => {
    if (!req || typeof req !== "object") {
      return { state: "rejected", issue: "Invalid control request." }
    }
    if (req.action === "active") {
      const snap = sessionTracker ? sessionTracker.snapshot() : { activeID: null, state: "unknown", epoch: 0 }
      const stateFilePublished = writeStateFile(snap)
      return {
        state: snap.state,
        sessionID: snap.activeID || undefined,
        epoch: snap.epoch,
        stateFilePublished,
      }
    }
    const sid = req.sessionID
    if (typeof sid !== "string" || !/^ses_[A-Za-z0-9]+$/.test(sid)) {
      return { state: "notSent", fallbackEligible: false, issue: "Invalid OpenCode session ID." }
    }
    if (req.action === "get") {
      const info = unwrap(await client.session.get({ path: { id: sid } }))
      if (!info || info.id !== sid || info.parentID) {
        if (info?.parentID) sessionTracker?.noteChild(sid)
        return { state: "notSent", fallbackEligible: false, issue: "OpenCode session not found." }
      }
      return { state: "ok", sessionID: info.id, title: info.title || "" }
    }
    if (req.action === "rename") {
      if (!validTitle(req.title)) {
        return { state: "rejected", issue: "Invalid conversation title." }
      }
      const snapBefore = sessionTracker ? sessionTracker.snapshot() : { activeID: null, state: "unknown", epoch: 0 }
      if (snapBefore.state !== "verified" || snapBefore.activeID !== sid || CHILD_IDS.has(sid)) {
        return { state: "notSent", fallbackEligible: false, issue: "The active OpenCode session changed or could not be verified." }
      }
      const before = unwrap(await client.session.get({ path: { id: sid } }))
      if (!before || before.id !== sid || before.parentID) {
        if (before?.parentID) sessionTracker?.noteChild(sid)
        return { state: "notSent", fallbackEligible: false, issue: "The active OpenCode session could not be verified." }
      }
      const snapAfter = sessionTracker ? sessionTracker.snapshot() : { activeID: null, state: "unknown", epoch: 0 }
      if (snapAfter.state !== "verified" || snapAfter.activeID !== sid || snapAfter.epoch !== snapBefore.epoch || CHILD_IDS.has(sid)) {
        return { state: "notSent", fallbackEligible: false, issue: "The active OpenCode session changed before renaming." }
      }
      await client.session.update({ path: { id: sid }, body: { title: req.title } })
      const after = unwrap(await client.session.get({ path: { id: sid } }))
      if (after && after.id === sid && after.title === req.title) {
        return { state: "applied", title: req.title }
      }
      return { state: "uncertain", issue: "OpenCode did not confirm the updated session title." }
    }
    return { state: "unsupported", issue: "Unsupported OpenCode control action." }
  }

  const server = net.createServer((conn) => {
    let buf = ""
    let responded = false
    const reply = (obj) => {
      if (responded) return
      responded = true
      try {
        conn.end(JSON.stringify(obj) + "\n")
      } catch {}
    }
    conn.setTimeout(5000, () => {
      reply({ state: "uncertain", issue: "OpenCode control request timed out." })
      try { conn.destroy() } catch {}
    })
    conn.on("data", (chunk) => {
      if (responded) return
      buf += chunk.toString("utf8")
      if (buf.length > 8192) {
        reply({ state: "rejected", issue: "Control request too large." })
        return
      }
      const nl = buf.indexOf("\n")
      if (nl < 0) return
      let req
      try {
        req = JSON.parse(buf.slice(0, nl))
      } catch {
        reply({ state: "rejected", issue: "Malformed control JSON." })
        return
      }
      Promise.resolve(handleRequest(req))
        .then(reply)
        .catch((err) => reply({ state: "uncertain", issue: String(err?.message || err) }))
    })
    conn.on("error", () => { try { conn.destroy() } catch {} })
  })

  try {
    server.listen(sockPath, () => {
      try { fs.chmodSync(sockPath, 0o600) } catch {}
    })
    server.on("error", () => {})
  } catch {
    return undefined
  }

  return {
    close: () => {
      try { server.close() } catch {}
      try { fs.unlinkSync(sockPath) } catch {}
      try { fs.unlinkSync(statePath) } catch {}
    },
  }
}

export const CtrlXMonitor = async ({ client, serverUrl, directory, worktree, project }) => {
  // Captured once per opencode process. TMUX_PANE is how CtrlX routes the
  // event to the right pane; serverUrl lets the sidecar answer permission
  // prompts via opencode's HTTP API; the directory seeds the project name.
  const tmuxPane = process.env.TMUX_PANE || ""
  const serverURLString = serverUrl ? String(serverUrl.origin || serverUrl) : ""
  const projectDir = directory || worktree || project?.worktree || ""

  const context = {
    TMUX_PANE: tmuxPane,
    OPENCODE_RUN_ID: randomUUID(),
    CTRLX_SESSION_SELECTION: "1",
  }
  if (WORKFLOW_DIR && path.isAbsolute(WORKFLOW_DIR)) {
    context.CTRLX_INGRESS_ACK = "1"
    context.CTRLX_WORKFLOW_VERSION = "1"
  }
  if (serverURLString) context.OPENCODE_SERVER_URL = serverURLString
  if (projectDir) context.OPENCODE_PROJECT_DIR = projectDir
  const workflow = workflowBridge(client, context)
  const rootTracker = createRootSessionTracker()
  const controlServer = startControlServer(client, context, rootTracker)

  debug(`bridge loaded sock=${SOCKET_PATH} id=${PLUGIN_ID} pane=${tmuxPane} server=${serverURLString}`)

  // Only real turn ends (session went busy) of non-subagent sessions get a
  // summary fetch; everything else forwards the idle frame untouched.
  const maybeFetchSummary = (sid) => {
    if (!sid || CHILD_IDS.has(sid) || !BUSY_IDS.has(sid)) return undefined
    BUSY_IDS.delete(sid)
    return fetchIdleSummary(client, sid)
  }

  // Announce the session the moment opencode loads us — opencode emits nothing on
  // a fresh idle launch, so this is what makes the (idle) session appear in the
  // sidebar before the first turn. Not awaited (nothing to sequence against yet);
  // it heads the send chain, so it lands before any event frame regardless.
  enqueue(LIFECYCLE_STARTED, context)

  return {
    config: async config => {
      if (RAW_SKILLS_DIR.startsWith("__CTRLX") || !RAW_SKILLS_DIR) return
      config.skills ??= {}
      config.skills.paths ??= []
      if (!config.skills.paths.includes(RAW_SKILLS_DIR)) config.skills.paths.push(RAW_SKILLS_DIR)
    },
    "chat.message": async (input, output) => {
      if (input?.sessionID && !CHILD_IDS.has(input.sessionID)) {
        rootTracker.activate(input.sessionID, { explicit: true })
        enqueue({ type: "ctrlx.session.selected", properties: { sessionID: input.sessionID } }, context)
      }
      await workflow?.message(input, output)
    },
    "tool.execute.before": async input => { workflow?.activity(input, ASSISTANTS.get(input.sessionID)?.parentID) },
    event: async ({ event }) => {
      if (!event || typeof event.type !== "string") return
      debug(`event ${event.type}`)
      if (event.type === "message.updated") {
        const info = (event.properties || {}).info
        workflow?.committed(info)
        if (info?.role === "assistant" && info.parentID) ASSISTANTS.set(info.sessionID, { id: info.id, parentID: info.parentID })
        // Telemetry rides the OTLP channel, not the ingress socket (see
        // emitTelemetry) — message.updated is never forwarded.
        emitTelemetry((event.properties || {}).info, context)
        return
      }
      const props = event.properties || {}
      const sid = props.sessionID
      if (event.type === "session.deleted") {
        rootTracker.clearIfCurrent(props.info?.id || sid)
      }
      if (!FORWARD.has(event.type)) return

      // Turn-summary bookkeeping (see fetchIdleSummary). The fetch is KICKED OFF
      // here — capturing the messages as they stand at idle time — but its result
      // is awaited inside the send chain so frame order is preserved.
      let summaryPromise
      if (event.type === "session.created") {
        if (props.info && props.info.id) {
          if (props.info.parentID) rootTracker.noteChild(props.info.id)
          else rootTracker.activate(props.info.id, { explicit: true })
        }
      } else if (event.type === "session.updated") {
        if (props.info && props.info.id && props.info.parentID) rootTracker.noteChild(props.info.id)
      } else if (event.type === "session.deleted") {
        // Already invalidated `rootTracker` above before the `FORWARD` check;
        // still forwarded so Host clears its active control target immediately.
      } else if (event.type === "session.status") {
        const status = (props.status || {}).type
        if (sid && status === "busy") {
          BUSY_IDS.add(sid)
          rootTracker.activate(sid, { explicit: false })
        } else if (sid && status === "retry") {
          BUSY_IDS.add(sid)
          // Retry reports ongoing background turn progress; never let it
          // switch away from another already-verified root or un-retire an old root.
          if (rootTracker.snapshot().state !== "verified") {
            rootTracker.activate(sid, { explicit: false })
          }
        } else if (status === "idle") {
          summaryPromise = maybeFetchSummary(sid)
        }
      } else if (
        event.type === "permission.asked" ||
        event.type === "permission.updated" ||
        event.type === "permission.v2.asked" ||
        event.type === "question.asked" ||
        event.type === "question.v2.asked"
      ) {
        const eventSid = sid || props.session_id || (props.permission || {}).sessionID
        if (eventSid) rootTracker.activate(eventSid, { explicit: false })
      } else if (event.type === "session.idle") {
        summaryPromise = maybeFetchSummary(sid)
      } else if (event.type === "session.error" && sid) {
        BUSY_IDS.delete(sid) // errored turns end without an eligible idle
      }

      // enqueue() (not bare forward()) is what guarantees frames reach the
      // ingress socket in event order; the await additionally keeps this hook's
      // promise honest — it settles only once the frame has actually flushed.
      if ((event.type === "session.status" && props.status?.type === "idle") || event.type === "session.idle") {
        workflow?.idle(sid)
      }
      await enqueue(event, context, summaryPromise)
    },
    // opencode runs this finalizer on a graceful shutdown (the quit command,
    // `/exit`, Ctrl-C). It's the only exit signal we get — the bridge dies with
    // the process — so tell CtrlX to drop the session. Awaited (behind any
    // still-pending frames on the send chain) so opencode's shutdown waits for
    // the final "stopped" frame to land. A hard kill (SIGKILL/crash) skips
    // finalizers and so won't fire this; that's the one uncovered case.
    dispose: async () => {
      debug("dispose → lifecycle.stopped")
      try {
        rootTracker.invalidate()
        controlServer?.close()
        await workflow?.flush()
        await enqueue(LIFECYCLE_STOPPED, context)
      } catch {
        /* never throw out of dispose */
      }
    },
  }
}

export default CtrlXMonitor
