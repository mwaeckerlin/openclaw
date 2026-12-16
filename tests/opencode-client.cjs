// copied from hermes tests/opencode-client.cjs, 1.0.19; the prompt of
// opencode-delegate carries an id that starts with msg_openclaw in this project
// A second client of the real OpenCode 2 server in tests/opencode-delegation.sh,
// beside opencode-delegate: it prompts the same session as another client
// would, creates and prompts a child session of it, or reads what the session
// stored. Commands, given as the arguments of the script:
//   ["session"]                  creates a session and prints its id
//   ["prompt", <session>, <text>] prompts the session and returns once its run
//                                goes on
//   ["after-ours", <session>, <text>] waits until the prompt of opencode-delegate
//                                (an id that starts with msg_openclaw) is a message
//                                of the session and its run goes on, then
//                                prompts the session
//   ["child", <session>, <text>] waits as after-ours does, then creates a child
//                                session of the session, prompts it and returns
//                                once its run has ended, at most after 600s, so
//                                its result reaches the run of the session
//   ["messages", <session>]      prints the type of each message of the session
//                                and, for a synthetic message, its source
//   ["answer", <session>]        prints the text of the newest assistant message
//                                of the session that holds text
//   ["around", <session>]        prints the text of the newest assistant message
//                                before the result of the subagent and, on the
//                                next line, that of the first one after it
//   ["ended", <session>]         prints when the newest idle message of the
//                                session was stored, in seconds since 1970
// Each step waits for the state it needs, asked every 500ms, for at most 120s;
// each request ends after 30s. The server is at OPENCODE_URL (the front that
// adds its password). Started with `node -e "$(cat …)"`.
const base = process.env.OPENCODE_URL
// with `node -e <script> <arguments…>`, the arguments follow the path of node
const [command, session, text] = process.argv.slice(1)
async function call(method, path, body) {
  const response = await fetch(base + path, { method, headers: { "content-type": "application/json" },
    body: body && JSON.stringify(body), signal: AbortSignal.timeout(30000) })
  const answer = await response.text()
  if (response.status >= 300) throw new Error(`${method} ${path}: HTTP ${response.status}: ${answer}`)
  return answer ? JSON.parse(answer) : null
}
const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
async function until(what, check, seconds = 120) {
  for (let attempt = 0; attempt < seconds * 2; attempt++) {
    if (await check()) return
    await pause(500)
  }
  throw new Error(`no ${what} within ${seconds}s`)
}
const messages = async (id) => (await call("GET", `/api/session/${id}/message?order=asc&limit=200`)).data
const running = async (id) => id in ((await call("GET", "/api/session/active")).data ?? {})
const prompt = (id, words) => call("POST", `/api/session/${id}/prompt`, { text: words, delivery: "queue" })
// the prompt of opencode-delegate is a message of the session, and a run goes on
const ours = (id) => until(`prompt of opencode-delegate running in ${id}`, async () =>
  (await messages(id)).some((message) => message.type === "user" && String(message.id).startsWith("msg_openclaw")) && await running(id))

;(async () => {
  switch (command) {
    case "session":
      return console.log((await call("POST", "/api/session", { title: "delegation test" })).data.id)
    case "prompt": {
      const sent = await prompt(session, text)
      await until(`run in ${session}`, () => running(session))
      return console.log(sent.data.id)
    }
    case "after-ours": {
      await ours(session)
      return console.log((await prompt(session, text)).data.id)
    }
    case "child": {
      await ours(session)
      const child = (await call("POST", "/api/session", { title: "child of the delegation test", parentID: session })).data.id
      await prompt(child, text)
      await until(`end of the run of the child ${child}`, async () =>
        !await running(child) && (await messages(child)).some((message) => message.type === "idle"), 600)
      return console.log(child)
    }
    case "messages":
      return console.log((await messages(session)).map((message) =>
        message.type + (message.type === "synthetic" ? `:${message.metadata?.source ?? ""}` : "")).join(" "))
    case "answer":
      return console.log((await messages(session)).filter((message) => message.type === "assistant").reverse()
        .map((message) => (message.content ?? []).filter((part) => part.type === "text").map((part) => part.text).join("\n").trim())
        .find(Boolean) ?? "")
    case "around": {
      // the text of the newest assistant message before the result of the
      // subagent and of the first one after it, one line each
      const list = await messages(session)
      const at = list.findIndex((message) => message.type === "synthetic" && message.metadata?.source === "subagent")
      const said = (message) => (message?.content ?? []).filter((part) => part.type === "text").map((part) => part.text).join(" ").replace(/\s+/g, " ").trim()
      const assistant = (message) => message.type === "assistant" && said(message)
      if (at < 0) throw new Error(`no result of a subagent in ${session}`)
      return console.log(said(list.slice(0, at).filter(assistant).at(-1)) + "\n" + said(list.slice(at + 1).find(assistant)))
    }
    case "ended": {
      const idle = (await messages(session)).filter((message) => message.type === "idle").at(-1)
      if (typeof idle?.time?.created !== "number") throw new Error(`no idle message with a time in ${session}: ${JSON.stringify(idle)}`)
      return console.log(Math.floor(idle.time.created / 1000))
    }
    default:
      throw new Error(`unknown command ${command}`)
  }
})().catch((error) => {
  console.error(error.message)
  process.exit(1)
})
