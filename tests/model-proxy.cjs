// copied from hermes tests/model-proxy.cjs, 1.0.19
// A proxy between the OpenCode server of tests/opencode-delegation.sh and its
// model, the scripted model of tests/scripted-model at MODEL_PROXY_UPSTREAM.
// It forwards every request without the marks below, so the model sees the
// same prompt with or without a mark, and every answer as it is, so each answer
// comes from the model. A mark in the prompt changes only when and
// whether the first request of the prompt, whose last message is the prompt,
// reaches the model:
//   [slow <s>]   the request is forwarded after <s> seconds
//   [hold]       the request is forwarded once POST /release reaches the proxy,
//                which answers how many waiting requests it released;
//                POST /reset drops the held requests and lets every prompt
//                fail once again, at the start of each case
//   [fail-once <status>]  the first such request answers with that HTTP
//                status, such as 500 or 400, and is not forwarded
// A request whose client has left meanwhile is dropped and not forwarded.
// Requests without tools, such as the title of a session, and later steps of a
// run are forwarded at once. Logs each request to the model as
// REQUEST <method> <path> temperature=<t> seed=<s> <marks>, with the
// temperature and the seed the request carries, and each answer as
// ANSWER <status> <path>. Listens on port 4000. Started with
// `node -e "$(cat …)"`.
const http = require("http")
const upstream = new URL(process.env.MODEL_PROXY_UPSTREAM)
const text = (content) => typeof content === "string" ? content
  : Array.isArray(content) ? content.map((part) => part.text ?? "").join(" ") : ""
const MARK = /\[(slow \d+|hold|fail-once \d{3})\]/g
// the content of a message without the marks and the blanks after them
const unmarked = (content) => typeof content === "string" ? content.replace(/\[(slow \d+|hold|fail-once \d{3})\] */g, "")
  : Array.isArray(content) ? content.map((part) => typeof part.text === "string" ? { ...part, text: unmarked(part.text) } : part) : content
// the requests that wait for POST /release, each with its forward
let held = []
// the prompts whose first request has failed
const failed = new Set()
http.createServer((req, res) => {
  const chunks = []
  // a client that leaves takes its request out of the wait
  let left = false
  let timer
  res.on("close", () => {
    if (res.writableFinished) return
    left = true
    clearTimeout(timer)
    held = held.filter((waiting) => waiting.res !== res)
  })
  req.on("data", (chunk) => chunks.push(chunk))
  req.on("end", () => {
    const body = Buffer.concat(chunks)
    if (req.method === "POST" && req.url === "/reset") {
      // the start of a case: a request an earlier case left held is dropped,
      // so the next release cannot forward it, and every prompt may fail once again
      const dropped = held.splice(0)
      dropped.forEach((waiting) => waiting.res.destroy())
      failed.clear()
      console.log("RESET", dropped.length)
      res.writeHead(200, { "content-type": "application/json" })
      return res.end(JSON.stringify({ dropped: dropped.length }))
    }
    if (req.method === "POST" && req.url === "/release") {
      const released = held.splice(0)
      console.log("RELEASE", released.length)
      released.forEach((waiting) => waiting.forward())
      res.writeHead(200, { "content-type": "application/json" })
      return res.end(JSON.stringify({ released: released.length }))
    }
    let request = null
    try { request = JSON.parse(body.toString()) } catch {}
    const last = (request?.messages ?? []).at(-1)
    // the first step of a prompt: the agent offers tools, and the prompt is the last message
    const prompt = (request?.tools ?? []).length && last?.role === "user" ? text(last.content) : ""
    const marks = prompt.match(MARK) ?? []
    console.log("REQUEST", req.method, req.url, `temperature=${request?.temperature}`, `seed=${request?.seed}`, marks.join(" "))
    const sent = Array.isArray(request?.messages)
      ? Buffer.from(JSON.stringify({ ...request, messages: request.messages.map((message) => ({ ...message, content: unmarked(message.content) })) }))
      : body
    const forward = () => {
      if (left) return
      // the body goes out whole, with its new length
      const { "transfer-encoding": chunked, ...incoming } = req.headers
      const headers = { ...incoming, host: upstream.host, "content-length": sent.length }
      const outgoing = http.request({ hostname: upstream.hostname, port: upstream.port, method: req.method, path: req.url, headers }, (answer) => {
        console.log("ANSWER", answer.statusCode, req.url)
        res.writeHead(answer.statusCode, answer.headers)
        answer.on("error", () => res.destroy())
        answer.pipe(res)
      })
      outgoing.on("error", (error) => {
        if (res.headersSent) return res.destroy()
        res.writeHead(502, { "content-type": "text/plain" })
        res.end(`model proxy: ${error.message}`)
      })
      // a client that leaves ends its request upstream too
      res.on("close", () => { if (!res.writableFinished) outgoing.destroy() })
      outgoing.end(sent)
    }
    const failure = marks.find((mark) => mark.startsWith("[fail-once "))
    if (failure && !failed.has(prompt)) {
      failed.add(prompt)
      const status = Number(failure.slice(11, -1))
      console.log("ANSWER", status, "(fail-once)", req.url)
      res.writeHead(status, { "content-type": "application/json" })
      return res.end(JSON.stringify({ error: { message: "the model proxy fails the first request of this prompt",
        type: status >= 500 ? "server_error" : "invalid_request_error" } }))
    }
    if (marks.includes("[hold]")) return held.push({ res, forward })
    const slow = marks.find((mark) => mark.startsWith("[slow "))
    if (slow) {
      timer = setTimeout(forward, Number(slow.slice(6, -1)) * 1000)
      return
    }
    forward()
  })
}).listen(4000)
