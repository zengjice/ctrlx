import assert from "node:assert/strict"
import { test } from "node:test"
import fs from "node:fs/promises"
import net from "node:net"
import path from "node:path"
import { pathToFileURL } from "node:url"

const source = new URL("../opencode-bridge/ctrlx.js", import.meta.url)
let instance = 0
async function fixture(t) {
  const root = await fs.mkdtemp("/tmp/ctrlx-oc-")
  const frames = []
  const socket = path.join(root, "ingress.sock")
  const server = net.createServer(connection => {
    let buffer = Buffer.alloc(0)
    connection.on("data", chunk => {
      buffer = Buffer.concat([buffer, chunk])
      if (buffer.length < 4 || buffer.length < 4 + buffer.readUInt32BE(0)) return
      frames.push(JSON.parse(buffer.subarray(4).toString()))
      connection.end(Buffer.from([1]))
    })
  })
  await new Promise(resolve => server.listen(socket, resolve))
  const bridgePath = path.join(root, "bridge.mjs")
  await fs.copyFile(source, bridgePath)
  Object.assign(process.env, { CTRLX_INGRESS_SOCK: socket, CTRLX_OPENCODE_WORKFLOW_DIR: path.join(root, "journal"), TMUX_PANE: "%98" })
  const entries = []
  let statuses = {}
  let children = []
  let parentID
  const sdk = {
    get: async ({ path: { id } }) => ({ data: { id, parentID } }),
    message: async ({ path: { messageID } }) => ({ data: entries.find(e => e.info.id === messageID) }),
    messages: async () => ({ data: [...entries] }),
    status: async () => ({ data: { ...statuses } }),
    children: async () => ({ data: children }),
  }
  const { CtrlXMonitor } = await import(pathToFileURL(bridgePath).href + `?${++instance}`)
  const hooks = await CtrlXMonitor({ client: { session: sdk } })
  t.after(async () => {
    await hooks.dispose()
    await new Promise(resolve => server.close(resolve))
    await fs.rm(root, { recursive: true, force: true })
  })
  const event = (type, properties) => hooks.event({ event: { type, properties } })
  const user = (id, content, synthetic = false) => ({ info: { id, role: "user", sessionID: "ses_root", time: { created: Date.now() } }, parts: [{ type: "text", text: content, synthetic }] })
  const assistant = (id, parentID, content, extra = {}) => ({ info: { id, parentID, role: "assistant", sessionID: "ses_root", time: { completed: Date.now() }, finish: "stop", ...extra }, parts: [{ type: "text", text: content }] })
  const submitted = async input => {
    await hooks["chat.message"]({ sessionID: "ses_root" }, { message: input.info, parts: input.parts })
    entries.push(input)
    await event("message.updated", { info: input.info })
  }
  const ended = async answer => {
    entries.push(answer)
    await event("message.updated", { info: answer.info })
    await event("session.status", { sessionID: "ses_root", status: { type: "idle" } })
  }
  return { root, frames, hooks, event, entries, sdk, user, assistant, submitted, ended,
    setStatuses: value => { statuses = value }, setChildren: value => { children = value }, setParent: value => { parentID = value },
    results: () => frames.filter(f => f.payload.type === "ctrlx.workflow.completed"),
    journal: async () => {
      const files = await fs.readdir(path.join(root, "journal"))
      return (await fs.readFile(path.join(root, "journal", files[0]), "utf8")).trim().split("\n").map(JSON.parse)
    },
  }
}

