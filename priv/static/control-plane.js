import {AccountField} from "./account-field.mjs"
import {Socket} from "./phoenix.mjs"
import {LiveSocket} from "./phoenix_live_view.esm.js"
import {RelearnSelection} from "./relearn-selection.mjs"
import {createReadingStateHook} from "./reading-state.mjs"
import {createInstructionDraft} from "./instruction-draft.mjs"
import {createSettingsGuard} from "./settings-draft.mjs"
import {applyFilterChange} from "./filter-toolbar.mjs"
import {ConversationHistory} from "./history.mjs"
import {FilterMenu} from "./filter-menu.mjs"
import {ScheduleCountdown} from "./schedule-countdown.mjs"
import {ElapsedTime} from "./elapsed-time.mjs"
import {copyValueFromEvent} from "./copy-value.mjs"
import {setupTooltips} from "./tooltips.mjs"
import {setupPromptParts} from "./prompt-parts.mjs"
import {composerDraft} from "./conversation.mjs"
import {createToggleHook, setupPageHelp, wideQuery} from "./page-help.mjs"
import {createPendingForms} from "./pending.mjs"

// The shell: one LiveView socket and the hooks that keep a reader's place,
// drafts and unsaved edits across patches. Each hook's behaviour lives in its
// own module; this file only wires them to the page.

// Filter toolbars are plain GET forms and work before the socket connects,
// so their dropdowns are handled at the document, not inside the hook.
document.addEventListener("change", applyFilterChange)
document.addEventListener("click", copyValueFromEvent)
setupTooltips()
setupPromptParts()
setupPageHelp(document, window.matchMedia(wideQuery), () => window.localStorage)

const PreserveReadingState = createReadingStateHook()
const InstructionDraft = {
  mounted() { this.draft = createInstructionDraft(this.el, params => this.pushEventTo(this.el, "edit", params)) },
  updated() { this.draft.sync() },
  destroyed() { this.draft.destroy() }
}
// A settings form's component answers whether it took a kept draft back.
const SettingsDraft = {
  mounted() {
    const push = (form, event, payload) => new Promise(resolve => this.pushEventTo(form, event, payload, resolve))
    this.guard = createSettingsGuard(this.el, push)
  },
  destroyed() { this.guard.destroy() }
}
const PageHelp = createToggleHook(document)
const PrivateKeyFile = {
  mounted() {
    this.read = async () => {
      const file = this.el.files && this.el.files[0]
      const target = document.getElementById(this.el.dataset.target)
      if (!file || !target || file.size > 1024 * 1024) return
      target.value = await file.text()
      target.dispatchEvent(new Event("input", {bubbles: true}))
    }
    this.el.addEventListener("change", this.read)
  },
  destroyed() { this.el.removeEventListener("change", this.read) }
}

// LiveSocket reads storage during construction. Private browsing can reject the
// getter itself; history and debug flags still have a lifetime on this page.
function navigationStorage(name) {
  const memory = new Map()
  let store
  try { store = window[name] } catch (_) {}
  return {
    getItem(key) { try { if (store) return store.getItem(key) } catch (_) {} return memory.get(key) ?? null },
    setItem(key, value) { try { if (store) return store.setItem(key, value) } catch (_) { store = null } memory.set(key, value) },
    removeItem(key) { try { store?.removeItem(key) } catch (_) {} memory.delete(key) }
  }
}

const csrfToken = document.querySelector("meta[name=csrf-token]").content
const liveSocket = new LiveSocket("/live", Socket, {
  // A retained multi-day timeline took 12 seconds to join. Phoenix's default
  // 10 seconds discarded the successful reply and reloaded forever. Bound
  // joins and action acknowledgements without dropping historical evidence.
  timeout: 30_000,
  sessionStorage: navigationStorage("sessionStorage"),
  localStorage: navigationStorage("localStorage"),
  params: () => ({_csrf_token: csrfToken, asset_bundle: new URL(import.meta.url).pathname, draft: composerDraft(document)}),
  hooks: {PreserveReadingState, RelearnSelection, InstructionDraft, SettingsDraft, PageHelp, AccountField, PrivateKeyFile, ConversationHistory, FilterMenu, ElapsedTime, ScheduleCountdown}
})
liveSocket.connect()
// After connect, so LiveView sees a submit first and its own forms stay its own.
createPendingForms().start()
