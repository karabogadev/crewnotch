// CrewNotch plugin for OpenCode 2, terminal part.
// Sessions run in OpenCode's background server, which doesn't know where they
// are shown. This part runs in the terminal and tells CrewNotch, so clicking a
// session opens the right window. server.js reports everything else.
// Installed and removed by CrewNotch (Settings -> Agents).

import { execFile } from "node:child_process"
import { tell } from "./server.js"

export default {
  id: "crewnotch.tui",
  setup(ctx) {
    let tty
    const { data, ui } = ctx

    const attach = (id) => {
      const session = data.session.get(id)
      tell({
        agent: "opencode",
        session_id: `opencode:${id}`,
        cwd: session ? session.location.directory : process.cwd(),
        event: "TerminalAttached",
        status: "metadata",
        pid: process.pid,
        tty,
        can_respond: false,
      })
    }

    const isCurrent = (id) => {
      const route = ui.router.current()
      return route.type === "session" && data.session.root(route.sessionID) === id
    }

    const attachIfShown = (sessionID) => {
      const id = data.session.root(sessionID)
      // Several terminals can have a tab for the session; the one showing it goes last, so it wins
      if (isCurrent(id)) setTimeout(() => attach(id), 150)
      else if (ui.tabs.list().some((tab) => tab.sessionID === id)) attach(id)
    }

    const stops = ["session.execution.started", "permission.asked", "form.created"].map((type) =>
      data.on(type, (event) => attachIfShown(event.data.form ? event.data.form.sessionID : event.data.sessionID)),
    )

    execFile("/bin/ps", ["-o", "tty=", "-p", String(process.pid)], (error, output) => {
      const name = error ? "" : output.trim()
      if (name && !name.startsWith("?")) tty = `/dev/${name}`
      // Turns already running when the plugin loads
      for (const { id } of data.session.list()) if (data.session.status(id) === "running") attachIfShown(id)
    })

    return () => stops.forEach((stop) => stop())
  },
}
