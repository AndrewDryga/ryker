const duration = seconds => {
  const minutes = Math.floor(seconds / 60)
  const hours = Math.floor(minutes / 60)
  const days = Math.floor(hours / 24)
  const parts = days > 0 ? [[days, "day"], [hours % 24, "hour"]]
    : hours > 0 ? [[hours, "hour"], [minutes % 60, "minute"]] : [[minutes, "minute"]]
  return parts.filter(([count]) => count > 0)
    .map(([count, unit]) => `${count} ${unit}${count === 1 ? "" : "s"}`).join(" ")
}

export const formatCountdown = seconds => {
  if (seconds > 0 && seconds < 60) return "Next run in less than a minute"
  if (seconds <= 0 && seconds > -60) return "Due now"
  return seconds < 0 ? `Overdue by ${duration(-seconds)}` : `Next run in ${duration(seconds)}`
}

// Upcoming counts round down, so exactly 60 seconds becomes "less than a
// minute" one second later. Overdue counts change on the boundary itself.
const secondsUntilChange = seconds => {
  if (seconds > 0 && seconds < 60) return seconds
  const unit = Math.abs(seconds) >= 86400 ? 3600 : 60
  return seconds > 0 ? seconds % unit + 1 : unit - (-seconds % unit)
}

export const createScheduleCountdown = (element, options = {}) => {
  const now = options.now || (() => performance.now())
  const schedule = options.setTimeout || globalThis.setTimeout
  const cancel = options.clearTimeout || globalThis.clearTimeout
  let remaining = 0
  let observedAt = 0
  let timer = null
  const render = () => {
    const elapsed = now() - observedAt
    const seconds = remaining - Math.floor(elapsed / 1000)
    const text = formatCountdown(seconds)
    if (element.textContent !== text) element.textContent = text
    timer = schedule(render, Math.ceil(secondsUntilChange(seconds) * 1000 - elapsed % 1000))
  }
  const reset = () => {
    if (timer !== null) cancel(timer)
    remaining = Number(element.dataset.remainingSeconds)
    observedAt = now()
    if (Number.isFinite(remaining)) render()
  }
  return {
    mounted: reset,
    updated: reset,
    destroyed() { if (timer !== null) cancel(timer) }
  }
}

export const ScheduleCountdown = {
  mounted() { this.countdown = createScheduleCountdown(this.el); this.countdown.mounted() },
  updated() { this.countdown.updated() },
  destroyed() { this.countdown.destroyed() }
}
