// Keep confirmation tokens in the signed-in browser. Receipts contain only reviewed identifiers and outcomes.
export async function operatePacket(p, runtime = globalThis) {
  const origin = p.origin
  const base = "/operator/memory/reviews"
  const hash = /^[0-9a-f]{64}$/
  const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
  if (
    !origin ||
    runtime.location.origin !== origin ||
    !["preview", "apply", "verify", "undo"].includes(p.phase)
  ) {
    throw Error("Wrong tab or phase")
  }
  const result = { nonce: p.nonce, phase: p.phase, version: p.version, candidate: p.candidate, rows: [] }
  async function http(path, form) {
    const response = await runtime.fetch(path, {
      method: form ? "POST" : "GET",
      credentials: "same-origin",
      mode: "same-origin",
      redirect: "error",
      cache: "no-store",
      signal: AbortSignal.timeout(30000),
      headers: { Accept: "application/json" },
      ...(form ? { body: new URLSearchParams(form) } : {}),
    })
    if (response.headers.get("x-ryker-version") !== p.version) throw Error("wrong_served_version")
    if ([401, 403].includes(response.status)) throw Error("session_or_csrf_denied")
    if (![200, 404, 409].includes(response.status)) throw Error("unexpected_http_" + response.status)
    if (!response.headers.get("content-type")?.includes("application/json")) throw Error("not_product_json")
    return { status: response.status, data: await response.json() }
  }
  function timestamp(value) {
    if (typeof value !== "string") throw Error("bad_timestamp")
    const m = /^(\d{4}-\d\d-\d\d)[ T](\d\d:\d\d:\d\d)(?:\.(\d{1,6}))?(Z|[+-]\d\d:\d\d)?$/.exec(value)
    if (!m) throw Error("bad_timestamp")
    const seconds = new Date(m[1] + "T" + m[2] + (m[4] || "Z")).toISOString().slice(0, 19)
    return seconds + "." + (m[3] || "").padEnd(6, "0") + "Z"
  }
  function same(field, a, b) {
    if (a === null || b === null) return a === b
    if (field === "citations")
      return (
        Array.isArray(a) &&
        Array.isArray(b) &&
        a.every((x) => typeof x === "string" && hash.test(x)) &&
        b.every((x) => typeof x === "string" && hash.test(x)) &&
        JSON.stringify([...a].sort()) === JSON.stringify([...b].sort())
      )
    if (["occurrence_at", "latest_support", "latest_at"].includes(field)) return timestamp(a) === timestamp(b)
    if (["xid", "rev_xid"].includes(field)) return /^\d+$/.test(String(a)) && String(a) === String(b)
    return a === b
  }
  function mismatch(expected, actual, action) {
    const keys =
      action === "topic_to_history"
        ? ["id", "xid", "rev_xid", "version", "rev_fp", "latest_at", "title_sha", "summary_sha"]
        : [
            "id",
            "xid",
            "fp",
            "scope",
            "citations",
            "occurrence",
            "occurrences",
            "occurrence_at",
            "latest_support",
            "title_sha",
          ]
    if (!actual || !expected) return "missing_row"
    for (const key of keys) {
      if (!Object.hasOwn(actual, key) || !Object.hasOwn(expected, key)) return "missing_" + key
      try {
        if (!same(key, expected[key], actual[key])) return key
      } catch {
        return key
      }
    }
    return null
  }
  function receipt(value, row, digest, verify) {
    if (
      value?.digest !== digest ||
      value.action !== row.action ||
      value.source_id !== row.source.id ||
      value.target_id !== (row.target?.id ?? null) ||
      !["applied", "undone"].includes(value.state) ||
      (verify && typeof value.matches !== "boolean")
    )
      throw Error("unexpected_receipt")
    return { digest, state: value.state, ...(verify ? { matches: value.matches } : {}) }
  }
  const health = await runtime.fetch("/readyz", {
    mode: "same-origin",
    credentials: "same-origin",
    redirect: "error",
    cache: "no-store",
    signal: AbortSignal.timeout(30000),
  })
  if (health.status !== 200 || health.headers.get("x-ryker-version") !== p.version)
    throw Error("wrong_version_or_not_ready")
  for (const row of p.rows) {
    const id = row.source.id,
      target_id = row.target?.id ?? null,
      action = row.action
    if (
      !uuid.test(id) ||
      !["topic_to_history", "finding_to_timeline", "review_occurrence"].includes(action) ||
      (action === "review_occurrence" ? !uuid.test(target_id) || target_id === id : target_id !== null)
    )
      throw Error("bad_row")
    const path = base + "/" + action + "/" + id + (target_id ? "/" + target_id : "")
    const digest = row.preview_digest
    const summary = { id, action, target_id }
    // While the response may be lost, a unique product receipt survives the native write.
    if (p.phase !== "preview") {
      if (!hash.test(digest || "")) throw Error("bad_approved_digest")
      const prior = await http(base + "/receipts/" + digest)
      if (prior.status === 200) {
        const before = receipt(prior.data, row, digest, true)
        if (p.phase === "undo" && before.state === "applied") {
          if (!before.matches) {
            result.rows.push({ ...summary, outcome: "held", reason: "receipt_changed", digest })
            continue
          }
          if (typeof prior.data.token !== "string" || !prior.data.token) throw Error("malformed_receipt")
          const undone = await http(base + "/receipts/" + digest + "/undo", { _token: prior.data.token })
          if (undone.status !== 200) {
            result.rows.push({ ...summary, outcome: "held", reason: "undo_http_" + undone.status, digest })
            continue
          }
          const after = receipt(undone.data, row, digest, false)
          if (after.state !== "undone") throw Error("unexpected_receipt")
          result.rows.push({ ...summary, outcome: "receipt", ...after })
          continue
        }
        result.rows.push({ ...summary, outcome: "receipt", ...before })
        continue
      }
      if (prior.status !== 404) throw Error("receipt_unavailable")
      if (p.phase === "verify" || p.phase === "undo") {
        result.rows.push({ ...summary, outcome: "absent", digest })
        continue
      }
    }
    const check = await http(path)
    if (check.status !== 200) {
      result.rows.push({ ...summary, outcome: "held", reason: "preflight_http_" + check.status })
      continue
    }
    const body = check.data
    if (!hash.test(body?.digest || "") || typeof body.token !== "string" || !body.token)
      throw Error("malformed_preview")
    const problem =
      mismatch(row.source, body.source, action) ||
      (target_id
        ? mismatch(row.target, body.target, action)
        : body.target === null
          ? null
          : "unexpected_target")
    if (problem || (p.phase === "apply" && body.digest !== digest)) {
      result.rows.push({
        ...summary,
        outcome: "held",
        reason: problem ? "frozen_" + problem : "preview_changed",
      })
      continue
    }
    if (p.phase === "preview") {
      result.rows.push({ ...summary, outcome: "ready", digest: body.digest })
      continue
    }
    const committed = await http(path, { _token: body.token, digest })
    if (committed.status !== 200) {
      result.rows.push({ ...summary, outcome: "held", reason: "write_http_" + committed.status })
      continue
    }
    result.rows.push({ ...summary, outcome: "receipt", ...receipt(committed.data, row, digest, false) })
  }
  return result
}

