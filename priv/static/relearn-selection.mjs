const key = "ryker:relearn-selection:v1"

// Save native input immediately: a reader can leave before a socket reply arrives.
// Revisions, limits, counts, hidden fields and the accepted selection belong to LiveView.
export const RelearnSelection = {
  mounted() {
    this.form = this.el.closest("form")
    this.pending = 0
    this.change = ({target}) => {
      if (!target.matches("input[data-relearn-source]")) return
      const items = Array.from(this.form.querySelectorAll("input[data-relearn-id], input[data-relearn-source]:checked"),
        input => ({id: input.dataset.relearnId || input.dataset.relearnSource, value: input.value}))
      this.edit("select-source", {id: target.dataset.relearnSource, tuple: target.value, checked: target.checked}, items)
    }
    this.clear = ({target}) => {
      if (!target.closest("[data-relearn-clear]")) return
      // A submit or a new choice can follow Clear before the socket replies.
      this.form.querySelectorAll("input[data-relearn-source]").forEach(input => { input.checked = false; input.disabled = false })
      this.form.querySelectorAll("input[data-relearn-id]").forEach(input => input.remove())
      this.form.querySelector("button[type=submit]").disabled = true
      this.edit("clear-selection", {}, [])
    }
    this.form.addEventListener("change", this.change)
    this.form.addEventListener("click", this.clear)
    this.restore()
  },
  destroyed() {
    this.form.inert = false
    this.form.removeEventListener("change", this.change)
    this.form.removeEventListener("click", this.clear)
  },
  reconnected() { this.restore() },
  restore() {
    this.pending = 0
    const generation = this.generation = (this.generation || 0) + 1
    // Until restore returns the native form is missing any off-page choices.
    this.form.inert = true
    const ready = () => { if (this.generation === generation) this.form.inert = false }
    try {
      const raw = sessionStorage.getItem(key)
      this.pushEventTo(this.el, "restore-selection", {available: true, saved: raw?.length <= 10000 ? raw : null}, ready)
    } catch (_) { this.pushEventTo(this.el, "storage-unavailable", {}, ready) }
  },
  edit(event, payload, items) {
    if (items.length <= Number(this.form.dataset.relearnLimit)) {
      this.save(JSON.stringify({scope: this.form.dataset.relearnScope, items}))
    }
    this.pending++
    const generation = this.generation
    this.pushEventTo(this.el, event, payload, () => {
      if (generation !== this.generation) return
      this.pending--
      this.updated()
    })
  },
  updated() {
    if (!this.pending && this.el.dataset.relearnSaved != null) this.save(this.el.dataset.relearnSaved)
  },
  save(snapshot) {
    try { sessionStorage.setItem(key, snapshot) }
    catch (_) { if (this.el.dataset.relearnSaved != null) this.pushEventTo(this.el, "storage-unavailable", {}) }
  }
}
