// Stand-in for OpenCode: loads one of CrewNotch's plugins and drives it with
// the script read from stdin, one JSON step per line:
//   {"event": {...}}   deliver an event to every copy of the plugin
//   {"hook": [name, input, output]}   call a version 1 hook
//   {"wait": ms}
// Prints {"replies": [...]}, the permission answers the plugin gave OpenCode.
//
//   node opencode_host.mjs server PLUGIN SESSIONS FOLDER...   one copy per open folder
//   node opencode_host.mjs tui PLUGIN SESSIONS ROUTE [TAB...]
//   node opencode_host.mjs v1 PLUGIN DIRECTORY WORKTREE
import { readFileSync } from "node:fs"
import { pathToFileURL } from "node:url"

const [part, plugin, ...args] = process.argv.slice(2)
const { default: definition } = await import(pathToFileURL(plugin).href)
const steps = readFileSync(0, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line))
const replies = []
const deliver = [] // functions that take an event
let hooks = {}

if (part === "server") {
  const sessions = JSON.parse(args[0])
  for (const directory of args.slice(1)) {
    const queue = []
    let wake = () => {}
    deliver.push((event) => (queue.push(event), wake()))
    definition.setup({
      location: { directory },
      session: {
        get: async ({ sessionID }) => {
          if (!sessions[sessionID]) throw new Error("Session.NotFoundError")
          return { id: sessionID, ...sessions[sessionID] }
        },
      },
      permission: { reply: async (reply) => void replies.push(reply) },
      event: {
        subscribe: async function* ({ types }) {
          for (;;) {
            while (queue.length) {
              const event = queue.shift()
              if (types.includes(event.type)) yield event
            }
            await new Promise((resolve) => (wake = resolve))
          }
        },
      },
    })
  }
} else if (part === "tui") {
  const sessions = JSON.parse(args[0])
  const listeners = []
  deliver.push((event) => listeners.filter(([type]) => type === event.type).forEach(([, listener]) => listener(event)))
  const root = (id) => (sessions[id] && sessions[id].parentID) || id
  definition.setup({
    data: {
      on: (type, listener) => (listeners.push([type, listener]), () => {}),
      session: { root, get: (id) => sessions[id], list: () => [], status: () => "idle" },
    },
    ui: {
      router: { current: () => (args[1] ? { type: "session", sessionID: args[1] } : { type: "home" }) },
      tabs: { list: () => args.slice(2).map((sessionID) => ({ sessionID })) },
    },
  })
} else {
  const client = {
    postSessionIdPermissionsPermissionId: async ({ path, body }) => (replies.push({ ...path, ...body }), {}),
  }
  hooks = await definition.server({ client, directory: args[0], worktree: args[1], serverUrl: "http://127.0.0.1:1" })
  deliver.push((event) => hooks.event({ event }))
}

const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
if (part === "tui") await pause(150) // it looks up its tty first
for (const step of steps) {
  if (step.event) deliver.forEach((send) => send(step.event))
  if (step.hook) await hooks[step.hook[0]](step.hook[1], step.hook[2])
  await pause(step.wait || 5)
}
await pause(250)
console.log(JSON.stringify({ replies }))
process.exit(0)
