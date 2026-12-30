/**
 * CtrlX ↔ pi ingress bridge.
 *
 * This is a pi *extension* (auto-loaded from ~/.pi/agent/extensions/, TypeScript
 * via jiti — no compile step). pi exposes a first-class extension event bus, so
 * the bridge subscribes to the few lifecycle events CtrlX cares about and
 * forwards compact frames to CtrlX's Unix-domain *ingress socket*, where the
 * pi sidecar's `translate_event` maps them onto session state.
 *
 * Unlike opencode, pi fires REAL events at both ends of a session's life
 * (`session_start` on launch//new//resume, `session_shutdown` on quit — including
 * Ctrl+C/Ctrl+D/SIGTERM), so no synthetic lifecycle frames are needed.
 *
 * Two channels, do not confuse them:
 *   - Ingress socket (state)     → 4-byte big-endian length prefix + JSON body,
 *                                   snake_case top-level (plugin_id, context, payload).
 *   - OTLP receiver (telemetry)  → HTTP POST /v1/logs, OTLP/JSON. One record per
 *                                   completed assistant message (issue #617).
 *
 * The CtrlX sidecar's `install` rewrites the three placeholder tokens below
 * with the real ingress socket path, plugin id, and OTLP endpoint (pi does not
 * inherit CtrlX's env, so they must be baked in). Left un-substituted (e.g.
 * loading this file straight from the repo with `pi -e` for a smoke test) they
 * fall back to CTRLX_* env vars, then to CtrlX's default conventions.
 *
 * Marker: the string "CtrlXPiBridge" is how the sidecar's install_status
 * detects an installed copy — keep it.
 */
import net from "node:net"
import os from "node:os"
import path from "node:path"
import fs from "node:fs"
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"
import { VERSION } from "@earendil-works/pi-coding-agent"

// --- Baked-in identity (install substitutes these exact tokens) ---------------
const RAW_SOCK = "__CTRLX_INGRESS_SOCK__"
const RAW_ID = "__CTRLX_PLUGIN_ID__"
const RAW_OTLP = "__CTRLX_OTLP_ENDPOINT__"
const RAW_SKILLS_DIR = "__CTRLX_PI_SKILLS_DIR__"
const BRIDGE_VERSION = "0.2.1"
const [piMajor, piMinor] = VERSION.split(".").map(Number)
const durableSettled = piMajor === 1 && piMinor >= 7

const SOCKET_PATH = RAW_SOCK.startsWith("__CTRLX")
  ? process.env.CTRLX_INGRESS_SOCK || path.join(os.homedir(), ".ctrlx", "state", "ingress.sock")
  : RAW_SOCK
const PLUGIN_ID = RAW_ID.startsWith("__CTRLX") ? process.env.CTRLX_PLUGIN_ID || "pi" : RAW_ID
// CtrlX's loopback OTLP receiver (issue #617). Baked in at install like the
// socket path (the port is whatever the receiver actually bound that launch);
// the env fallback serves repo smoke tests. Empty → telemetry disabled.
const OTLP_ENDPOINT = RAW_OTLP.startsWith("__CTRLX")
  ? process.env.CTRLX_OTLP_ENDPOINT || ""
  : RAW_OTLP

// Optional: set CTRLX_PI_DEBUG=1 to record every event this bridge sees and
// forwards. Lands next to the sidecar's stderr.log so `ctrlx plugin logs pi`
// neighbours find it.
const DEBUG = !!process.env.CTRLX_PI_DEBUG
const DEBUG_LOG =
  process.env.CTRLX_PI_DEBUG_LOG ||
  path.join(os.homedir(), ".ctrlx", "state", "plugins", PLUGIN_ID, "logs", "bridge-debug.log")

function debug(line: string) {
  if (!DEBUG) return
  try {
    fs.mkdirSync(path.dirname(DEBUG_LOG), { recursive: true })
    fs.appendFileSync(DEBUG_LOG, `${new Date().toISOString()} ${line}\n`)
  } catch {
    /* never break pi over a debug write */
  }
}

