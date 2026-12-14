/* Task-widget client half: when a conversation finishes while DeepSeek is not the
 * active window, switch the UI to that conversation. The desktop card raises the
 * OS window on the same settle; the two halves never talk to each other — they
 * both watch the session running state.
 * Loaded by the DSH client module loader; plain CJS (no JSX) in the renderer. */
window.__ModuleLoader__.load({
  id: `@local/dsh-task-widget`,
  factory: (require) => {
    var module = { exports: {} }
    var exports = module.exports
    Object.defineProperty(exports, Symbol.toStringTag, { value: `Module` })

    const JUMP_GAP_MS = 2000
    const PENDING_TTL_MS = 30000

    /** A pending settlement survives a focused window: it jumps once focus leaves. */
    let pending = null
    let lastJumpAt = 0

    function jumpTo(ctx, sessionId) {
      const workspace = ctx.uiWorkspace ?? ctx.get(`uiWorkspace`)
      if (workspace === undefined || typeof workspace.openSession !== `function`) return false
      try {
        workspace.openSession(sessionId)
        return true
      } catch (error) {
        return false
      }
    }

    function tryJump(ctx) {
      if (!pending) return
      if (Date.now() - pending.at > PENDING_TTL_MS) { pending = null; return }
      // The user is right here watching: leave their conversation alone.
      if (document.visibilityState === `visible` && document.hasFocus()) { pending = null; return }
      const now = Date.now()
      if (now - lastJumpAt < JUMP_GAP_MS) {
        // Coalesce rather than drop: jump as soon as the gap closes.
        setTimeout(() => tryJump(ctx), JUMP_GAP_MS - (now - lastJumpAt) + 10)
        return
      }
      const target = pending.sessionId
      pending = null
      lastJumpAt = now
      jumpTo(ctx, target)
    }

    /** Main conversations only, mirroring what the desktop card lists. */
    function isMainConversation(ctx, sessionId) {
      try {
        const summary = ctx.sessions.list.getSnapshot().byId[sessionId]
        if (!summary) return false
        return summary.subagent === null || summary.subagent === undefined
      } catch {
        return false
      }
    }

    /** Watch the running flag of every conversation; the first one to go idle wins. */
    function watchSettlements(ctx) {
      const wasRunning = new Map()
      const disposers = []
      let disposed = false

      const check = () => {
        if (disposed) return
        let snapshot
        try { snapshot = ctx.uiSession.sessionStatus.getSnapshot() } catch { return }
        let first = null
        for (const [sessionId, status] of snapshot) {
          const running = status !== undefined && status.running === true
          const previous = wasRunning.get(sessionId)
          wasRunning.set(sessionId, running)
          if (previous === undefined || running) continue
          if (!isMainConversation(ctx, sessionId)) continue
          // Settled now; finishedAt is not published here, so arrival order stands.
          if (first === null) first = { at: Date.now(), sessionId }
        }
        if (first === null) return
        if (pending === null || first.at < pending.at) pending = first
        tryJump(ctx)
      }

      try { disposers.push(ctx.uiSession.sessionStatus.subscribe(check)) } catch { /* unavailable */ }
      // A settle that lands while DSH is focused is held; retry whenever focus
      // changes so it jumps the moment the user goes elsewhere (TTL-bounded).
      const retry = () => setTimeout(() => tryJump(ctx), 50)
      try { window.addEventListener(`focus`, retry) } catch { /* not a browser */ }
      try { window.addEventListener(`blur`, retry) } catch { /* not a browser */ }
      check()

      ctx.effect(() => () => {
        disposed = true
        try { window.removeEventListener(`focus`, retry) } catch { /* ignore */ }
        try { window.removeEventListener(`blur`, retry) } catch { /* ignore */ }
        for (const dispose of disposers) {
          try { dispose() } catch { /* already released */ }
        }
      }, `task-widget: settlement jump watcher`)
    }

    const inject = [`slots`, `sessions`, `uiSession`, `uiWorkspace`]

    function apply(ctx) {
      // Earlier debug builds decorated the window title; scrub the leftovers.
      try {
        const junk = /^(?:[\u220E\u21BB!?]\S* |session-[0-9a-f]{4,12} )/u
        let title = document.title
        let next = title.replace(junk, ``)
        while (next !== title) { title = next; next = title.replace(junk, ``) }
        document.title = title
      } catch { /* ignore */ }
      watchSettlements(ctx)
    }

    exports.apply = apply
    exports.inject = inject
    return module.exports
  },
})
