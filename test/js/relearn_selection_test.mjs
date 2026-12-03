import assert from "node:assert/strict"
import test from "node:test"
import {RelearnSelection} from "../../priv/static/relearn-selection.mjs"

const key = "ryker:relearn-selection:v1"
function tabStorage(t, storage) {
  const previous = Object.getOwnPropertyDescriptor(globalThis, "sessionStorage")
  Object.defineProperty(globalThis, "sessionStorage", {value: storage, configurable: true})
  t.after(() => previous ? Object.defineProperty(globalThis, "sessionStorage", previous) : delete globalThis.sessionStorage)
}

function hook() {
  const calls = []
  const form = {dataset: {relearnScope: 'topic', relearnLimit: '16'}, addEventListener() {}, removeEventListener() {}}
  const el = {dataset: {}, closest: () => form}
  return { ...RelearnSelection, el, form, calls,
    pushEventTo(target, event, params) { assert.equal(target, el); calls.push([event, params]) }
  }
}

test("each tab restores its own saved snapshot on mount and reconnect", t => {
  const tab = new Map([[key, "first tab"]])
  tabStorage(t, {getItem: key => tab.get(key)})
  const picker = hook()
  picker.mounted()
  tab.set(key, "after a reload")
  picker.reconnected()
  assert.deepEqual(picker.calls, [
    ["restore-selection", {available: true, saved: "first tab"}],
    ["restore-selection", {available: true, saved: "after a reload"}]
  ])
})

test("the live form holds edits until restore includes previously saved selections", t => {
  tabStorage(t, {getItem: () => JSON.stringify({scope:"topic", items:[{id:"old", value:"tuple"}]})})
  const picker = hook()
  let acknowledge
  picker.pushEventTo = (_el, _event, _params, reply) => { acknowledge = reply }
  picker.mounted()
  assert.ok(picker.form.inert)
  acknowledge()
  assert.equal(picker.form.inert, false)
})

test("a pre-restore patch cannot erase a saved selection", t => {
  const writes = []
  tabStorage(t, {setItem: (...args) => writes.push(args)})
  const picker = hook()
  picker.updated()
  assert.deepEqual(writes, [])
  picker.el.dataset.relearnSaved = "server-accepted tuples"
  picker.updated()
  assert.deepEqual(writes, [[key, "server-accepted tuples"]])
})

test("navigation and rapid unchecking use the latest input before a server reply", t => {
  const writes = []
  tabStorage(t, {getItem: () => null, setItem: (_, value) => writes.push(JSON.parse(value))})
  const picker = hook()
  const replies = []
  picker.pushEventTo = (_el, _event, _params, reply) => { if (_event === 'restore-selection') reply(); else if (reply) replies.push(reply) }
  picker.mounted()
  const target = {matches: () => true, value: "tuple", checked: true, dataset: {relearnSource: "source"}}
  picker.form.querySelectorAll = () => target.checked ? [target] : []
  picker.change({target})
  assert.deepEqual(writes.at(-1).items, [{id:"source", value:"tuple"}])
  target.checked = false
  picker.change({target})
  assert.deepEqual(writes.at(-1).items, [])
  picker.el.dataset.relearnSaved = JSON.stringify({scope:"topic", items:[{id:"source", value:"tuple"}]})
  replies.shift()()
  assert.deepEqual(writes.at(-1).items, [])
  picker.el.dataset.relearnSaved = JSON.stringify({scope:"topic", items:[]})
  replies.shift()()
  assert.deepEqual(writes.at(-1).items, [])
})

test("clear empties the native submission and a new choice immediately, before a reply", t => {
  const writes = []
  tabStorage(t, {getItem: () => null, setItem: (_, value) => writes.push(JSON.parse(value))})
  const picker = hook()
  picker.mounted()
  const first = {value: "old", checked: true, dataset: {relearnSource: "first"}}
  const second = {value: "new", checked: false, disabled: true, matches: () => true, dataset: {relearnSource: "second"}}
  let hidden = [{remove: () => {hidden = []}}]
  const submit = {disabled: false}
  picker.form.querySelectorAll = selector => {
    if (selector === "input[data-relearn-source]") return [first, second]
    if (selector === "input[data-relearn-id]") return hidden
    return [first, second].filter(input => input.checked)
  }
  picker.form.querySelector = () => submit
  picker.clear({target: {closest: () => true}})
  assert.equal(submit.disabled, true)
  assert.equal(first.checked, false)
  assert.equal(second.disabled, false)
  assert.equal(hidden.length, 0)
  second.checked = true
  picker.change({target: second})
  assert.deepEqual(writes.at(-1).items, [{id:"second", value:"new"}])
})

test("unavailable storage and oversized snapshots are reported to LiveView", t => {
  const picker = hook()
  tabStorage(t, {
    getItem: () => "x".repeat(10001),
    setItem: () => { throw Error("disabled") }
  })
  picker.restore()
  assert.deepEqual(picker.calls.pop(), ["restore-selection", {available: true, saved: null}])
  picker.el.dataset.relearnSaved = "accepted"
  picker.updated()
  assert.deepEqual(picker.calls.pop(), ["storage-unavailable", {}])
})