/**
 * Write one length-prefixed frame to CtrlX's ingress socket.
 *
 * Resolves once the frame has flushed or the attempt gave up (CtrlX not
 * running / timeout) — never rejects. Event handlers fire-and-forget (ignore the
 * Promise); the `session_shutdown` handler awaits it so pi's teardown waits for
 * the final frame to land before the process exits.
 */
// Keep ordering across native /reload in the same Agent process.
const ingressState = (globalThis as any)[Symbol.for("ctrlx.pi.ingress")] ??= {
  sequence: 0,
  pending: Promise.resolve(),
}
function forward(payload: Record<string, unknown>, context: Record<string, string>): Promise<boolean> {
  const ordered = { ...payload, sourceSequence: ++ingressState.sequence }
  const receipt = ingressState.pending.then(() => sendFrame(ordered, context))
  ingressState.pending = receipt.then(() => {})
  return receipt
}

function sendFrame(payload: Record<string, unknown>, context: Record<string, string>): Promise<boolean> {
  return new Promise((resolve) => {
    if (!context.TMUX_PANE) return resolve(false) // no pane → nothing to route
    let sock: net.Socket | undefined
    let settled = false
    let acknowledged = false
    const done = () => {
      if (settled) return
      settled = true
      resolve(acknowledged)
    }
    try {
      const body = Buffer.from(JSON.stringify({ plugin_id: PLUGIN_ID, context, payload }), "utf8")
      const prefix = Buffer.allocUnsafe(4)
      prefix.writeUInt32BE(body.length, 0)

      sock = net.createConnection({ path: SOCKET_PATH })
      sock.on("connect", () => {
        sock!.write(Buffer.concat([prefix, body]), () => {
          try {
            sock!.end()
          } catch {}
        })
      })
      sock.on("data", bytes => { acknowledged ||= bytes[0] === 1 })
      sock.on("close", done) // frame flushed + server hung up
      sock.on("error", () => {
        // CtrlX not running / socket gone — drop silently.
        try {
          sock!.destroy()
        } catch {}
        done()
      })
      sock.setTimeout(5000, () => {
        try {
          sock!.destroy()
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

/** The last assistant message's visible text, trimmed for a notification body. */
function summarize(messages: any[] | undefined): string | undefined {
  if (!Array.isArray(messages)) return undefined
  for (let i = messages.length - 1; i >= 0; i--) {
    const m = messages[i]
    if (!m || m.role !== "assistant") continue
    const text = (Array.isArray(m.content) ? m.content : [])
      .filter((part: any) => part && part.type === "text" && typeof part.text === "string")
      .map((part: any) => part.text)
      .join("\n")
      .trim()
    if (text) return text.length > 300 ? `${text.slice(0, 297)}…` : text
    return undefined // last assistant message had no text (e.g. pure tool call)
  }
  return undefined
}

// --- OTLP telemetry (issue #617) ----------------------------------------------
// pi's `message_end` fires once per finalized message, and an assistant message
// carries everything CtrlX's meter surfaces (tokens, cost, model). Emit ONE
// OTLP/JSON log record per assistant message, straight to CtrlX's loopback
// receiver (`POST /v1/logs`, plain fetch — no SDK). This never rides the ingress
// socket: telemetry is the OTLP channel.
//
// The attribute keys mirror Claude Code's `api_request` vocabulary exactly, so
// the host aggregates them with the same additive per-message semantics (the
// manifest's `otlp` declaration maps the `pi.` namespace onto it). `session.id`
// is pi's session UUID — the same id the sidecar reports in its PluginEvents,
// which is what the host uses to stamp the pane's telemetry join key. pi has no
// separate reasoning-token count: thinking output is already inside
// `usage.output` (Claude's convention — thinking bills as output).
//
// Dedup by message id: pi fires `message_end` once per finalized message today,
// but if it ever re-fired for the same message (retry/edit/re-render) the meter
// would double-count its tokens (additive per-session semantics). A bounded FIFO
// Set of seen ids guards against that, matching the opencode bridge's guarantee.
// A message with no id can't be deduped — emit it rather than drop telemetry.
const OTLP_EMITTED = new Set<string>()
const OTLP_EMITTED_CAP = 512

function emitTelemetry(
  message: any,
  sessionID: string,
  paneID: string,
  durationMs: number | undefined,
) {
  if (!OTLP_ENDPOINT || !paneID) return
  if (!message || message.role !== "assistant") return
  const id = typeof message.id === "string" ? message.id : undefined
  if (id) {
    if (OTLP_EMITTED.has(id)) return
    OTLP_EMITTED.add(id)
    if (OTLP_EMITTED.size > OTLP_EMITTED_CAP) {
      OTLP_EMITTED.delete(OTLP_EMITTED.values().next().value as string)
    }
  }
  const usage = message.usage || {}
  const cost = usage.cost || {}
  const int = (v: unknown) =>
    typeof v === "number" && isFinite(v) ? Math.max(0, Math.round(v)) : 0

  const attributes: any[] = [
    { key: "event.name", value: { stringValue: `${PLUGIN_ID}.api_request` } },
    { key: "session.id", value: { stringValue: sessionID } },
    { key: "input_tokens", value: { intValue: int(usage.input) } },
    { key: "output_tokens", value: { intValue: int(usage.output) } },
    { key: "cache_read_tokens", value: { intValue: int(usage.cacheRead) } },
    { key: "cache_creation_tokens", value: { intValue: int(usage.cacheWrite) } },
    { key: "cost_usd", value: { doubleValue: typeof cost.total === "number" && isFinite(cost.total) ? cost.total : 0 } },
  ]
  if (typeof durationMs === "number" && durationMs >= 0) {
    attributes.push({ key: "duration_ms", value: { intValue: Math.round(durationMs) } })
  }
  if (message.model) {
    attributes.push({ key: "model", value: { stringValue: String(message.model) } })
  }

  const body = {
    resourceLogs: [{ scopeLogs: [{ logRecords: [{ eventName: `${PLUGIN_ID}.api_request`, attributes }] }] }],
  }
  debug(`otlp api_request session=${sessionID} in=${int(usage.input)} out=${int(usage.output)}`)
  // Fire-and-forget: telemetry must never break pi. The receiver is
  // loopback-local, so a failure means CtrlX is gone — drop silently.
  try {
    fetch(`${OTLP_ENDPOINT}/v1/logs`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    }).catch(() => {})
  } catch {
    /* fetch unavailable or sync throw — never break pi */
  }
}

export default function CtrlXPiBridge(pi: ExtensionAPI) {
  // Captured once per pi process. TMUX_PANE is how CtrlX routes events to the
  // right pane; without it (pi outside a CtrlX-managed tmux pane) every
  // forward is a no-op.
  const tmuxPane = process.env.TMUX_PANE || ""

  // Streaming start time of the in-flight assistant message, for the OTLP
  // duration_ms attribute. pi streams one assistant message at a time, so a
  // single slot suffices; message_start → message_end brackets one model call.
  let assistantStartedAt: number | undefined

  const contextFor = (ctx: any): Record<string, string> => {
    const context: Record<string, string> = { TMUX_PANE: tmuxPane, CTRLX_INGRESS_ACK: "1", CTRLX_WORKFLOW_VERSION: durableSettled ? "1" : "0" }
    try {
      if (ctx && typeof ctx.cwd === "string" && ctx.cwd) context.PI_PROJECT_DIR = ctx.cwd
    } catch {}
    return context
  }

  const sessionIdOf = (ctx: any): string => {
    try {
      const id = ctx?.sessionManager?.getSessionId?.()
      if (typeof id === "string" && id) return id
    } catch {}
    return tmuxPane || "unknown"
  }

  const currentInput = (ctx: any): any => {
    const entries = ctx.sessionManager.getBranch()
    return [...entries].reverse().find((entry: any) => entry.type === "message" && entry.message?.role === "user")
  }
  const textOf = (message: any): string => {
    if (typeof message?.content === "string") return message.content
    const parts = message?.content ?? []
    const images = message?.role === "user" ? parts.filter((part: any) => part.type === "image").map((_: any, index: number) => `[Image #${index + 1}]`).join(" ") : ""
    return images + parts.filter((part: any) => part.type === "text").map((part: any) => part.text).join("\n")
  }
  const startup = (): { arguments: string[], complete: boolean } => {
    const values = new Set(["--provider", "--model", "--thinking", "--tools", "--extension", "--skill", "--prompt-template", "--theme", "--agent-dir", "--session-dir"])
    const flags = new Set(["--no-tools", "--no-skills", "--no-prompt-templates", "--no-themes"])
    const aliases: Record<string, string> = { "-e": "--extension", "-c": "--continue", "-r": "--resume", "-n": "--name" }
    const ignoredValues = new Set(["--session", "--session-id", "--fork", "--name"])
    const ignoredFlags = new Set(["--continue", "--resume"])
    const source = process.argv.slice(2)
    const args: string[] = []
    let complete = true
    for (let i = 0; i < source.length; i++) {
      const [rawKey, inline] = source[i].split(/=(.*)/s, 2)
      const key = aliases[rawKey] ?? rawKey
      if (key === "--") break
      if (!key.startsWith("-")) continue // positional prompts never become launch metadata
      if (ignoredValues.has(key)) { if (inline === undefined) i++; continue }
      if (ignoredFlags.has(key)) continue
      if (flags.has(key)) { args.push(key); continue }
      if (!values.has(key)) { complete = false; continue }
      const value = inline ?? source[++i]
      if (!value || value.length > 4096 || /[\x00-\x1f]/.test(value)) { complete = false; continue }
      const resource = ["--extension", "--skill", "--prompt-template", "--theme", "--agent-dir", "--session-dir"].includes(key)
      // Only local resources have a stable inherited path. Do not turn a
      // package/URL specifier into a different filesystem resource.
      if (resource && /^[a-z][a-z0-9+.-]*:/i.test(value)) { complete = false; continue }
      const expanded = value === "~" ? os.homedir() : value.startsWith("~/") ? path.join(os.homedir(), value.slice(2)) : value
      args.push(key, resource ? path.resolve(expanded) : value)
    }
    return { arguments: args, complete }
  }
  let submittedID: string | undefined
  const submitCurrent = async (ctx: any) => {
    const input = currentInput(ctx)
    const transcriptPath = ctx.sessionManager.getSessionFile()
    if (!input || input.id === submittedID || !transcriptPath) return
    const accepted = await forward({ type: "submitted", sessionId: sessionIdOf(ctx), nativeTurnID: input.id, transcriptPath, input: textOf(input.message) }, contextFor(ctx))
    if (accepted) submittedID = input.id
  }

  debug(`bridge loaded sock=${SOCKET_PATH} id=${PLUGIN_ID} pane=${tmuxPane} otlp=${OTLP_ENDPOINT || "(off)"}`)

  // Session appears (idle) the moment a session starts — on launch, /new,
  // /resume, and /fork alike. pi fires this natively; the sidecar maps it to
  // AgentState.idle and stamps the pane↔session mapping.
  pi.on("session_start", async (event: any, ctx: any) => {
    try {
      submittedID = undefined
      pi.appendEntry("ctrlx.launch", { ...startup(), bridgeVersion: BRIDGE_VERSION })
      debug(`session_start reason=${event?.reason}`)
      forward(
        { type: "session_start", sessionId: sessionIdOf(ctx), reason: event?.reason },
        contextFor(ctx),
      )
    } catch {}
  })

  // One user prompt = one agent loop. Start → working.
  pi.on("agent_start", async (_event: any, ctx: any) => {
    try {
      forward({ type: "agent_start", sessionId: sessionIdOf(ctx) }, contextFor(ctx))
    } catch {}
  })

  // Older Pi versions still receive the existing monitoring behavior; they do
  // not advertise automation without the durable settled event.
  pi.on("agent_end", async (event: any, ctx: any) => {
    if (durableSettled) return
    const last = [...(event.messages ?? [])].reverse().find((message: any) => message.role === "assistant")
    await forward({ type: "agent_end", sessionId: sessionIdOf(ctx), summary: summarize(event.messages), stopReason: last?.stopReason, errorMessage: last?.errorMessage }, contextFor(ctx))
  })

  // Loop finished (clean, error, or user-aborted) → doneWorking + attention.
  pi.on("agent_settled", async (event: any, ctx: any) => {
    try {
      await submitCurrent(ctx)
      const input = currentInput(ctx)
      const transcriptPath = ctx.sessionManager.getSessionFile()
      const entries = ctx.sessionManager.getBranch()
      const inputIndex = entries.findIndex((entry: any) => entry.id === input?.id)
      const messages = entries.slice(inputIndex + 1).filter((entry: any) => entry.type === "message").map((entry: any) => entry.message)
      const last = Array.isArray(messages)
        ? [...messages].reverse().find((m: any) => m && m.role === "assistant")
        : undefined
      const failed = event.aborted || !last || ["error", "aborted", "length"].includes(last.stopReason)
      const answer = failed ? (last?.errorMessage || (event.aborted ? "Interrupted" : "pi ended without a final answer.")) : textOf(last)
      if (input && transcriptPath) {
        pi.appendEntry("ctrlx.turn_end", { nativeTurnID: input.id, outcome: failed ? "failed" : "succeeded", text: answer })
      }
      await forward(
        {
          type: "agent_end",
          sessionId: sessionIdOf(ctx),
          summary: summarize(messages),
          stopReason: failed ? (event.aborted ? "aborted" : "error") : "stop",
          errorMessage: typeof last?.errorMessage === "string" ? last.errorMessage : undefined,
          nativeTurnID: input?.id,
          transcriptPath,
          answer,
        },
        contextFor(ctx),
      )
    } catch {}
  })

  // Telemetry: bracket each streamed assistant message for duration, then emit
  // one OTLP record when it finalizes. Never forwarded to the ingress socket.
  pi.on("message_start", async (event: any, _ctx: any) => {
    try {
      if (event?.message?.role === "assistant") {
        // turn_start precedes the first user entry; user message_end precedes
        // persistence. Assistant start is the first durable submission boundary.
        await submitCurrent(_ctx)
        assistantStartedAt = Date.now()
      }
    } catch {}
  })

  pi.on("message_end", async (event: any, ctx: any) => {
    try {
      const message = event?.message
      if (!message || message.role !== "assistant") return
      const duration = assistantStartedAt !== undefined ? Date.now() - assistantStartedAt : undefined
      assistantStartedAt = undefined
      emitTelemetry(message, sessionIdOf(ctx), tmuxPane, duration)
    } catch {}
  })

  // pi runs this on every session teardown: quit (Ctrl+C, Ctrl+D, SIGHUP,
  // SIGTERM, /exit) AND session replacement (/new, /resume, /fork, /reload).
  // Forward the reason; the sidecar ends the CtrlX session only for "quit" —
  // for replacements a fresh session_start follows immediately and re-stamps the
  // pane. Awaited so pi's shutdown waits for the final frame to flush. A hard
  // SIGKILL skips handlers and the session lingers until the host reconciles.
  pi.on("session_shutdown", async (event: any, ctx: any) => {
    try {
      debug(`session_shutdown reason=${event?.reason}`)
      await forward(
        { type: "session_shutdown", sessionId: sessionIdOf(ctx), reason: event?.reason },
        contextFor(ctx),
      )
    } catch {
      /* never throw out of shutdown */
    }
  })
}
