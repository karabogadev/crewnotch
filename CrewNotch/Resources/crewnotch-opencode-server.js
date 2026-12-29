// CrewNotch plugin for OpenCode 2, server part.
// OpenCode 2 runs one background server for all terminals. This part reports
// what its sessions do; tui.js runs in each terminal and reports where they are.
// It only listens to events, so it can't change or hold up a turn, and if
// CrewNotch isn't running they are dropped silently.
// Installed and removed by CrewNotch (Settings -> Agents).

import { createConnection } from "node:net"
import { lstatSync, readFileSync, statSync } from "node:fs"
import { homedir } from "node:os"
import { dirname, join } from "node:path"

const SOCKET_PATH = process.env.CREWNOTCH_SOCKET || join(homedir(), ".crewnotch", "crewnotch.sock")

// Only talk to a socket owned by this user, so nobody else can pose as CrewNotch.
const socketIsTrusted = () => {
  try {
    const info = lstatSync(SOCKET_PATH)
    return info.isSocket() && info.uid === process.getuid()
  } catch {
    return false
  }
}

// Sends one message and resolves with the app's answer once it hangs up,
// or null if it gave none. `timeout` of 0 waits for as long as it takes.
const exchange = (message, timeout) =>
  new Promise((resolve) => {
    if (!socketIsTrusted()) return resolve(null)
    const chunks = []
    const socket = createConnection(SOCKET_PATH)
    if (timeout) socket.setTimeout(timeout, () => socket.destroy())
    socket.on("error", () => resolve(null))
    socket.on("connect", () => socket.end(JSON.stringify(message)))
    socket.on("data", (chunk) => chunks.push(chunk))
    socket.on("close", () => {
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString()))
      } catch {
        resolve(null)
      }
    })
  })

// One message at a time, so they arrive in order.
let sent = Promise.resolve()
export const tell = (message) => {
  sent = sent.then(() => exchange(message, 2000))
}
// Waits for an answer without holding up the messages after it.
const ask = (message) => sent.then(() => exchange(message, 0))

// The checked-out branch of the repo holding `dir`, read here so the app
// itself never touches folders macOS protects.
const gitBranch = (dir) => {
  for (let i = 0; i < 12 && dir; i++) {
    try {
      let gitDir = join(dir, ".git")
      if (statSync(gitDir).isFile()) {
        const pointer = readFileSync(gitDir, "utf8").trim()
        if (!pointer.startsWith("gitdir:")) return undefined
        gitDir = join(dir, pointer.slice("gitdir:".length).trim())
      }
      const head = readFileSync(join(gitDir, "HEAD"), "utf8").trim()
      return head.startsWith("ref: refs/heads/") ? head.slice("ref: refs/heads/".length) : head.slice(0, 7)
    } catch {}
    const parent = dirname(dir)
    if (parent === dir) return undefined
    dir = parent
  }
  return undefined
}

const clip = (text) => (typeof text === "string" && text.trim().slice(0, 4000)) || undefined

// What a request would do, in the shape CrewNotch shows for other agents.
// OpenCode's own description of the request comes first and is never
// overwritten; from the tool call only the fields the tool really runs with
// are added. Long values are cut visibly, never dropped.
const requestInput = (request, args = {}) => {
  const input = {}
  const take = (key, value) => {
    if (typeof value !== "string" || key in input) return
    input[key] = value.length > 100000 ? value.slice(0, 100000) + "\n…[truncated]" : value
  }
  const meta = request.metadata || {}
  for (const [key, value] of Object.entries(meta)) take(key, value)
  take("command", args.command)
  take("description", args.description)
  take("file_path", args.filePath || args.path)
  take("old_string", args.oldString)
  take("new_string", args.newString)
  take("content", args.content)
  take("url", args.url)
  take("file_path", meta.filePath || meta.filepath)
  if (request.resources && request.resources.length) input.patterns = request.resources.join(", ")
  return input
}

const EVENTS = [
  "session.created", "session.renamed", "session.moved", "session.archived", "session.deleted",
  "session.inbox.enqueued", "session.inbox.delivered",
  "session.execution.started", "session.execution.succeeded", "session.execution.failed", "session.execution.interrupted",
  "session.text.ended", "session.tool.input.started", "session.tool.called", "session.tool.success", "session.tool.failed",
  "session.compaction.started", "session.compaction.ended", "session.compaction.failed",
  "permission.asked", "permission.replied", "form.created", "form.replied", "form.cancelled",
]

// `opencode --auto` answers permission requests itself, within milliseconds.
// Only requests still open after this long are shown.
const AUTO_REPLY_GRACE = 300

