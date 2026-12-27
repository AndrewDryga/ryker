import {test} from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import vm from "node:vm"
import {keepDraft, pruneDrafts} from "../../priv/static/draft-store.mjs"

const source = readFileSync(new URL("../../priv/static/reading-state.mjs", import.meta.url), "utf8")
const retained = JSON.parse(readFileSync(new URL("../ryker/work/fixtures/airflow_candidate_responses.json", import.meta.url), "utf8"))

function fixture(hash = "", {storage = {getItem() { return null }}} = {}) {
  let hook
  const listeners = new Map(), nodes = new Map(), scrolled = [], documentListeners = new Map()
  const location = {pathname: "/timeline/candidate-ui", search: "?responses_page=1", hash}
  Object.defineProperty(location, "href", {get() { return `http://127.0.0.1:45459${this.pathname}${this.search}${this.hash}` }})
  const document = {body: {id: ""}, documentElement: {scrollHeight: 2000},
    querySelector: () => ({content: "host-test-csrf"}), getElementById: id => nodes.get(id),
    addEventListener(name, handler) { documentListeners.set(name, handler) },
    removeEventListener(name) { documentListeners.delete(name) }}
  document.activeElement = document.body
  const window = {scrollY: 100, innerHeight: 800, scrollTo: value => scrolled.push(value),
    addEventListener: (name, handler) => listeners.set(name, handler), removeEventListener: name => listeners.delete(name)}
  const rootListeners = new Map()
  const root = {querySelectorAll: selector => selector === "details" ? [outer, response] : [],
    addEventListener(name, handler) { rootListeners.set(name, handler) },
    removeEventListener(name) { rootListeners.delete(name) }, contains(node) {
      for (let current = node; current; current = current.parentElement) if (current === this) return true
      return false
    }}
  function node(id, tagName, parentElement) {
    const value = {id, tagName, parentElement, isConnected: true, open: false, dataset: {},
      querySelector: () => ({textContent: "Response for attempt 1"}),
      focus(options) { document.activeElement = this; this.focusOptions = options },
      scrollIntoView(options) { this.scrollOptions = options },
      closest(selector) {
        for (let current = this; current && current !== root; current = current.parentElement) {
          if (selector === "details" && current.tagName === "DETAILS") return current
        }
        return null
      }}
    nodes.set(id, value)
    return value
  }
  const conversation = {reconnects: 0, click() {}, keydown() { return false }, input() { return false }, submit() { return false },
    restore() { return false }, refresh() {}, destroy() {}, reconnected() { this.reconnects++ }}
  const outer = node("validation", "DETAILS", root)
  const response = node("response-1", "DETAILS", outer)
  let body = node("response-1-body", "DIV", response)
  body.textContent = retained.responses[0].body
  // Evaluate the shipped hook module itself with its sibling modules stubbed.
  // Real LiveView patches are qualified separately in Chromium.
  hook = vm.runInNewContext(source.replace(/^import .*$/gm, "").replace(/^export /gm, "") + "\ncreateReadingStateHook()",
    {document, window, location, sessionStorage: storage, pruneDrafts,
      createConversationControls: () => conversation,
      createComposer: () => ({input() {}, refresh() {}, submit() { return false }}),
      // No transcript on this page: the conversation anchor declines ownership.
      captureReadingAnchor: () => null, restoreReadingAnchor: () => false})
  const pushed = []
  const mounted = Object.assign({el: root, pushEvent: (name, params, reply) => pushed.push([name, params, reply])}, hook)
  return {hook: mounted, document, window, location, root, outer, response, nodes, listeners, scrolled,
    pushed, rootListeners, documentListeners, conversation,
    get body() { return body }, replaceFocusedBody() {
      body.isConnected = false
      body = node("response-1-body", "DIV", response)
      body.textContent = retained.responses[0].body
      document.activeElement = document.body
    }}
}