const HEX = /^[0-9a-f]{64}$/
const ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
const OPERATIONS = ["finding_to_timeline", "review_occurrence", "topic_to_history"]
const previewFormat = "ryker-reviewed-memory-preview-v1"
const resultFormat = "ryker-reviewed-memory-receipts-v1"
function requireThat(condition, message) {
  if (!condition) throw Error(message)
}
async function sha(bytes) {
  const hash = await crypto.subtle.digest("SHA-256", bytes)
  return Array.from(new Uint8Array(hash), (b) => b.toString(16).padStart(2, "0")).join("")
}
export async function readCandidate(file, expectedHash, origin) {
  requireThat(
    file && file.size <= 2097152 && HEX.test(expectedHash),
    "Choose the reviewed file and enter its exact SHA-256.",
  )
  const bytes = await file.arrayBuffer()
  requireThat((await sha(bytes)) === expectedHash, "The reviewed file does not match its SHA-256.")
  const doc = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes))
  requireThat(
    doc.scope === new URL(origin).host &&
      Array.isArray(doc.rows) &&
      doc.rows.length > 0 &&
      doc.rows.length <= 500,
    "The file belongs to another installation or has an invalid row count.",
  )
  const seen = new Set()
  for (const row of doc.rows) {
    requireThat(
      OPERATIONS.includes(row?.action) && ID.test(row?.source?.id ?? "") && !seen.has(row.source.id),
      "The file contains an unknown action, invalid source or duplicate.",
    )
    requireThat(
      row.action === "review_occurrence"
        ? ID.test(row.target?.id ?? "") && row.target.id !== row.source.id
        : row.target == null,
      "The file contains an invalid target.",
    )
    seen.add(row.source.id)
  }
  return { rows: doc.rows, candidate: expectedHash, origin }
}
export async function archive(value) {
  const bytes = new TextEncoder().encode(JSON.stringify(value) + "\n")
  return { bytes, digest: await sha(bytes), value }
}
export function identity(publicRow, candidate) {
  return (
    publicRow?.id === candidate.source.id &&
    publicRow.action === candidate.action &&
    publicRow.target_id === (candidate.target?.id ?? null)
  )
}
export async function openPreview(file, expected, batch, version, phase = "apply") {
  requireThat(
    file && file.size <= 2097152 && HEX.test(expected),
    "Choose a saved preview and enter its SHA-256.",
  )
  const bytes = await file.arrayBuffer()
  requireThat((await sha(bytes)) === expected, "The saved preview does not match its SHA-256.")
  const value = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes))
  requireThat(
    value.format === previewFormat &&
      value.origin === batch.origin &&
      (value.version === version || (phase === "verify" && knownVersion(value.version))) &&
      value.candidate === batch.candidate &&
      Array.isArray(value.rows) &&
      value.rows.length === batch.rows.length,
    "The preview belongs to a different file, installation or release.",
  )
  requireThat(
    value.rows.every(
      (r, i) =>
        identity(r, batch.rows[i]) && (r.outcome === "held" || (r.outcome === "ready" && HEX.test(r.digest))),
    ),
    "The saved preview does not match the exact reviewed rows.",
  )
  return { value, digest: expected, bytes }
}
export async function runReview(
  phase,
  batch,
  version,
  preview,
  allowedUndo,
  progress,
  request = operatePacket,
) {
  requireThat(["preview", "apply", "verify", "undo"].includes(phase), "Unknown operation.")
  if (phase === "apply" || phase === "undo") {
    requireThat(preview?.value.version === version, "Generate a fresh preview before changing this release.")
  }
  const selected = []
  batch.rows.forEach((r, i) => {
    const approved = preview?.value.rows[i]
    if (phase === "preview") selected.push(r)
    else if (approved?.outcome === "ready" && (phase !== "undo" || allowedUndo.has(approved.digest)))
      selected.push({ ...r, preview_digest: approved.digest })
  })
  const rows = []
  for (let i = 0; i < selected.length; i += 8) {
    const group = selected.slice(i, i + 8)
    const result = await request({
      phase,
      origin: batch.origin,
      version,
      candidate: batch.candidate,
      rows: group,
    })
    requireThat(
      result.rows.length === group.length && result.rows.every((r, j) => identity(r, group[j])),
      "The server returned different records. Reopen the approved preview before resuming.",
    )
    rows.push(...result.rows)
    progress(rows.length, selected.length)
  }
  return archive({
    format: phase === "preview" ? previewFormat : resultFormat,
    phase,
    candidate: batch.candidate,
    origin: batch.origin,
    version,
    ...(phase !== "preview" ? { preview: preview.digest } : {}),
    rows,
  })
}
export function counts(rows) {
  const result = {}
  for (const r of rows) {
    const k =
      r.outcome === "receipt"
        ? r.state + (r.matches === false ? "_changed" : r.matches === true ? "_matches" : "")
        : r.outcome
    result[k] = (result[k] ?? 0) + 1
  }
  return result
}
export async function undoSelection(file, expected, preview) {
  requireThat(
    file && file.size <= 2097152 && HEX.test(expected),
    "Choose the apply receipt file and enter its SHA-256.",
  )
  const bytes = await file.arrayBuffer()
  requireThat((await sha(bytes)) === expected, "The receipt file does not match its SHA-256.")
  const doc = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes)),
    p = preview.value
  requireThat(
    doc.format === resultFormat &&
      doc.phase === "apply" &&
      doc.preview === preview.digest &&
      doc.origin === p.origin &&
      doc.version === p.version &&
      doc.candidate === p.candidate &&
      Array.isArray(doc.rows),
    "The receipts do not belong to this preview.",
  )
  const ready = p.rows.filter((r) => r.outcome === "ready")
  requireThat(
    doc.rows.length === ready.length &&
      doc.rows.every(
        (r, i) =>
          r.id === ready[i].id &&
          r.action === ready[i].action &&
          r.target_id === ready[i].target_id &&
          (r.outcome === "held" || (r.outcome === "receipt" && r.digest === ready[i].digest)),
      ),
    "The receipts do not match the preview rows.",
  )
  return new Set(doc.rows.filter((r) => r.outcome === "receipt" && r.state === "applied").map((r) => r.digest))
}
// Keep this aligned with scripts/elixir-release-version.sh, including source installs and prerelease tags.
export function knownVersion(value) {
  return typeof value === "string" && /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/.test(value)
}

