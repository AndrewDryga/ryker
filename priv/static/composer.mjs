import {draftKey, captureDrafts, acceptDrafts, sendDraft, validateDraft, validateFiles} from "./drafts.mjs"
import {keepDraft} from "./draft-store.mjs"
import {followSentDraft} from "./conversation.mjs"

// The conversation composer posts through fetch rather than a LiveView event
// so that a rejected or unconfirmed send keeps the typed draft and its files
// exactly where they were; only a confirmed 202 receipt clears them.
export function createComposer({pushEvent, active, storage, location: loc}) {
  let sending = false

  function showFeedback(feedback, message, tone) {
    if (!feedback) return
    const text = feedback.querySelector?.(".form-feedback-message")
    if (text) text.textContent = message
    else feedback.textContent = message
    const icon = feedback.querySelector?.(".form-feedback-icon")
    if (icon) icon.textContent = tone === "success" ? "✓" : tone === "info" ? "i" : "!"
    feedback.hidden = message === ""
    if (feedback.dataset) feedback.dataset.tone = tone
    feedback.setAttribute?.("role", tone === "error" ? "alert" : "status")
    if (feedback.classList) {
      feedback.classList.remove(
        "form-feedback-error",
        "form-feedback-warning",
        "form-feedback-success",
        "form-feedback-info"
      )
      feedback.classList.add(`form-feedback-${tone}`)
    }
  }

  // The attachment limits are said only when a choice breaks them, beside
  // the composer, and the reason clears as soon as the choice is fixed.
  function showFileProblem(form, problem) {
    const field = form.querySelector("input[type=file]")
    const error = form.querySelector(".composer-error")
    showFeedback(error, problem, "error")
    if (problem) field?.setAttribute("aria-invalid", "true")
    else field?.removeAttribute("aria-invalid")
  }

  // Send is on only when there is something to send, and never mid-send. The
  // browser's own file label is hidden, so the composer names what was chosen.
  function sync(form) {
    const button = form.querySelector("button[type=submit]")
    const text = form.querySelector("textarea[name=message]")?.value || ""
    const chosen = Array.from(form.querySelector("input[type=file]")?.files || [])
    if (button) button.disabled = sending || (text.trim() === "" && chosen.length === 0)
    const attached = form.querySelector(".lab-attached")
    if (attached) attached.textContent = chosen.map(file => file.name).join(", ")
  }

  // Restore only composer drafts here. The conversation controls load each
  // editor's draft when it opens and keep the active edit through patches.
  function refresh(root) {
    for (const form of root.querySelectorAll("form.composer")) {
      if (!form.matches("form[phx-change]")) {
        for (const {key, element} of captureDrafts(form, loc.pathname)) {
          if (element === element.ownerDocument?.activeElement) continue
          try {
            const value = storage().getItem(key)
            if (value !== null && value !== element.value) element.value = value
          } catch (_) { /* A storage failure leaves the typed text in place. */ }
        }
      }
      sync(form)
    }
  }

  function input(event) {
    const form = event.target.form
    if (!form?.matches(".composer")) return
    form.querySelector("textarea")?.setCustomValidity("")
    if (event.target.type === "file") showFileProblem(form, validateFiles(Array.from(event.target.files || [])))
    sync(form)
    const key = !form.matches("form[phx-change]") && draftKey(event.target, loc.pathname)
    if (key) {
      try { keepDraft(storage(), key, event.target.value) } catch (_) { /* Storage can be disabled. */ }
    }
  }

  // Returns true when the event was a composer submission this owns.
  function submit(event) {
    const form = event.target
    if (!form.matches(".composer") || event.defaultPrevented || !form.checkValidity()) return false
    event.preventDefault()
    if (sending) return true
    const message = form.querySelector("textarea[name=message]")
    const selectedFiles = Array.from(form.querySelector("input[type=file]")?.files || [])
    const fileProblem = validateFiles(selectedFiles)
    showFileProblem(form, fileProblem)
    if (fileProblem) return true
    const validationError = validateDraft(message.value, selectedFiles)
    message.setCustomValidity(validationError)
    if (validationError) { message.reportValidity(); return true }
    send(form)
    return true
  }

  async function send(form) {
    sending = true
    const drafts = captureDrafts(form, loc.pathname)
    const body = new FormData(form)
    const button = form.querySelector("button[type=submit]")
    const files = form.querySelector("input[type=file]")
    const status = form.querySelector(".composer-status")
    button.disabled = true
    if (files) files.disabled = true
    showFeedback(status, "Saving message…", "info")
    try {
      await sendDraft(form.action, body)
      // A confirmed send clears its stored draft even when the page was left
      // while it saved; the draft came back on the next visit, and Send posted
      // the message twice (2026-10-04 review).
      let store
      try { store = storage() } catch (_) { store = {getItem() { return null }, removeItem() {}} }
      acceptDrafts(drafts, store)
      if (!active() || !form.isConnected) return
      if (files) files.value = ""
      showFeedback(status, "", "info")
      pushEvent("refresh", {})
      followSentDraft(form, pushEvent)
    } catch (error) {
      if (!active() || !form.isConnected) return
      showFeedback(
        status,
        error.message === "unavailable:chat"
          ? "Chat is waiting for its worker. Your draft is preserved; try again when Chat shows ready."
          : error.reason
          ? `${error.reason} Your draft is preserved.`
          : error.message.startsWith("rejected:")
          ? "The server rejected this message. Your draft is preserved. Check message and file limits, or reload the conversation if its form has expired."
          : "Acceptance was not confirmed. Your draft is preserved. Check the conversation before sending again; no automatic retry was made.",
        "error"
      )
      pushEvent("refresh", {})
    } finally {
      sending = false
      if (files) files.disabled = false
      sync(form)
    }
  }

  return {input, refresh, submit}
}