test("opening a lazily loaded body asks the server for exactly that artifact", () => {
  // Collapsing rendered HTML alone still paid for every byte of every unopened
  // artifact on every refresh. The body is not in the page until this fires.
  const f = fixture()
  f.hook.mounted()
  f.response.dataset.artifact = "work-turn-1-request"
  f.response.open = true
  f.rootListeners.get("toggle")({target: f.response})
  assert.equal(f.pushed.length, 1)
  assert.equal(f.pushed[0][0], "disclose")
  assert.equal(f.pushed[0][1].artifact, "work-turn-1-request")

  // A disclosure the reader closed is not a request to load anything.
  f.response.open = false
  f.rootListeners.get("toggle")({target: f.response})
  assert.equal(f.pushed.length, 1)
})

test("a body the server sends back with its reply replaces the loading line at once", () => {
  // Andrew, 2026-09-30: a tool call's Response sat on "Loading…" while the whole timeline was
  // projected again, 3.4 seconds on emisar#87's. The server now answers with that one body.
  const f = fixture()
  f.hook.mounted()
  const loading = {outerHTML: '<p class="artifact-loading" role="status">Loading…</p>'}
  f.response.querySelector = selector => selector === ".artifact-loading" ? loading : null
  f.response.dataset.artifact = "activity-1-output"
  f.response.open = true
  f.rootListeners.get("toggle")({target: f.response})

  const [, params, reply] = f.pushed[0]
  assert.equal(params.artifact, "activity-1-output")
  reply({html: '<div class="copy-block"><pre>{"error":"invalid_arguments"}</pre></div>'})
  assert.equal(loading.outerHTML, '<div class="copy-block"><pre>{"error":"invalid_arguments"}</pre></div>')

  // A body the server renders with the page instead leaves the placeholder for that render.
  const other = {outerHTML: '<p class="artifact-loading" role="status">Loading…</p>'}
  f.response.querySelector = selector => selector === ".artifact-loading" ? other : null
  reply(undefined)
  assert.equal(other.outerHTML, '<p class="artifact-loading" role="status">Loading…</p>')
})

test("opening a command reveals its inline output without opening another disclosure", () => {
  // October 26: opening a command still hid its result behind a second click.
  const f = fixture()
  const loading = {outerHTML: "Loading…"}
  const output = {dataset: {inlineArtifact: "activity-command-output"},
    closest: () => f.outer, querySelector: () => loading}
  const nested = {dataset: {inlineArtifact: "activity-unopened-output"}, closest: () => f.response}
  f.outer.querySelectorAll = () => [output, nested]
  f.hook.mounted()
  f.outer.open = true
  f.rootListeners.get("toggle")({target: f.outer})
  assert.equal(f.pushed.length, 1)
  assert.equal(f.pushed[0][1].artifact, "activity-command-output")
  f.pushed[0][2]({html: "<pre>command not found</pre>"})
  assert.equal(loading.outerHTML, "<pre>command not found</pre>")
  f.outer.open = false
  f.rootListeners.get("toggle")({target: f.outer})
  assert.equal(f.pushed.length, 1)
})

test("a body opened before the page connects is opened again and loaded once it does", () => {
  // 2026-09-30: a heavy timeline takes seconds to connect. A fold opened meanwhile was closed by
  // the page's first live render, and nothing asked for its body.
  const f = fixture()
  f.response.dataset.artifact = "activity-1-output"
  f.response.open = true
  f.documentListeners.get("toggle")({target: f.response})

  // The first live render closes it.
  f.response.open = false
  f.hook.mounted()

  assert.equal(f.response.open, true)
  f.rootListeners.get("toggle")({target: f.response})
  assert.equal(f.pushed.length, 1)
  assert.equal(f.pushed[0][1].artifact, "activity-1-output")
  assert.equal(f.documentListeners.has("toggle"), false)
})

