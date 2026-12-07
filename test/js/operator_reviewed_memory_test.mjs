import test from "node:test"
import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import {
  archive,
  counts,
  knownVersion,
  openPreview,
  operatePacket,
  readCandidate,
  runReview,
  undoSelection,
} from "../../priv/static/operator-reviewed-memory.mjs"

const origin = "https://operator.example",
  version = "1.0.1"
const sha = (v) => createHash("sha256").update(v).digest("hex")
const id = (n) => "00000000-0000-7000-8000-" + String(n).padStart(12, "0")
const topic = (n) => ({
  id: id(n),
  xid: String(n),
  rev_xid: String(n),
  version: 1,
  rev_fp: sha("rev" + n),
  latest_at: "2026-01-01T00:00:00.000001",
  title_sha: sha("title" + n),
  summary_sha: sha("summary" + n),
})
const rows = [1, 2, 3].map((n) => ({ action: "topic_to_history", source: topic(n) }))
const bytes = JSON.stringify({ scope: "operator.example", rows }),
  file = new Blob([bytes])
function fakeHost(servedVersion = () => version) {
  const live = new Map(rows.map((row) => [row.source.id, structuredClone(row.source)])),
    receipts = new Map(),
    writes = []
  const out = (status, data) =>
    new Response(JSON.stringify(data), {
      status,
      headers: { "content-type": "application/json", "x-ryker-version": servedVersion() },
    })
  const runtime = {
    location: { origin },
    async fetch(path, opts) {
      assert.equal(opts.credentials, "same-origin")
      assert.equal(opts.redirect, "error")
      if (path === "/readyz") return out(200, {})
      const parts = path.split("/")
      if (parts[4] === "receipts") {
        const receipt = receipts.get(parts[5])
        if (!receipt) return out(404, {})
        if (opts.method === "POST") {
          assert.equal(parts[6], "undo")
          assert.equal(opts.body.get("_token"), "synthetic-form")
          receipt.state = "undone"
          writes.push("undo " + receipt.source_id)
        }
        return out(200, { ...receipt, token: "synthetic-form" })
      }
      const source = live.get(parts[5])
      if (!source) return out(404, {})
      const digest = sha(JSON.stringify(source)),
        record = {
          digest,
          action: parts[4],
          source_id: source.id,
          target_id: null,
          state: "applied",
          matches: true,
        }
      if (opts.method === "POST") {
        assert.equal(opts.body.get("_token"), "synthetic-form")
        assert.equal(opts.body.get("digest"), digest)
        receipts.set(digest, record)
        writes.push("apply " + source.id)
        return out(200, record)
      }
      return out(200, {
        digest,
        token: "synthetic-form",
        source: { ...source, latest_at: source.latest_at + "Z" },
        target: null,
      })
    },
  }
  return { live, receipts, writes, run: (p) => operatePacket(p, runtime) }
}
test("the file and saved preview bind the exact installation, bytes, release and reviewed rows", async () => {
  await assert.rejects(readCandidate(file, "0".repeat(64), origin), /does not match/)
  await assert.rejects(readCandidate(file, sha(bytes), "https://another.example"), /installation/)
  const batch = await readCandidate(file, sha(bytes), origin),
    host = fakeHost()
  host.live.get(id(2)).latest_at = "2026-01-01T00:00:00.000002"
  const prev = await runReview("preview", batch, version, null, null, () => {}, host.run)
  assert.deepEqual(
    prev.value.rows.map((r) => r.outcome),
    ["ready", "held", "ready"],
  )
  assert.equal(prev.value.rows[1].reason, "frozen_latest_at")
  assert.deepEqual(host.writes, [])
  assert.ok(!new TextDecoder().decode(prev.bytes).includes("synthetic-form"))
  const saved = new Blob([prev.bytes])
  await assert.rejects(openPreview(saved, "0".repeat(64), batch, version), /SHA-256/)
  await assert.rejects(openPreview(saved, prev.digest, batch, "1.0.2"), /different/)
  const wrong = await archive({
    ...prev.value,
    rows: [prev.value.rows[2], prev.value.rows[1], prev.value.rows[0]],
  })
  await assert.rejects(openPreview(new Blob([wrong.bytes]), wrong.digest, batch, version), /exact reviewed/)
})
test("the same approved file can resume, verify current state and undo only proven matching receipts", async () => {
  const batch = await readCandidate(file, sha(bytes), origin),
    host = fakeHost()
  const prev = await runReview("preview", batch, version, null, null, () => {}, host.run)
  const approved = await openPreview(new Blob([prev.bytes]), prev.digest, batch, version)
  host.live.get(id(2)).xid = "new transaction"
  const applied = await runReview("apply", batch, version, approved, null, () => {}, host.run)
  assert.equal(applied.value.rows[1].outcome, "held")
  await runReview("apply", batch, version, approved, null, () => {}, host.run)
  assert.deepEqual(host.writes, ["apply " + id(1), "apply " + id(3)])
  const receipts = new Blob([applied.bytes])
  await assert.rejects(undoSelection(receipts, "0".repeat(64), approved), /SHA-256/)
  const allowed = await undoSelection(receipts, applied.digest, approved)
  assert.equal(allowed.size, 2)
  host.receipts.get(prev.value.rows[2].digest).matches = false
  const verified = await runReview("verify", batch, version, approved, null, () => {}, host.run)
  assert.deepEqual(counts(verified.value.rows), { applied_matches: 1, absent: 1, applied_changed: 1 })
  const undone = await runReview("undo", batch, version, approved, allowed, () => {}, host.run)
  assert.equal(undone.value.rows.length, 2)
  assert.equal(undone.value.rows[0].state, "undone")
  assert.equal(undone.value.rows[1].reason, "receipt_changed")
  assert.deepEqual(host.writes, ["apply " + id(1), "apply " + id(3), "undo " + id(1)])
})

test("an earlier release preview can verify live receipts while every new write needs a fresh preview", async () => {
  const batch = await readCandidate(file, sha(bytes), origin)
  let serving = "1.0.0"
  const host = fakeHost(() => serving)
  const earlier = await runReview("preview", batch, serving, null, null, () => {}, host.run)
  const applied = await runReview("apply", batch, serving, earlier, null, () => {}, host.run)
  serving = version
  const saved = new Blob([earlier.bytes])
  const approved = await openPreview(saved, earlier.digest, batch, version, "verify")
  const verified = await runReview("verify", batch, version, approved, null, () => {}, host.run)
  assert.equal(verified.value.version, version)
  assert.equal(verified.value.preview, earlier.digest)
  assert.deepEqual(counts(verified.value.rows), { applied_matches: rows.length })
  for (const phase of ["apply", "undo"]) {
    await assert.rejects(openPreview(saved, earlier.digest, batch, version, phase), /different/)
    await assert.rejects(runReview(phase, batch, version, approved, null, () => {}, host.run), /fresh preview/)
  }
  assert.equal(host.writes.length, applied.value.rows.length)
})
test("accepted version identities include releases, prereleases and immutable local builds", () => {
  assert.ok(knownVersion("1.2.3"))
  assert.ok(knownVersion("1.2.3-rc.2"))
  assert.ok(knownVersion("0.1.0-g" + "b".repeat(40)))
  assert.ok(knownVersion("0.1.0-dev"))
  for (const unknown of ["", "unknown", "v1.2.3", "01.2.3", "1.2.3-"]) assert.equal(knownVersion(unknown), false)
})