test("receipt is ACKed before persistence; SDK proof retains full answer and native IDs", async t => {
  const f = await fixture(t)
  const u = f.user("msg_one", "Exact workflow task")
  await f.hooks["chat.message"]({ sessionID: "ses_root" }, { message: u.info, parts: u.parts })
  assert.equal(f.frames.at(-1).payload.type, "ctrlx.workflow.submitted")
  assert.deepEqual((await f.journal()).map(e => e.type), ["session"])
  f.entries.push(u)
  const answer = "Long verified answer. ".repeat(50)
  await f.ended(f.assistant("msg_answer", u.info.id, answer))
  await f.hooks.dispose()
  assert.equal(f.results().length, 1)
  await f.hooks["chat.message"]({ sessionID: "ses_root" }, { message: u.info, parts: u.parts })
  assert.equal(f.frames.filter(e => e.payload.type === "ctrlx.workflow.submitted").length, 1)
  assert.equal(f.results()[0].payload.properties.text, answer)
  assert.equal(f.results()[0].payload.properties.nativeTurnID, "msg_one")
  assert.deepEqual((await f.journal()).map(e => e.type), ["session", "user", "result"])
})

test("retries, tool calls, and active child work do not produce a final Stop", async t => {
  const f = await fixture(t)
  await f.submitted(f.user("msg_one", "Task"))
  f.setStatuses({ ses_root: { type: "retry" } })
  await f.ended(f.assistant("msg_retry", "msg_one", "Interim"))
  await f.hooks.dispose()
  assert.equal(f.results().length, 0)
  f.setStatuses({})
  await f.ended(f.assistant("msg_tool", "msg_one", "", { finish: "tool-calls" }))
  await f.hooks.dispose()
  assert.equal(f.results().length, 0)
  f.setChildren([{ id: "ses_child" }])
  f.setStatuses({ ses_child: { type: "busy" } })
  await f.ended(f.assistant("msg_final", "msg_one", "Done"))
  await f.hooks.dispose()
  assert.equal(f.results().length, 0)
  f.setStatuses({})
  await f.event("session.idle", { sessionID: "ses_root" })
  await f.hooks.dispose()
  assert.equal(f.results().length, 1)
})

test("errors require a durable assistant failure; child submissions are ignored", async t => {
  const f = await fixture(t)
  f.setParent("ses_parent")
  await f.submitted(f.user("msg_child", "Child task"))
  assert.equal(f.frames.filter(e => e.payload.type === "ctrlx.workflow.submitted").length, 0)
  f.setParent(undefined)
  await f.submitted(f.user("msg_one", "Root task"))
  await f.event("session.error", { sessionID: "ses_root", error: { message: "Unverified" } })
  assert.equal(f.results().length, 0)
  await f.ended(f.assistant("msg_error", "msg_one", "", { error: { name: "APIError", data: { message: "Rejected by fixture" } } }))
  await f.hooks.dispose()
  assert.equal(f.results()[0].payload.properties.status, "failed")
  assert.equal(f.results()[0].payload.properties.text, "Rejected by fixture")
})

test("late verification keeps the observed assistant and source sequence across a new input", async t => {
  const f = await fixture(t)
  await f.submitted(f.user("msg_one", "A"))
  let release
  const gate = new Promise(resolve => { release = resolve })
  const messages = f.sdk.messages
  f.sdk.messages = async () => { await gate; return messages() }
  await f.ended(f.assistant("msg_answerA", "msg_one", "Answer A"))
  const oldIdle = f.frames.findLast(e => e.payload.type === "session.status")
  // The SDK verification is blocked, but a real second input can still arrive.
  await f.submitted(f.user("msg_two", "B"))
  f.entries.push(f.assistant("msg_answerB", "msg_two", "Answer B"))
  await f.event("message.updated", { info: f.entries.at(-1).info })
  f.setStatuses({ ses_root: { type: "busy" } })
  release()
  await f.hooks.dispose()
  assert.equal(f.results().length, 1)
  const result = f.results()[0].payload
  assert.equal(result.properties.nativeTurnID, "msg_one")
  assert.equal(result.properties.text, "Answer A")
  assert.ok(result.sourceSequence < oldIdle.payload.sourceSequence)
})