test("reconnecting retries an open command whose output reply was lost", () => {
  const f = fixture()
  let pending = {outerHTML: "Loading…"}
  const output = {dataset: {inlineArtifact: "activity-command-output"},
    closest: () => f.outer, querySelector: () => pending}
  f.outer.querySelectorAll = () => [output]
  f.hook.mounted()
  f.outer.open = true
  f.rootListeners.get("toggle")({target: f.outer})
  assert.equal(f.pushed.length, 1)
  // No response arrives before the connection drops.
  f.hook.reconnected()
  assert.equal(f.pushed.length, 2)
  f.pushed[1][2]({html: "<pre>command not found</pre>"})
  assert.equal(pending.outerHTML, "<pre>command not found</pre>")
  pending = null
  f.hook.reconnected()
  assert.equal(f.pushed.length, 2)
})

test("a late output reply never restores a body revoked while loading", () => {
  const f = fixture()
  const loading = {outerHTML: "Loading…"}
  f.response.querySelector = () => loading
  f.response.dataset.artifact = "activity-command-output"
  f.hook.mounted()
  f.response.open = true
  f.rootListeners.get("toggle")({target: f.response})
  f.response.dataset.revoked = "true"
  f.pushed[0][2]({html: "<pre>revoked body</pre>"})
  assert.equal(loading.outerHTML, "Loading…")
})

test("a revoked body is closed and never reopened by the reader's earlier state", () => {
  // Privacy wins over preserving selection. An expired, redacted or withdrawn
  // body must not be restored around whatever the reader had open before.
  const f = fixture()
  f.hook.mounted()
  f.outer.open = true
  f.response.open = true
  f.hook.beforeUpdate()
  f.response.dataset.revoked = "true"
  f.hook.updated()
  assert.equal(f.response.open, false)
  assert.equal(f.outer.open, true)

  // Nor may a late toggle on a revoked node ask the server to load it again.
  f.response.dataset.artifact = "work-turn-1-request"
  f.response.open = true
  f.rootListeners.get("toggle")({target: f.response})
  assert.equal(f.pushed.length, 0)
})

test("a timeline patch only writes the disclosures whose state needs restoring", () => {
  // A live update wrote the open property on every disclosure in the timeline.
  const f = fixture()
  f.hook.mounted()
  const writes = []
  for (const node of [f.outer, f.response]) {
    let open = node === f.outer
    Object.defineProperty(node, "open", {get() { return open }, set(value) { open = value; writes.push(node.id) }})
  }
  f.hook.beforeUpdate()
  f.hook.updated()
  assert.deepEqual(writes, [])
  f.hook.beforeUpdate()
  f.response.open = true
  writes.length = 0
  f.hook.updated()
  assert.deepEqual(writes, [f.response.id])
  assert.equal(f.response.open, false)
})

test("a new validation attempt preserves focus on the same retained response", () => {
  // The real 11th-attempt browser append preserved disclosure but dropped focus
  // to <body>. No-change refresh tests had missed this changed-DOM regression.
  const f = fixture()
  f.hook.mounted(); f.outer.open = true; f.response.open = true; f.body.focus()
  f.hook.beforeUpdate(); f.replaceFocusedBody(); f.outer.open = false; f.response.open = false
  f.hook.updated()
  assert.equal(f.response.open, true)
  assert.equal(f.document.activeElement, f.body)
  assert.equal(f.body.focusOptions.preventScroll, true)
})

test("a deep link opens and focuses its response after the connected view mounts", () => {
  // Real phone page-2 navigation arrived with response 11 closed after LiveView
  // connected. Native hash scrolling does not guarantee disclosure restoration.
  const f = fixture("#response-1-body")
  f.hook.mounted()
  assert.equal(f.outer.open, true)
  assert.equal(f.response.open, true)
  assert.equal(f.document.activeElement, f.body)
  assert.equal(f.body.scrollOptions.block, "start")
})

test("a fragment absent during mount is resolved when its exact body arrives", () => {
  const f = fixture("#response-1-body")
  f.nodes.delete(f.body.id); f.hook.mounted()
  f.hook.beforeUpdate(); f.nodes.set(f.body.id, f.body); f.hook.updated()
  assert.equal(f.response.open, true)
  assert.equal(f.document.activeElement, f.body)
})

