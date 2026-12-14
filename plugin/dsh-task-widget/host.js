/**
 * Host half of the task-widget bundle.
 *
 * The widget is a desktop surface: one borderless, always-on-top card pinned to
 * the top-right corner of the screen. This half owns everything the desktop
 * cannot reach on its own:
 *
 *  - it reads the live conversations (`agents` + `sessionTitle`) and folds them
 *    into rows of "conversation title / status";
 *  - it writes that snapshot to %LOCALAPPDATA%\DshTaskWidget\state.json;
 *  - it keeps one `widget.ps1` process alive to draw the card.
 *
 * No renderer, no IPC, no page overlay: the state file is the whole contract.
 * Two escape hatches live in the same directory: create `disabled` to switch the
 * window off, or delete `state.json` to let the window retire itself.
 */
import { copyFileSync, existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs"
import { spawn } from "node:child_process"
import { createRequire } from "node:module"
import { dirname, join } from "node:path"
import { fileURLToPath } from "node:url"

/** Injectable host services: live conversations and their folded titles. */
export const inject = ["agents", "sessionTitle"]

const TICK_MS = 1000
/** A finished conversation keeps its "执行完毕" row this long. */
const FINISHED_TTL_MS = 5 * 60 * 1000

const HERE = dirname(fileURLToPath(import.meta.url))
const BUNDLED_SCRIPT = join(HERE, "widget.ps1")
// The project copy owns the user-facing config.json; prefer it so the card and
// the config you edit always belong to the same folder.
const PROJECT_SCRIPT = join(process.env.USERPROFILE || "", "Documents", "DshTaskWidget", "app", "widget.ps1")
const SCRIPT = existsSync(PROJECT_SCRIPT) ? PROJECT_SCRIPT : BUNDLED_SCRIPT

/** `%LOCALAPPDATA%\DshTaskWidget` — the desktop keeps its own log beside this. */
function stateLocation() {
  const base = process.env.LOCALAPPDATA || process.env.TEMP || process.cwd()
  const dir = join(base, "DshTaskWidget")
  return {
    dir,
    statePath: join(dir, "state.json"),
    pidPath: join(dir, "widget.pid"),
    disabledPath: join(dir, "disabled")
  }
}

function shellPath() {
  const root = process.env.SystemRoot || "C:\\WINDOWS"
  return join(root, "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
}

/** Read one conversation's title, tolerating sessions that are closing. */
function titleOf(ctx, session) {
  try {
    const snapshot = ctx.sessionTitle.get(session)
    const title = snapshot && typeof snapshot.title === "string" ? snapshot.title.trim() : ""
    return title.length > 0 ? title : ""
  } catch {
    return ""
  }
}

/**
 * Fold the live agents into widget rows.
 *
 * `startedAt` comes from the first tick that saw the conversation running, and
 * `finishedAt` from the tick that saw it stop. Conversations that were already
 * idle when the plugin started get `0` and stay hidden until they run again.
 */
function collectRows(ctx, ledger, now) {
  const rows = []
  const agents = ctx.agents.list()

  for (const agent of agents) {
    const session = agent.session
    if (!session) continue
    const header = session.header
    if (header && header.origin === "subagent") continue

    const id = session.id
    const running = agent.status === "running"
    let entry = ledger.get(id)

    if (running) {
      if (!entry || entry.finishedAt !== null) entry = { startedAt: now, finishedAt: null }
      ledger.set(id, entry)
    } else {
      if (!entry) {
        // Already idle when this plugin started: not a state change, don't show it.
        ledger.set(id, { startedAt: 0, finishedAt: 0 })
        continue
      }
      if (entry.finishedAt === null) {
        entry.finishedAt = now
        ledger.set(id, entry)
      }
      if (entry.finishedAt === 0) continue
      if (now - entry.finishedAt > FINISHED_TTL_MS) {
        ledger.delete(id)
        continue
      }
    }

    rows.push({
      id,
      label: titleOf(ctx, session) || "未命名对话",
      status: running ? "running" : "completed",
      startedAt: entry.startedAt,
      finishedAt: entry.finishedAt
    })
  }

  // Live work first, then most recently finished.
  rows.sort((a, b) => {
    if (a.status !== b.status) return a.status === "running" ? -1 : 1
    return (b.finishedAt || b.startedAt) - (a.finishedAt || a.startedAt)
  })
  return rows
}

function writeState(statePath, rows) {
  const payload = JSON.stringify({ ts: Date.now(), rows })
  const tmp = statePath + ".tmp"
  try {
    writeFileSync(tmp, payload, "utf8")
    try {
      renameSync(tmp, statePath)
      return
    } catch {
      // Windows can refuse a rename while the reader holds the file open for a
      // moment. Copying keeps the destination present at all times; deleting it
      // first would open a window where the widget sees no state at all.
      copyFileSync(tmp, statePath)
      try {
        unlinkSync(tmp)
      } catch {}
    }
  } catch {
    try {
      writeFileSync(statePath, payload, "utf8")
    } catch {}
  }
}

function probeRoster(ctx) {
  const out = {}
  try {
    const registry = ctx.get("clientModules")
    out.found = registry !== undefined
    if (registry !== undefined) {
      out.proto = Object.getOwnPropertyNames(Object.getPrototypeOf(registry)).slice(0, 40)
      for (const method of ["describe", "graph", "roster", "entries", "wire"]) {
        if (typeof registry[method] !== "function") continue
        try {
          out[method] = registry[method]()
        } catch (error) {
          out[method + "Error"] = String(error)
        }
      }
    }
  } catch (error) {
    out.error = String(error)
  }
  try {
    out.entries = [...ctx.loader.entries()].map((entry) => entry.options.name).slice(0, 200)
  } catch (error) {
    out.entriesError = String(error)
  }
  try {
    writeFileSync(join(process.env.TEMP || ".", "tw-probe.json"), JSON.stringify(out, null, 1), "utf8")
  } catch {}
}

export function apply(ctx) {
  const { dir, statePath, pidPath, disabledPath } = stateLocation()
  try {
    mkdirSync(dir, { recursive: true })
  } catch {}

  const ledger = new Map()
  let child = null
  let timer = null
  let lastSpawnAt = 0
  let backoffUntil = 0

  const log = (message) => {
    try {
      ctx.logger("dsh-task-widget").warn(message)
    } catch {}
  }

  /** Is a widget already drawing? Its pid file outlives our child handle. */
  function widgetAlive() {
    try {
      const pid = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10)
      if (!Number.isInteger(pid) || pid <= 0) return false
      process.kill(pid, 0)
      return true
    } catch {
      return false
    }
  }

  function ensureWidget() {
    if (process.platform !== "win32") return
    if (existsSync(disabledPath)) return
    if (widgetAlive()) {
      child = null
      return
    }
    if (child && child.exitCode === null && child.signalCode === null) return
    const now = Date.now()
    if (now < backoffUntil) return
    if (now - lastSpawnAt < 1500) return
    lastSpawnAt = now
    try {
      child = spawn(
        shellPath(),
        [
          "-NoProfile",
          "-NonInteractive",
          "-STA",
          "-ExecutionPolicy",
          "Bypass",
          "-WindowStyle",
          "Hidden",
          "-File",
          SCRIPT
        ],
        { windowsHide: true, stdio: "ignore", detached: false, cwd: HERE }
      )
      child.on("exit", () => {
        child = null
        // A sibling already owns the desktop: back off instead of respawning
        // on the very next tick.
        if (Date.now() - lastSpawnAt < 3000) backoffUntil = Date.now() + 20000
      })
      child.on("error", (error) => log(`widget failed to start: ${String(error)}`))
    } catch (error) {
      log(`widget spawn threw: ${String(error)}`)
    }
  }

  /** One-shot renderer reload, driven by a marker file (used after client edits). */
  function maybeReload() {
    const marker = join(dir, "reload-once")
    if (!existsSync(marker)) return
    try {
      unlinkSync(marker)
      const { BrowserWindow } = electronRequire("electron")
      const windows = BrowserWindow.getAllWindows().filter((candidate) => !candidate.isDestroyed())
      const window = windows.find((candidate) => candidate.isVisible()) || windows[0]
      if (!window) {
        log("reload failed: no window")
        return
      }
      log(`renderer reload of ${window.webContents.getURL()}`)
      window.webContents.reload()
    } catch (error) {
      log(`reload failed: ${String(error)}`)
    }
  }

  function tick() {
    let rows = []
    try {
      rows = collectRows(ctx, ledger, Date.now())
      writeState(statePath, rows)
    } catch (error) {
      log(`snapshot failed: ${String(error)}`)
    }
    ensureWidget()
    maybeReload()
  }

  probeRoster(ctx)
  tick()
  timer = setInterval(tick, TICK_MS)
  if (typeof timer.unref === "function") timer.unref()

  ctx.on("dispose", () => {
    if (timer) clearInterval(timer)
    timer = null
    if (child) {
      try {
        child.kill()
      } catch {}
      child = null
    }
  })
}
