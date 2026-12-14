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
// Prints what it measured; exit 0 when all hold. The model of the test answers
// after 2s, so a run goes on for that long, and the prompts carry ids in the
// form opencode-delegate sends. Started with `node -e "$(cat …)"` in a
// container of the test network.
const base = process.env.OPENCODE_URL
async function request(method, path, body) {
  const response = await fetch(base + path, { method, headers: { "content-type": "application/json" }, body: body && JSON.stringify(body) })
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
// can look before a run has started or ended on a loaded machine: each step
// waits for the state it needs, asked every 500ms, and gives up after 60s
async function until(what, check) {
  for (let attempt = 0; attempt < 120; attempt++) {
    if (await check()) return
    await pause(500)
  }
  throw new Error(`no ${what} within 60s`)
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
  const first = (await call("POST", `/api/session/${busy}/prompt`, { text: "Reply with exactly: first" })).data.id
  await running(busy)
  const queued = clientId()
  await call("POST", `/api/session/${busy}/prompt`, { id: queued, text: "Reply with exactly: pong", delivery: "queue" })
  const inbox = await request("GET", `/api/session/${busy}/message/${queued}`)
  const waiting = inbox.status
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
  await call("POST", `/api/session/${shared}/prompt`, { id: mine, text: "Reply with exactly: pong", delivery: "queue" })
  await running(shared)
  const next = (await call("POST", `/api/session/${shared}/prompt`, { text: "Reply with exactly: next", delivery: "queue" })).data.id
  await settled(shared, next)
  const sharedMessages = await ids(shared, "asc")
  const where = (id) => sharedMessages.findIndex((message) => message.id === id)
  const mineAnswered = sharedMessages.findIndex((message, index) => index > where(mine) && message.type === "assistant")
  const nextAfterAnswer = where(mine) >= 0 && mineAnswered > where(mine) && where(next) > mineAnswered
    && !sharedMessages.slice(mineAnswered, where(next)).some((message) => message.type === "idle")

  console.log(JSON.stringify({ ours, sent: sent.id, stored: { id: stored.id, type: stored.type }, later, desc, asc,
    busy: { first, queued, waiting, inbox: inbox.text, order: messages.map((message) => `${message.type}:${message.id}`) },
    pages: { newest: newest.data?.map((message) => message.id), cursor, older: older?.data?.map((message) => message.id) },
    shared: { mine, next, order: sharedMessages.map((message) => `${message.type}:${message.id}`) } }))
  console.log(`keeps the id: ${keepsId}; storage order: ${storageOrder}; queued after the run before it: ${queuedAfterRun}; pages newest first by cursor: ${paged}; a later prompt after our answer, no idle message between: ${nextAfterAnswer}`)
  process.exit(keepsId && storageOrder && queuedAfterRun && paged && nextAfterAnswer ? 0 : 1)
})().catch((error) => {
  console.error(error.message)
  process.exit(1)
})