test("a pending fragment never displaces the reader's newer focus", () => {
  const f = fixture("#response-1-body")
  f.nodes.delete(f.body.id); f.hook.mounted(); f.hook.beforeUpdate()
  const newer = {id: "reader-selected-control"}
  f.document.activeElement = newer
  f.nodes.set(f.body.id, f.body); f.hook.updated()
  assert.equal(f.document.activeElement, newer)
  assert.equal(f.body.scrollOptions, undefined)
})

test("refresh does not reopen a fragment disclosure the reader closed", () => {
  const f = fixture("#response-1-body")
  f.hook.mounted(); f.response.open = false; f.document.activeElement = f.document.body
  f.hook.beforeUpdate(); f.hook.updated()
  assert.equal(f.response.open, false)
})

test("focus is never restored across request-page changes or over a newer focus", () => {
  for (const changedPage of [true, false]) {
    const f = fixture()
    f.hook.mounted(); f.body.focus(); f.hook.beforeUpdate(); f.replaceFocusedBody()
    const newer = {id: "reader-selected-control"}
    if (changedPage) f.location.search = "?responses_page=2"
    else f.document.activeElement = newer
    f.hook.updated()
    assert.equal(f.document.activeElement, changedPage ? f.document.body : newer)
  }
})

test("malformed, missing and out-of-scope fragments do not alter focus", () => {
  for (const hash of ["#%not-encoding", "#missing", "#outside"]) {
    const f = fixture(hash)
    f.nodes.set("outside", {id: "outside", parentElement: null})
    f.hook.mounted(); f.hook.beforeUpdate(); f.hook.updated()
    assert.equal(f.response.open, false)
    assert.equal(f.document.activeElement, f.document.body)
  }
})

test("new local fragment navigation is handled and its listener is removed on unmount", () => {
  const f = fixture()
  f.hook.mounted(); f.location.hash = "#response-1-body"
  assert.equal(typeof f.listeners.get("hashchange"), "function")
  f.listeners.get("hashchange")()
  assert.equal(f.response.open, true)
  f.location.hash = ""; f.listeners.get("hashchange")()
  f.response.open = false
  f.location.hash = "#response%2D1%2Dbody"; f.listeners.get("hashchange")()
  assert.equal(f.response.open, true)
  f.hook.destroyed()
  assert.equal(f.listeners.has("hashchange"), false)
})

// Drafts went only on a confirmed send, a confirmed edit or a cancel, so
// abandoned text stayed readable for the life of the tab (2026-10-04 review).
test("a page drops the drafts nobody touched for a day as it mounts", () => {
  const map = new Map()
  const storage = {get length() { return map.size }, key: index => [...map.keys()][index] ?? null,
    getItem: key => map.has(key) ? map.get(key) : null, setItem: (key, value) => map.set(key, String(value)),
    removeItem: key => map.delete(key)}
  keepDraft(storage, "ryker:draft:/conversations/old:message", "abandoned", Date.now() - 25 * 60 * 60 * 1000)
  keepDraft(storage, "ryker:draft:/conversations/new:message", "kept", Date.now())

  fixture("", {storage}).hook.mounted()

  assert.equal(storage.getItem("ryker:draft:/conversations/old:message"), null)
  assert.equal(storage.getItem("ryker:draft:/conversations/new:message"), "kept")
})

// An edit sent before the socket dropped never hears back; the flag it left
// held every later Save and Cmd+Enter until a full reload (2026-10-04 review).
test("a reconnect reaches the conversation controls", () => {
  const f = fixture()
  f.hook.mounted()
  f.hook.reconnected()
  assert.equal(f.conversation.reconnects, 1)
})

test("a setup step follows its new status after a save and keeps manual toggles between saves", () => {
  const f = fixture()
  f.hook.mounted()
  f.outer.dataset.disclosureState = "missing"
  f.outer.open = true
  f.hook.beforeUpdate()
  f.outer.dataset.disclosureState = "saved"
  f.outer.open = false
  f.hook.updated()
  assert.equal(f.outer.open, false)
  f.outer.open = true
  f.hook.beforeUpdate()
  f.outer.open = false
  f.hook.updated()
  assert.equal(f.outer.open, true)
})