test("synthetic compaction input stays in its original logical user turn", async t => {
  const f = await fixture(t)
  await f.submitted(f.user("msg_one", "Original task"))
  f.entries.push(f.assistant("msg_tool", "msg_one", "", { finish: "tool-calls" }))
  f.entries.push(f.user("msg_synthetic", "Continue from summary", true))
  await f.ended(f.assistant("msg_after", "msg_synthetic", "Final after compaction"))
  await f.hooks.dispose()
  assert.equal(f.results()[0].payload.properties.nativeTurnID, "msg_one")
  assert.equal(f.results()[0].payload.properties.text, "Final after compaction")
  assert.equal(f.frames[0].context.CTRLX_SESSION_SELECTION, "1")
})

test("state snapshot publication failure revokes stale root snapshot and recovers on next activity", async () => {
  const rawSource = await fs.readFile(source, "utf8")
  const bridge = rawSource
    .slice(rawSource.indexOf("const RAW_SOCK"), rawSource.indexOf("export default CtrlXMonitor"))
    .replace("export const CtrlXMonitor", "const CtrlXMonitor")
  let serve
  const mockNet = { createServer(cb) { serve = cb; return { listen() {}, on() {}, close() {} } } }
  let failWrites = false
  const files = new Map()
  const mockFs = {
    writeFileSync(p, val) {
      if (failWrites) throw new Error("ENOSPC")
      files.set(p, val)
    },
    chmodSync() {},
    renameSync(a, b) { files.set(b, files.get(a)); files.delete(a) },
    unlinkSync(p) { files.delete(p) },
    mkdirSync() {},
    lstatSync() { return { isDirectory: () => true, isFile: () => true, isSocket: () => false, uid: 1000, mode: 0o700 } },
  }
  const { randomUUID } = await import("node:crypto")
  const os = await import("node:os")
  const events = []
  const monitor = Function(
    "net", "fs", "os", "path", "randomUUID", "process", "events",
    bridge + "\n enqueue = async event => { events.push(event) }; return CtrlXMonitor;"
  )(mockNet, mockFs, os, path, randomUUID, { pid: 100, getuid: () => 1000, env: { TMUX_PANE: "%1" } }, events)
  const hooks = await monitor({
    client: { session: { get: async ({ path: { id } }) => ({ data: { id, title: "" } }), update: async () => ({}) } },
    directory: "/example",
  })
  const queryActive = () => new Promise(resolve => {
    serve({
      on(ev, cb) { if (ev === "data") cb(Buffer.from(JSON.stringify({ action: "active" }) + "\n")) },
      end(data) { resolve(JSON.parse(data)) },
      setTimeout() {},
    })
  })

  await hooks.event({ event: { type: "session.status", properties: { sessionID: "ses_A", status: { type: "busy" } } } })
  const before = JSON.parse([...files.values()][0])
  assert.equal(before.sessionID, "ses_A")
  assert.equal((await queryActive()).stateFilePublished, true)

  // Disk write fails while switching to B -> stale ses_A file MUST be revoked (never left on disk).
  failWrites = true
  await hooks.event({ event: { type: "session.created", properties: { info: { id: "ses_B" } } } })
  assert.equal(files.size, 0)
  const failedQuery = await queryActive()
  assert.equal(failedQuery.sessionID, "ses_B")
  assert.equal(failedQuery.stateFilePublished, false)
  assert.equal(files.size, 0)

  // Disk recovers -> subsequent busy on B republishes ses_B snapshot cleanly.
  failWrites = false
  await hooks.event({ event: { type: "session.status", properties: { sessionID: "ses_B", status: { type: "busy" } } } })
  assert.equal(files.size, 1)
  const recovered = JSON.parse([...files.values()][0])
  assert.equal(recovered.sessionID, "ses_B")
  assert.equal(recovered.epoch, failedQuery.epoch)
  assert.equal((await queryActive()).stateFilePublished, true)

  await hooks.dispose()
  assert.equal(files.size, 0)
})
