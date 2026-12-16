// copied from hermes tests/opencode-front.cjs, 1.0.19
// A front for the OpenCode server in the delegation test, in the place of the
// proxy a deployment puts before its central OpenCode server: OpenCode 2 always
// asks for a password, and the sandbox holds none, so the front adds the Basic
// authentication of user `opencode` with OPENCODE_FRONT_PASSWORD to every request
// and forwards it to OPENCODE_FRONT_UPSTREAM, without a time limit, because a
// wait for the end of a run takes as long as the run. Listens on port 4096 and
// logs each request as REQUEST <method> <path and query>.
// Settings that stage what a proxy or an older server does on the way:
//   OPENCODE_FRONT_INFO_DELAY_MS: GET /api/info is forwarded after that delay
//   OPENCODE_FRONT_INFO_STATUS: GET /api/info answers with that HTTP status
//     and is not forwarded, as a proxy whose server is away answers, or with
//     404, as OpenCode 1 answers, which has no such route
//   OPENCODE_FRONT_INFO_HTML=true: GET /api/info answers 200 with an HTML
//     page and is not forwarded, as OpenCode 1 answers an unknown path with
//     its web app
//   OPENCODE_FRONT_NO_WAIT=true: the wait route answers 404, as a server
//     without that experimental route does, and logs NO WAIT ROUTE
//   OPENCODE_FRONT_HOLD_WAIT_AFTER_MS: a wait before the first prompt, or
//     within that many milliseconds after it, answers 204 at once and is not
//     forwarded, as a
//     server answers whose session is idle; a later wait is held for 60s
//     before it is forwarded, and logs HOLD
//   OPENCODE_FRONT_PAGE_LIMIT: a message list is asked of the server with
//     that limit in place of the one of the client, as a server serves that
//     caps the size of a page
// Started with `node -e "$(cat …)"`.
const http = require("http")
const env = process.env
const upstream = new URL(env.OPENCODE_FRONT_UPSTREAM)
const authorization = "Basic " + Buffer.from(`opencode:${env.OPENCODE_FRONT_PASSWORD}`).toString("base64")
const infoDelay = Number(env.OPENCODE_FRONT_INFO_DELAY_MS || 0)
const infoStatus = Number(env.OPENCODE_FRONT_INFO_STATUS || 0)
const infoHtml = env.OPENCODE_FRONT_INFO_HTML === "true"
const noWait = env.OPENCODE_FRONT_NO_WAIT === "true"
const holdAfter = env.OPENCODE_FRONT_HOLD_WAIT_AFTER_MS === undefined ? null : Number(env.OPENCODE_FRONT_HOLD_WAIT_AFTER_MS)
const pageLimit = env.OPENCODE_FRONT_PAGE_LIMIT
let prompted = 0
http.createServer((req, res) => {
  console.log("REQUEST", req.method, req.url)
  const address = new URL(req.url, "http://front")
  const path = address.pathname
  if (pageLimit && req.method === "GET" && /^\/api\/session\/[^/]+\/message$/.test(path)) {
    address.searchParams.set("limit", pageLimit)
    req.url = address.pathname + address.search
  }
  const wait = req.method === "POST" && /^\/api\/experimental\/session\/[^/]+\/wait$/.test(path)
  if (req.method === "POST" && /^\/api\/session\/[^/]+\/prompt$/.test(path) && !prompted) prompted = Date.now()
  if (req.method === "GET" && path === "/api/info" && infoStatus) {
    res.writeHead(infoStatus, { "content-type": "text/plain" })
    return res.end(`front: HTTP ${infoStatus}`)
  }
  if (req.method === "GET" && path === "/api/info" && infoHtml) {
    res.writeHead(200, { "content-type": "text/html; charset=utf-8" })
    return res.end("<!doctype html><html><head><title>OpenCode</title></head><body><div id=\"root\"></div></body></html>")
  }
  if (wait && noWait) {
    console.log("NO WAIT ROUTE")
    res.writeHead(404, { "content-type": "application/json" })
    return res.end(JSON.stringify({ message: "not found" }))
  }
  let delay = 0
  if (req.method === "GET" && path === "/api/info") delay = infoDelay
  if (wait && holdAfter !== null) {
    if (!prompted || Date.now() - prompted < holdAfter) {
      res.writeHead(204)
      return res.end()
    }
    console.log("HOLD", req.url)
    delay = 60_000
  }
  const forward = () => {
    const headers = { ...req.headers, host: upstream.host, authorization }
    const upstreamRequest = http.request({ hostname: upstream.hostname, port: upstream.port, method: req.method, path: req.url, headers }, (answer) => {
      res.writeHead(answer.statusCode, answer.headers)
      answer.on("error", () => res.destroy())
      answer.pipe(res)
    })
    upstreamRequest.on("error", (error) => {
      if (res.headersSent) return res.destroy()
      res.writeHead(502, { "content-type": "text/plain" })
      res.end(`front: ${error.message}`)
    })
    // a client that leaves ends its request upstream too
    res.on("close", () => { if (!res.writableFinished) upstreamRequest.destroy() })
    req.pipe(upstreamRequest)
  }
  if (!delay) return forward()
  // the body waits in the paused request until forward() pipes it upstream
  req.pause()
  const timer = setTimeout(forward, delay)
  res.on("close", () => clearTimeout(timer))
}).listen(4096)