export default {
  id: "crewnotch",
  setup(ctx) {
    const sessions = new Map() // session id -> what is known about it, or null if it isn't ours
    const prompts = new Map() // inbox id -> text of a prompt not yet picked up
    const tools = new Map() // session and call id -> name and arguments of a running call
    const unshown = new Map() // request id -> timer that will show it

    // OpenCode loads this plugin once per open folder and sends every copy the
    // events of all folders, so each copy reports only its own sessions.
    const find = async (id) => {
      if (sessions.has(id)) return sessions.get(id)
      let info
      try {
        info = await ctx.session.get({ sessionID: id })
      } catch {
        return null
      }
      const { directory, workspaceID } = info.location
      if (directory !== ctx.location.directory || workspaceID !== ctx.location.workspaceID) {
        sessions.set(id, null)
        return null
      }
      // A subagent works in a session of its own; the notch shows the one the user started
      const parent = info.parentID ? await find(info.parentID) : null
      const session = { id, root: parent ? parent.root : info.parentID || id, cwd: directory, title: info.title }
      sessions.set(id, session)
      return session
    }

    const message = (session, event, status, fields) => ({
      agent: "opencode",
      session_id: `opencode:${session.root}`,
      cwd: session.cwd,
      title: session.root === session.id ? session.title : undefined,
      event,
      status,
      can_respond: false,
      git_branch: gitBranch(session.cwd),
      ...fields,
    })

    // Shows a permission request and passes the notch's answer on. Whoever
    // answers first wins: the prompt in the terminal keeps working meanwhile.
    const requestPermission = async (session, request) => {
      const call = request.source && tools.get(`${session.id} ${request.source.id}`)
      const always = request.save || []
      const answer = await ask(
        message(session, "PermissionRequest", "waiting_for_approval", {
          can_respond: true,
          tool: request.action,
          tool_input: requestInput(request, call && call.input),
          tool_use_id: request.id,
          permission_suggestions: always.length ? [{ type: "opencodeAlways", patterns: always }] : undefined,
        }),
      )
      if (!answer || (answer.decision !== "allow" && answer.decision !== "deny")) return
      const savesRule = Array.isArray(answer.updated_permissions) && answer.updated_permissions.length > 0
      await ctx.permission.reply({
        sessionID: session.id,
        requestID: request.id,
        decision: answer.decision === "deny" ? "reject" : savesRule ? "always" : "once",
        message: answer.decision === "deny" ? clip(answer.reason) : undefined,
      })
    }

    const handle = async ({ type, data }) => {
      if (type === "session.moved") {
        sessions.delete(data.sessionID)
        return
      }
      const session = await find(data.form ? data.form.sessionID : data.sessionID)
      if (!session) return
      const report = (event, status, fields) => tell(message(session, event, status, fields))
      const call = `${session.id} ${data.id}`

      // Requests from subagents need the user too, so these come from any session
      switch (type) {
        case "session.tool.input.started":
          tools.set(call, { name: data.name, input: {} })
          return
        case "session.tool.called":
          tools.set(call, { name: (tools.get(call) || {}).name || "Tool", input: data.input || {} })
          break
        case "session.tool.success":
        case "session.tool.failed":
          tools.delete(call)
          break
        case "permission.asked":
          unshown.set(
            data.id,
            setTimeout(() => {
              unshown.delete(data.id)
              requestPermission(session, data).catch(() => {})
            }, AUTO_REPLY_GRACE),
          )
          return
        case "permission.replied":
          if (unshown.has(data.requestID)) {
            clearTimeout(unshown.get(data.requestID))
            unshown.delete(data.requestID)
          } else {
            report("PostToolUse", "processing", { tool_use_id: data.requestID })
          }
          return
        case "form.created": {
          const [field = {}] = data.form.fields || []
          report("PermissionRequest", "waiting_for_approval", {
            tool: "Question",
            tool_input: { question: clip(field.description || field.title || data.form.title) || "" },
            tool_use_id: data.form.id,
          })
          return
        }
        case "form.replied":
        case "form.cancelled":
          report("PostToolUse", "processing", { tool_use_id: data.id })
          return
      }

      if (session.root !== session.id) return
      switch (type) {
        case "session.created":
          report("SessionStart", "waiting_for_input")
          return
        case "session.renamed":
          session.title = data.title
          report("TitleChanged", "metadata")
          return
        case "session.inbox.enqueued":
          if (data.item.type === "user") prompts.set(data.inboxID, data.item.payload.text)
          return
        case "session.inbox.delivered":
          if (prompts.has(data.inboxID)) report("UserPromptSubmit", "processing", { prompt: clip(prompts.get(data.inboxID)) })
          prompts.delete(data.inboxID)
          return
        case "session.execution.started":
          session.reply = undefined
          report("PostToolUse", "processing")
          return
        case "session.text.ended":
          session.reply = data.text
          return
        case "session.tool.called":
          report("PreToolUse", "running_tool", { tool: tools.get(call).name, tool_input: data.input || {}, tool_use_id: data.id })
          return
        case "session.tool.success":
        case "session.tool.failed":
          report("PostToolUse", "processing", { tool_use_id: data.id })
          return
        case "session.compaction.started":
          report("PreCompact", "compacting")
          return
        case "session.compaction.ended":
        case "session.compaction.failed":
          report("PostCompact", "processing")
          return
        case "session.execution.interrupted":
          if (data.reason === "superseded") return // another run takes over
        // falls through
        case "session.execution.succeeded":
          report("Stop", "waiting_for_input", { assistant_message: clip(session.reply) })
          return
        case "session.execution.failed":
          report("Stop", "waiting_for_input", { message: data.error.message || data.error.type })
          return
        case "session.archived":
        case "session.deleted":
          report("SessionEnd", "ended")
          sessions.delete(session.id)
          return
      }
    }

    const controller = new AbortController()
    const listen = async () => {
      for await (const event of ctx.event.subscribe({ types: EVENTS, signal: controller.signal })) {
        try {
          await handle(event)
        } catch {}
      }
    }
    listen().catch(() => {})

    return () => {
      controller.abort()
      for (const timer of unshown.values()) clearTimeout(timer)
    }
  },
}
