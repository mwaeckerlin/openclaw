// copied from hermes tests/opencode-id-order.cjs, 1.0.19; the ids of the client
// start with msg_openclaw, as opencode-delegate of this project sends them
// The properties of OpenCode 2 that opencode-delegate builds on, measured
// against the real server at OPENCODE_URL (the front that adds its password):
//   - a prompt sent with an id of the client is stored under that id
//   - the message list comes in the order the session stored the messages, not
//     sorted by id: the prompt's id sorts after every id the server makes, so
//     a list sorted by id would put it last
//   - a prompt queued while another run goes on waits in the inbox, where
//     GET /api/session/<id>/message/<id> answers 404 with MessageNotFoundError,
//     and is stored after the output of that run, and its first idle message
//     after it follows its answer
//   - the list pages newest first: the cursor of a page with order=desc, sent
//     as cursor=<next>&limit=<n>, gives the next older messages
//   - a prompt of another client queued while ours runs is stored after our
//     answer, with no idle message between
//   - a run in which the model calls a tool, and one in which it hands a task
//     to a subagent, store no user message between the prompt and the first
//     idle message after it, and the tool call stands there; the result of the
//     subagent comes as a synthetic message with the source subagent
// Prints what it measured; exit 0 when all hold. The model is the scripted
// model of tests/scripted-model, which answers from templates, among them the
// tool calls these prompts ask for; the proxy before it (tests/model-proxy.cjs
// at OPENCODE_MODEL_URL) holds the first request of a prompt marked [hold] until
// the test releases it, so a queued prompt is sent while the run before it
// surely goes on. The prompts carry ids in the form opencode-delegate sends;
// each request ends after 30s. Started with `node -e "$(cat …)"` in a
// container of the test network.
const base = process.env.OPENCODE_URL
// releases the held request, once the proxy holds it
const release = () => until("held request to the model", async () => (await (await fetch(process.env.OPENCODE_MODEL_URL + "/release",
  { method: "POST", signal: AbortSignal.timeout(30000) })).json()).released > 0)
async function request(method, path, body) {
  const response = await fetch(base + path, { method, headers: { "content-type": "application/json" },
    body: body && JSON.stringify(body), signal: AbortSignal.timeout(30000) })
  const text = await response.text()
  let data = null
  try { data = text ? JSON.parse(text) : null } catch {}
  return { status: response.status, text, data }
}
async function call(method, path, body) {
  const { status, text, data } = await request(method, path, body)
  if (status >= 300 || (text && data === null)) throw new Error(`${method} ${path}: HTTP ${status}: ${text}`)
  return data
}
const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
const ids = async (session, order) => (await call("GET", `/api/session/${session}/message?order=${order}&limit=100`)).data
// OpenCode starts the agent of a prompt on its own schedule, so a fixed pause
// can look before a run has started or ended: each step waits for the state it
// needs, asked every 500ms, and gives up after 600s
async function until(what, check) {
  for (let attempt = 0; attempt < 1200; attempt++) {
    if (await check()) return
    await pause(500)
  }
  throw new Error(`no ${what} within 600s`)
}
// the run of a prompt goes on: the session is listed as active
const running = (session) => until(`run in session ${session}`,
  async () => session in ((await call("GET", "/api/session/active")).data ?? {}))
// the run of a prompt has ended: the session stores an idle message after it
const settled = (session, id) => until(`idle message after ${id}`, async () => {
  const messages = await ids(session, "asc")
  const at = messages.findIndex((message) => message.id === id)
  return at >= 0 && messages.slice(at + 1).some((message) => message.type === "idle")
})
// the form of the ids opencode-delegate sends; a server id starts with a digit,
// so this id sorts after every id the server makes
const clientId = () => "msg_openclaw" + require("node:crypto").randomBytes(12).toString("hex")