function mount(root) {
  const field = (label, type) => {
    const l = document.createElement("label"),
      i = document.createElement("input")
    l.append(label + " ", i)
    i.type = type
    if (type === "file") i.accept = ".json,application/json"
    else {
      i.autocomplete = "off"
      i.spellcheck = false
      i.size = 65
    }
    const p = document.createElement("p")
    p.append(l)
    root.append(p)
    return i
  }
  const buttons = []
  let busy = false,
    latest,
    lastURL
  const actions = document.createElement("p"),
    status = document.createElement("p"),
    download = document.createElement("a")
  status.setAttribute("role", "status")
  download.hidden = true
  const candidates = field("Reviewed file", "file"),
    expected = field("Reviewed file SHA-256", "text")
  const saved = field("Saved preview (for resume)", "file"),
    approved = field("Approved preview SHA-256", "text")
  root.append(actions, status, download)
  const undo = document.createElement("details"),
    title = document.createElement("summary")
  title.textContent = "Undo an applied review"
  undo.append(title)
  root.append(undo)
  const undoFields = document.createElement("div")
  undo.append(undoFields)
  function undoInput(label, type) {
    const i = field(label, type)
    undoFields.append(i.parentElement.parentElement)
    return i
  }
  const receipt = undoInput("Apply receipt file", "file"),
    receiptHash = undoInput("Apply receipt SHA-256", "text")
  function button(place, label, fn) {
    const b = document.createElement("button")
    b.type = "button"
    b.textContent = label
    place.append(b, document.createTextNode(" "))
    buttons.push(b)
    b.addEventListener("click", async () => {
      if (busy) return
      busy = true
      for (const x of buttons) x.disabled = true
      for (const f of [candidates, expected, saved, approved, receipt, receiptHash]) f.disabled = true
      try {
        await fn()
      } catch (e) {
        status.textContent = "Stopped. " + e.message
      } finally {
        busy = false
        for (const x of buttons) x.disabled = false
        for (const f of [candidates, expected, saved, approved, receipt, receiptHash]) f.disabled = false
      }
    })
  }
  async function operate(phase) {
    const batch = await readCandidate(candidates.files[0], expected.value.trim(), location.origin)
    const health = await fetch("/readyz", {
      redirect: "error",
      mode: "same-origin",
      credentials: "same-origin",
      cache: "no-store",
      signal: AbortSignal.timeout(30000),
    })
    const version = health.headers.get("x-ryker-version")
    requireThat(
      health.status === 200 && knownVersion(version),
      "The controller is not ready or its release is unknown.",
    )
    let preview = null,
      selection = null
    if (phase !== "preview") {
      const typed = approved.value.trim()
      if (saved.files.length) preview = await openPreview(saved.files[0], typed, batch, version, phase)
      else {
        requireThat(
          latest &&
            latest.digest === typed &&
            latest.value.candidate === batch.candidate &&
            latest.value.origin === batch.origin &&
            latest.value.version === version,
          "Supply the exact SHA-256 of the current preview or import the saved preview.",
        )
        preview = latest
      }
      if (phase === "undo") selection = await undoSelection(receipt.files[0], receiptHash.value.trim(), preview)
    }
    const total =
      phase === "preview"
        ? batch.rows.length
        : phase === "undo"
          ? selection.size
          : preview.value.rows.filter((r) => r.outcome === "ready").length
    if (phase === "apply" || phase === "undo") {
      const verb = phase === "apply" ? "Apply" : "Undo"
      if (
        !window.confirm(
          verb +
            " up to " +
            total +
            " reviewed changes on " +
            location.host +
            "? Preview SHA-256 " +
            preview.digest,
        )
      )
        return
    }
    status.textContent = phase + " 0 of " + total + "."
    const out = await runReview(phase, batch, version, preview, selection, (n, t) => {
      status.textContent = phase + " " + n + " of " + t + "."
    })
    if (phase === "preview") latest = out
    const count = Object.entries(counts(out.value.rows))
      .map(([k, n]) => k.replaceAll("_", " ") + ": " + n)
      .join(", ")
    status.textContent = version + " · " + phase + " complete. " + count + ". SHA-256 " + out.digest
    if (lastURL) URL.revokeObjectURL(lastURL)
    lastURL = URL.createObjectURL(new Blob([out.bytes], { type: "application/json" }))
    download.href = lastURL
    download.download = "ryker-memory-" + phase + "-" + out.digest + ".json"
    download.textContent = phase === "preview" ? "Download preview" : "Download " + phase + " receipts"
    download.hidden = false
  }
  for (const [phase, label] of [
    ["preview", "Preview"],
    ["apply", "Apply approved preview"],
    ["verify", "Verify live receipts"],
  ])
    button(actions, label, () => operate(phase))
  button(undoFields, "Undo applied receipts", () => operate("undo"))
}
if (typeof document !== "undefined") {
  const root = document.getElementById("operator-reviewed-memory")
  if (root) mount(root)
}
