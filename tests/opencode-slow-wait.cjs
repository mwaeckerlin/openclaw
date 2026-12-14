// An OpenCode 2 server for the timeout case of tests/opencode-delegation.sh:
// it names a version on GET /api/info, creates the session «slow», queues its
// prompt and never delivers it, so the run never ends. The wait route
// answers at once for OPENCODE_SLOW_WAIT_AFTER_MS milliseconds after the
// prompt and holds every later wait for 60s, so a wait starts shortly before
// the deadline of the client; it logs HOLD for each wait it holds. Started
// with `node -e "$(cat …)"`.
const http = require("node:http")
const after = Number(process.env.OPENCODE_SLOW_WAIT_AFTER_MS)
let prompted = 0
const json = (res, body) => {
  res.writeHead(200, { "content-type": "application/json" })
  res.end(JSON.stringify(body))
}
http.createServer((req, res) => {
  let body = ""
  req.on("data", (chunk) => (body += chunk))
  req.on("end", () => answer(req, res, body))
}).listen(4096)

function answer(req, res, body) {
  const route = `${req.method} ${new URL(req.url, "http://localhost").pathname}`
  console.log("REQUEST", route)
  switch (route) {
    case "GET /api/info": return json(res, { version: "2.0.0-slow-wait" })
    case "POST /api/session": return json(res, { data: { id: "slow" } })
    case "POST /api/session/slow/prompt":
      prompted = Date.now()
      // the prompt keeps the id its client sent, as OpenCode 2 stores it
      return json(res, { data: { id: JSON.parse(body || "{}").id ?? "msg_slow", time: { created: prompted } } })
    case "POST /api/experimental/session/slow/wait": {
      const hold = Date.now() - prompted < after ? 0 : 60_000
      if (hold) console.log("HOLD", route)
      return setTimeout(() => { res.writeHead(204); res.end() }, hold)
    }
    case "GET /api/session/slow/message": return json(res, { data: [] })
    default:
      // the prompt is never delivered: OpenCode's answer for a message it does not hold
      if (route.startsWith("GET /api/session/slow/message/")) {
        res.writeHead(404, { "content-type": "application/json" })
        return res.end(JSON.stringify({ _tag: "MessageNotFoundError" }))
      }
      res.writeHead(404)
      res.end()
  }
}
