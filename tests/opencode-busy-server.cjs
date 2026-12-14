// An OpenCode 2 server for the cases of tests/opencode-delegation.sh that a
// real server cannot stage on demand. It keeps the messages of its one session
// «busy» in the order it stores them, answers the list newest first in pages
// whose cursor names the last message of the page, and stores a prompt under
// the id the client sends. A prompt is delivered once the run before it has
// ended, and GET /api/session/busy/message/<id> answers 404 until then; the
// wait route holds until the run going on has ended.
//   OPENCODE_BUSY_MS: an earlier run goes on for that many milliseconds after
//     the first request below /api, and ends with «earlier answer»
//   OPENCODE_BUSY_RUN_MS (default 500): the run time of a prompt; with 0 its
//     answer and its idle message carry the millisecond of the prompt
//   OPENCODE_BUSY_STEPS (default 1): the assistant messages of a prompt's run;
//     the last of them holds the text «pong»
//   OPENCODE_BUSY_FOREIGN=true: another client's prompt lands right before the
//     first prompt, and its run ends with «foreign answer» before that prompt
//     is delivered
//   OPENCODE_BUSY_FOLLOWER=true: another client's prompt follows the answer to
//     the first prompt with no idle message between, and its run ends with
//     «foreign answer» before the one idle message
//   OPENCODE_BUSY_FOLLOWER_MS (default 200): the run time of that other prompt
//   OPENCODE_BUSY_BACKGROUND=true: the run of the first prompt answers «interim
//     answer», then gets the result of a child session as a synthetic message
//     and goes on to its answer, as OpenCode 2.5.1 stores it
//   OPENCODE_BUSY_RECOVERED=true: a step of the run of the first prompt fails
//     with an error, the next step answers, and the run ends with the outcome
//     succeeded
//   OPENCODE_BUSY_INFO_DELAY_MS: GET /api/info answers after that delay
//   OPENCODE_BUSY_INFO_STATUS: GET /api/info answers that HTTP status with a
//     text body instead of the version
//   OPENCODE_BUSY_NO_WAIT=true: the wait route answers 404, as a server
//     without that experimental route does
// Started with `node -e "$(cat …)"`.
const http = require("node:http")
const env = process.env
const infoDelay = Number(env.OPENCODE_BUSY_INFO_DELAY_MS || 0)
const infoStatus = Number(env.OPENCODE_BUSY_INFO_STATUS || 0)
const busyMs = Number(env.OPENCODE_BUSY_MS || 0)
const runMs = Number(env.OPENCODE_BUSY_RUN_MS ?? 500)
const steps = Number(env.OPENCODE_BUSY_STEPS || 1)
const noWait = env.OPENCODE_BUSY_NO_WAIT === "true"
let foreign = env.OPENCODE_BUSY_FOREIGN === "true"
let follower = env.OPENCODE_BUSY_FOLLOWER === "true"
const followerMs = Number(env.OPENCODE_BUSY_FOLLOWER_MS || 200)
let background = env.OPENCODE_BUSY_BACKGROUND === "true"
let recovered = env.OPENCODE_BUSY_RECOVERED === "true"
// every message with the moment it is stored, in the order of storage
const stored = []
// the end of every run, in order
const ends = []
let started = 0
let counter = 0
const store = (at, message) => {
  const entry = { ...message, id: message.id ?? `msg_0busy${String(++counter).padStart(6, "0")}`, time: { created: at } }
  stored.push({ at, message: entry })
  return entry
}
// run: the user message at <at>, its assistant messages and its idle message; the end of the run
// with <next>, another client's prompt follows the answer at once, as OpenCode
// 2.5.1 delivers a prompt queued meanwhile: its run ends with «foreign
// answer», and only then comes the one idle message
// with <child>, the run answers «interim answer» first and then gets the result
// of a child session as a synthetic message, with no idle message between;
// with <failed>, a first step fails with an error before the run answers
function run(at, user, answer, ms, count, next = false, child = false, failed = false) {
  const message = store(at, { type: "user", ...user })
  if (failed) {
    store(Math.max(at + ms - 300, at), { type: "assistant", content: [], error: { name: "APIError", message: "the step failed" } })
  }
  if (child) {
    store(Math.max(at + ms - 300, at), { type: "assistant", content: [{ type: "text", text: "interim answer" }] })
    store(Math.max(at + ms - 200, at), { type: "synthetic", description: "child",
      text: '<background-result kind="subagent" state="completed" description="child">\nchild answer\n</background-result>',
      metadata: { source: "subagent", agent: "subagent", state: "completed" } })
  }
  for (let step = 1; step <= count; step++) {
    store(Math.max(at + ms - 100, at), { type: "assistant", content: step === count ? [{ type: "text", text: answer }] : [] })
  }
  let end = at + ms
  if (next) {
    store(end, { type: "user", text: "a prompt of another client" })
    store(end + followerMs, { type: "assistant", content: [{ type: "text", text: "foreign answer" }] })
    end += followerMs + 100
  }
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
    // the first request of the client starts the clock, the check that the port answers does not
    if (!started && address.pathname.startsWith("/api/")) {
      started = now
      if (busyMs) run(now - 1, { text: "an earlier prompt" }, "earlier answer", busyMs, 1)
    }
    const route = `${req.method} ${address.pathname}`
    console.log("REQUEST", route, address.search)
    switch (route) {
      case "GET /api/info":
        if (infoStatus) {
          res.writeHead(infoStatus, { "content-type": "text/plain" })
          return res.end(http.STATUS_CODES[infoStatus] ?? "error")
        }
        return setTimeout(() => json(res, { version: "2.0.0-busy" }), infoDelay)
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
          let at = Math.max(now, ends.at(-1) ?? 0)
          if (foreign) {
            foreign = false
            at = run(at, { text: "a prompt of another client" }, "foreign answer", 300, 1).end
          }
          message = run(at, { id: prompt.id, text: prompt.text }, "pong", runMs, steps, follower, background, recovered).message
          follower = false
          background = false
          recovered = false
        }
        return json(res, { data: { id: message.id, sessionID: "busy", type: "user", time: { created: now }, payload: { text: message.text }, delivery: prompt.delivery ?? "steer" } })
      }
      case "POST /api/experimental/session/busy/wait": {
        if (noWait) {
          console.log("NO WAIT ROUTE")
          return json(res, { message: "not found" }, 404)
        }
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
