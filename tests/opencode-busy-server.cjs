// An OpenCode 2 server for the two cases of tests/opencode-delegation.sh that
// the real server cannot stage on demand: a run whose answer and idle message
// carry the millisecond of its prompt, and a run that stores a failed step and
// still ends with the outcome succeeded. It keeps the messages of its one
// session «busy» in the order it stores them, answers the list newest first in
// pages whose cursor names the last message of the page, and stores a prompt
// under the id the client sends. A prompt is delivered once the run before it
// has ended, and GET /api/session/busy/message/<id> answers 404 until then;
// the wait route holds until the run going on has ended.
//   OPENCODE_BUSY_RUN_MS (default 500): the run time of a prompt; with 0 its
//     answer and its idle message carry the millisecond of the prompt
//   OPENCODE_BUSY_RECOVERED=true: a step of the run of the first prompt fails
//     with an error, the next step answers, and the run ends with the outcome
//     succeeded
// Started with `node -e "$(cat …)"`.
const http = require("node:http")
const env = process.env
const runMs = Number(env.OPENCODE_BUSY_RUN_MS ?? 500)
let recovered = env.OPENCODE_BUSY_RECOVERED === "true"
// every message with the moment it is stored, in the order of storage
const stored = []
// the end of every run, in order
const ends = []
let counter = 0
const store = (at, message) => {
  const entry = { ...message, id: message.id ?? `msg_0busy${String(++counter).padStart(6, "0")}`, time: { created: at } }
  stored.push({ at, message: entry })
  return entry
}
// run: the user message at <at>, its answer and its idle message; with
// <failed>, a first step fails with an error before the run answers
function run(at, user, answer, ms, failed = false) {
  const message = store(at, { type: "user", ...user })
  if (failed) {
    store(Math.max(at + ms - 300, at), { type: "assistant", content: [], error: { name: "APIError", message: "the step failed" } })
  }
  store(Math.max(at + ms - 100, at), { type: "assistant", content: [{ type: "text", text: answer }] })
  const end = at + ms
  store(end, { type: "idle", outcome: "succeeded" })
  ends.push(end)
  return { message, end }
}
// the end of the run going on at <now>, or 0 when the session is idle
const running = (now) => ends.find((end) => end > now) ?? 0
const visible = (now) => stored.filter((entry) => entry.at <= now).map((entry) => entry.message)
const json = (res, body, status = 200) => {
  res.writeHead(status, { "content-type": "application/json" })
  res.end(JSON.stringify(body))
}

http.createServer((req, res) => {
  let body = ""
  req.on("data", (chunk) => (body += chunk))
  req.on("end", () => {
    const now = Date.now()
    const address = new URL(req.url, "http://localhost")
    const route = `${req.method} ${address.pathname}`
    console.log("REQUEST", route, address.search)
    switch (route) {
      case "GET /api/info": return json(res, { version: "2.0.0-busy" })
      case "POST /api/session": return json(res, { data: { id: "busy" } })
      case "GET /api/session/active": return json(res, { data: running(now) ? { busy: {} } : {} })
      case "POST /api/session/busy/prompt": {
        const prompt = JSON.parse(body || "{}")
        if (prompt.id !== undefined && !String(prompt.id).startsWith("msg_")) {
          return json(res, { _tag: "InvalidRequestError", message: 'Expected a string starting with "msg_"' }, 400)
        }
        const earlier = stored.find((entry) => entry.message.id === prompt.id && prompt.id !== undefined)
        let message = earlier?.message
        if (!message) {
          const at = Math.max(now, ends.at(-1) ?? 0)
          message = run(at, { id: prompt.id, text: prompt.text }, "pong", runMs, recovered).message
          recovered = false
        }
        return json(res, { data: { id: message.id, sessionID: "busy", type: "user", time: { created: now }, payload: { text: message.text }, delivery: prompt.delivery ?? "steer" } })
      }
      case "POST /api/experimental/session/busy/wait": {
        const end = running(now)
        return setTimeout(() => { res.writeHead(204); res.end() }, end ? end - now : 0)
      }
      default:
        if (req.method === "GET" && address.pathname.startsWith("/api/session/busy/message/")) {
          // a prompt is a message of the session once it is delivered, 404 before
          const id = address.pathname.slice("/api/session/busy/message/".length)
          const message = visible(now).find((entry) => entry.id === id)
          return message ? json(res, { data: message }) : json(res, { _tag: "MessageNotFoundError", messageID: id }, 404)
        }
        res.writeHead(404)
        return res.end()
      case "GET /api/session/busy/message": {
        const type = address.searchParams.get("type")
        const limit = Number(address.searchParams.get("limit") || 50)
        const cursor = address.searchParams.get("cursor")
        let list = visible(now).filter((message) => !type || message.type === type).reverse()
        if (!cursor && address.searchParams.get("order") === "asc") list.reverse()
        if (cursor) {
          const after = JSON.parse(Buffer.from(cursor, "base64url").toString()).id
          list = list.slice(list.findIndex((message) => message.id === after) + 1)
        }
        const page = list.slice(0, limit)
        const next = list.length > limit ? Buffer.from(JSON.stringify({ id: page.at(-1).id })).toString("base64url") : undefined
        return json(res, { data: page, cursor: { next } })
      }
    }
  })
}).listen(4096)
