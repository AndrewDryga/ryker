// File-backed responses let the lifecycle tests change the console while it runs.
import {readFileSync, writeFileSync} from "node:fs"
import {createServer} from "node:http"
import {join} from "node:path"

const [directory, host = "127.0.0.1", portFile = "port"] = process.argv.slice(2)
function read(name, fallback = "") {
  try { return readFileSync(join(directory, name), "utf8") }
  catch (error) { if (error.code === "ENOENT") return fallback; throw error }
}

const server = createServer((request, response) => {
  let code = 200, body
  switch (request.url) {
    case "/healthz": body = "ok\n"; break
    case "/metrics": body = read("metrics"); break
    case "/readyz":
      if (read("worker.drained")) {
        code = 503
        body = "not ready: no_eligible_workers\n"
      } else {
        code = Number(read("readyz.code", "200"))
        body = read("readyz.body", "ready\n")
      }
      break
    default: code = 404; body = "not found\n"
  }
  const version = read("version").trim()
  if (version) response.setHeader("x-ryker-version", version)
  response.writeHead(code, {"Content-Type": "text/plain", "Content-Length": Buffer.byteLength(body)})
  response.end(body)
})
server.listen(0, host, () => writeFileSync(join(directory, portFile), String(server.address().port)))
