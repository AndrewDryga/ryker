import {test} from "node:test"
import assert from "node:assert/strict"
import {createScheduleCountdown, formatCountdown} from "../../priv/static/schedule-countdown.mjs"

test("next run reads in days, hours and minutes, and never promises an overdue run", () => {
  for (const [seconds, text] of [
    [183600, "Next run in 2 days 3 hours"], [3660, "Next run in 1 hour 1 minute"],
    [120, "Next run in 2 minutes"], [60, "Next run in 1 minute"],
    [59, "Next run in less than a minute"], [0, "Due now"],
    [-59, "Due now"], [-60, "Overdue by 1 minute"], [-86400, "Overdue by 1 day"]
  ]) assert.equal(formatCountdown(seconds), text)
})

test("the countdown advances, accepts a new due time and stops after navigation", () => {
  let now = 1000
  let tick
  let cleared
  const element = {dataset: {remainingSeconds: "120"}, textContent: ""}
  const hook = createScheduleCountdown(element, {
    now: () => now,
    setTimeout: callback => { tick = callback; return 42 },
    clearTimeout: timer => { cleared = timer }
  })
  hook.mounted()
  assert.equal(element.textContent, "Next run in 2 minutes")
  now += 120000; tick()
  assert.equal(element.textContent, "Due now")
  now += 60000; tick()
  assert.equal(element.textContent, "Overdue by 1 minute")
  element.dataset.remainingSeconds = "3600"; hook.updated()
  assert.equal(element.textContent, "Next run in 1 hour")
  assert.equal(cleared, 42)
  cleared = null
  hook.destroyed()
  assert.equal(cleared, 42)
})

test("a countdown only wakes when its visible time can change", () => {
  // The server already rendered the label. Each schedule used to replace it
  // every second, including all 3,600 ticks in an unchanged hour.
  let now = 0, delay, tick, writes = 0
  const schedule = (callback, ms) => { tick = callback; delay = ms; return callback }
  let label = "Next run in 2 days"
  const element = {dataset: {remainingSeconds: String(2 * 86400 + 3599)},
    get textContent() { return label }, set textContent(value) { label = value; writes++ }}
  const hook = createScheduleCountdown(element, {
    now: () => now, setTimeout: schedule, clearTimeout() {}
  })
  hook.mounted()
  assert.deepEqual({delay, writes}, {delay: 3600000, writes: 0})
  now += delay + 125
  tick()
  assert.equal(label, "Next run in 1 day 23 hours")
  assert.equal(delay, 3600000 - 125, "a late tick does not shift the clock")
  element.dataset.remainingSeconds = "61"
  hook.updated()
  for (const [ms, expected] of [
    [2000, "Next run in less than a minute"], [59000, "Due now"],
    [60000, "Overdue by 1 minute"], [60000, "Overdue by 2 minutes"]
  ]) {
    assert.equal(delay, ms)
    now += ms
    tick()
    assert.equal(label, expected)
  }
  hook.destroyed()
})
