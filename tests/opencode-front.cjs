// A front for the OpenCode server in the delegation test, in the place of the
// proxy a deployment puts before its central OpenCode server: OpenCode 2 always
// asks for a password, and the sandbox holds none, so the front adds the Basic
// authentication of user `opencode` with OPENCODE_FRONT_PASSWORD to every request
// and forwards it to OPENCODE_FRONT_UPSTREAM, without a time limit, because a
// wait for the end of a run takes as long as the run. Listens on port 4096.
// Started with `node -e "$(cat …)"`.
const http = require("http")
const upstream = new URL(process.env.OPENCODE_FRONT_UPSTREAM)
const authorization = "Basic " + Buffer.from(`opencode:${process.env.OPENCODE_FRONT_PASSWORD}`).toString("base64")
http.createServer((req, res) => {
  const headers = { ...req.headers, host: upstream.host, authorization }
  const forward = http.request({ hostname: upstream.hostname, port: upstream.port, method: req.method, path: req.url, headers }, (answer) => {
    res.writeHead(answer.statusCode, answer.headers)
    answer.on("error", () => res.destroy())
    answer.pipe(res)
  })
  forward.on("error", (error) => {
    if (res.headersSent) return res.destroy()
    res.writeHead(502, { "content-type": "text/plain" })
    res.end(`front: ${error.message}`)
  })
  // a client that leaves ends its request upstream too
  res.on("close", () => { if (!res.writableFinished) forward.destroy() })
  req.pipe(forward)
}).listen(4096)