;(async () => {
  // an idle session: the id is kept, and the list keeps the order of storage
  const session = (await call("POST", "/api/session", { title: "id and order" })).data.id
  const ours = clientId()
  const sent = (await call("POST", `/api/session/${session}/prompt`, { id: ours, text: "Reply with exactly: pong", delivery: "queue" })).data
  await settled(session, ours)
  const later = (await call("POST", `/api/session/${session}/prompt`, { text: "Reply again with exactly: pong" })).data.id
  await settled(session, later)
  const stored = (await call("GET", `/api/session/${session}/message/${ours}`)).data
  const desc = (await ids(session, "desc")).map((message) => message.id)
  const asc = (await ids(session, "asc")).map((message) => message.id)
  const keepsId = sent.id === ours && stored.id === ours && stored.type === "user"
  const storageOrder = later < ours && desc.includes(later) && desc.indexOf(later) < desc.indexOf(ours)
    && JSON.stringify([...asc].reverse()) === JSON.stringify(desc)

  // a busy session: the queued prompt waits in the inbox, then follows the output of the run before it
  const busy = (await call("POST", "/api/session", { title: "queued while busy" })).data.id
  const first = (await call("POST", `/api/session/${busy}/prompt`, { text: "[hold] Reply with exactly: first" })).data.id
  await running(busy)
  const queued = clientId()
  await call("POST", `/api/session/${busy}/prompt`, { id: queued, text: "Reply with exactly: pong", delivery: "queue" })
  const inbox = await request("GET", `/api/session/${busy}/message/${queued}`)
  const waiting = inbox.status
  await release()
  await settled(busy, queued)
  const messages = await ids(busy, "asc")
  const at = (id) => messages.findIndex((message) => message.id === id)
  const firstAnswer = messages.findIndex((message, index) => index > at(first) && message.type === "assistant")
  const end = messages.findIndex((message, index) => index > at(queued) && message.type === "idle")
  const answered = messages.findIndex((message, index) => index > at(queued) && message.type === "assistant")
  const queuedAfterRun = waiting === 404 && inbox.text.includes("MessageNotFoundError") && at(first) >= 0
    && firstAnswer > at(first) && at(queued) > firstAnswer && answered > at(queued) && end > answered
  // the cursor form of opencode-delegate, one message per page
  const newest = await call("GET", `/api/session/${busy}/message?order=desc&limit=1`)
  const cursor = newest.cursor?.next
  const older = typeof cursor === "string"
    ? await call("GET", `/api/session/${busy}/message?cursor=${encodeURIComponent(cursor)}&limit=1`) : null
  const paged = messages.length >= 2 && newest.data?.[0]?.id === messages.at(-1).id
    && older?.data?.[0]?.id === messages.at(-2).id

  // a prompt of another client queued while ours runs is stored after our
  // answer, and no idle message stands between them
  const shared = (await call("POST", "/api/session", { title: "prompt after ours" })).data.id
  const mine = clientId()
  await call("POST", `/api/session/${shared}/prompt`, { id: mine, text: "[hold] Reply with exactly: pong", delivery: "queue" })
  await running(shared)
  const next = (await call("POST", `/api/session/${shared}/prompt`, { text: "Reply with exactly: next", delivery: "queue" })).data.id
  await release()
  await settled(shared, next)
  const sharedMessages = await ids(shared, "asc")
  const where = (id) => sharedMessages.findIndex((message) => message.id === id)
  const mineAnswered = sharedMessages.findIndex((message, index) => index > where(mine) && message.type === "assistant")
  const nextAfterAnswer = where(mine) >= 0 && mineAnswered > where(mine) && where(next) > mineAnswered
    && !sharedMessages.slice(mineAnswered, where(next)).some((message) => message.type === "idle")

  // a run in which the model calls a tool, and one in which it hands a task to
  // a subagent: the messages between the prompt and the first idle message
  // after it hold the call and no user message
  // OpenCode 2 stores a call as a part of type tool that names the tool in name
  const tools = (message) => (message.content ?? []).filter((part) => part.type === "tool").map((part) => part.name).filter(Boolean)
  const show = (list) => list.map((message) => message.type + (message.type === "synthetic" ? `:${message.metadata?.source ?? ""}` : "")
    + (tools(message).length ? `(${tools(message).join(",")})` : ""))
  async function toolRun(title, text, tool) {
    const id = (await call("POST", "/api/session", { title })).data.id
    const prompt = clientId()
    await call("POST", `/api/session/${id}/prompt`, { id: prompt, text, delivery: "queue" })
    await settled(id, prompt)
    const list = await ids(id, "asc")
    const from = list.findIndex((message) => message.id === prompt)
    const to = list.findIndex((message, index) => index > from && message.type === "idle")
    const run = list.slice(from + 1, to)
    const holds = from >= 0 && to > from && !run.some((message) => message.type === "user")
      && run.some((message) => message.type === "assistant" && tools(message).includes(tool))
    // what the model did in place of the call, quoted, when the run holds no call of the tool
    const called = run.flatMap(tools)
    const said = run.filter((message) => message.type === "assistant").map((message) => (message.content ?? [])
      .filter((part) => part.type === "text").map((part) => part.text).join(" ").trim()).filter(Boolean)
    const missed = holds ? "" : called.includes(tool) ? `the run around the call of ${tool} is incomplete`
      : `the model called ${called.length ? called.join(", ") : "no tool"} in place of ${tool} and answered ${JSON.stringify(said)}; the parts of its messages: ${JSON.stringify(run.filter((message) => message.type === "assistant").map((message) => (message.content ?? []).map((part) => Object.fromEntries(Object.entries(part).filter(([, value]) => typeof value !== "object")))))}`
    return { id, prompt, list, from, to, holds, missed }
  }
  const globbed = await toolRun("tool run", "Use the glob tool once with the pattern *. Then reply with exactly: pong", "glob")
  const delegated = await toolRun("subagent run",
    "Use the subagent tool with the agent general to ask a subagent to reply with exactly: child answer. Then reply with exactly: pong", "subagent")
  // the subagent runs in the background: its result comes once its run has
  // ended, before or after the idle message of the run that started it
  let childResult = -1
  if (delegated.holds) {
    await until(`result of the subagent in ${delegated.id}`, async () => {
      delegated.list = await ids(delegated.id, "asc")
      childResult = delegated.list.findIndex((message) => message.type === "synthetic" && message.metadata?.source === "subagent")
      return childResult >= 0
    })
  }
  const subagentResult = delegated.holds && childResult > delegated.from

  console.log(JSON.stringify({ ours, sent: sent.id, stored: { id: stored.id, type: stored.type }, later, desc, asc,
    busy: { first, queued, waiting, inbox: inbox.text, order: messages.map((message) => `${message.type}:${message.id}`) },
    pages: { newest: newest.data?.map((message) => message.id), cursor, older: older?.data?.map((message) => message.id) },
    shared: { mine, next, order: sharedMessages.map((message) => `${message.type}:${message.id}`) },
    tool: show(globbed.list), subagent: show(delegated.list),
    subagentResultBeforeIdle: subagentResult && childResult < delegated.to }))
  console.log(`keeps the id: ${keepsId}; storage order: ${storageOrder}; queued after the run before it: ${queuedAfterRun}; pages newest first by cursor: ${paged}; a later prompt after our answer, no idle message between: ${nextAfterAnswer}; tool call inside the run: ${globbed.holds}; subagent call inside the run: ${delegated.holds}; result of the subagent as a synthetic message: ${subagentResult}`)
  for (const missed of [globbed.missed, delegated.missed].filter(Boolean)) console.log(`model: ${missed}`)
  process.exit(keepsId && storageOrder && queuedAfterRun && paged && nextAfterAnswer && globbed.holds && subagentResult ? 0 : 1)
})().catch((error) => {
  console.error(error.message)
  process.exit(1)
})
