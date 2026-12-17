// copied from hermes tests/scripted-model/scripted-model.cjs, 1.0.19, with the
// files beside it; tool-arguments.json adds the calls of the tools exec and
// write, with which the cron agent turns of tests/stack-security.sh run a
// command and write a file in the sandbox, where this model stands in the
// place of LiteLLM, and a reply puts
// the text of the newest tool result where it says {tool result}
// The model of the OpenCode servers in tests/opencode-delegation.sh and
// tests/opencode-id-order.cjs. It answers from templates, so a run takes the
// same steps every time; no real model is tested. The proxy of
// tests/model-proxy.cjs stands before it and sets when a request arrives.
// It answers GET /v1/models and POST /v1/chat/completions of the
// OpenAI-compatible API of Ollama, streamed (stream: true) and plain, and
// chooses the answer from the request:
//   - a request without tools, such as the title of a session: FIXED
//   - the newest user message that says «with exactly:» is the prompt; where
//     it says «Use the <tool> tool», the answer calls that tool with its
//     arguments of tool-arguments.json, until a tool result follows the prompt
//   - where it says «Reply to every later message with exactly: <text>», the
//     answer is that text once an assistant message follows the prompt
//   - else the text after its last «reply with exactly:», up to a period, with
//     the text of the newest tool result after the prompt in place of
//     {tool result}
// The files beside this script hold the answers in the wire format of the
// OpenAI-compatible endpoint of Ollama: text.* a text, tool-call.* a tool
// call, .sse streamed and .json plain, and models.json the model list; the
// answer puts its values where a file says {{name}}. No answer of Ollama is
// stored in this repository or its history, so the files follow the format
// that openai/openai.go of github.com/ollama/ollama writes: chunks of
// chat.completion.chunk with system_fingerprint fp_ollama, the whole tool call
// in one delta, finish_reason stop or tool_calls, and the usage in a chunk of
// its own without choices, which Ollama sends only when the request asks for
// it with stream_options.include_usage.
// Logs each answer as ANSWER <status> <method> <path> <kind> <what>. Listens
// on port 8000. Started as `node <directory>/scripted-model.cjs`.
const http = require("http")
const fs = require("fs")
const path = require("path")
const template = (name) => fs.readFileSync(path.join(__dirname, name), "utf8")
const ARGUMENTS = JSON.parse(template("tool-arguments.json"))
const FIXED = "Delegation test"
const text = (content) => typeof content === "string" ? content
  : Array.isArray(content) ? content.map((part) => part.text ?? "").join(" ") : ""
// the ids of the tool calls, numbered in the form of Ollama, call_ and 8 characters
let calls = 0

function choose(request) {
  const messages = request.messages ?? []
  if (!(request.tools ?? []).length) return { kind: "text", text: FIXED }
  const at = messages.findLastIndex((message) => message.role === "user" && /with exactly: /i.test(text(message.content)))
  const prompt = at >= 0 ? text(messages[at].content) : ""
  const after = messages.slice(at + 1)
  const tool = prompt.match(/Use the (\w+) tool/)?.[1]
  if (tool && !after.some((message) => message.role === "tool")) {
    return { kind: "tool-call", tool, arguments: argumentsOf(request, tool), call: `call_${String(++calls).padStart(8, "0")}` }
  }
  const later = prompt.match(/Reply to every later message with exactly: ([^.\n]+)/)?.[1]
  if (later && after.some((message) => message.role === "assistant")) return { kind: "text", text: later.trim() }
  const reply = prompt.replace(/Reply to every later message with exactly: [^.\n]+/, "").match(/.*reply(?: again)? with exactly: ([^.\n]+)/is)?.[1]
  const result = text(after.findLast((message) => message.role === "tool")?.content).trim()
  return { kind: "text", text: (reply?.trim() || FIXED).replace("{tool result}", result) }
}

// The schema of the tool in the request names the keys OpenCode reads. No
// recorded call of the subagent tool of OpenCode 2 exists, so a key takes the
// value of tool-arguments.json of the same name, or of a name it contains or that contains
// it, such as subagent_type the value of agent.
function argumentsOf(request, tool) {
  const given = ARGUMENTS[tool] ?? {}
  const keys = Object.keys(request.tools.find((offered) => offered.function?.name === tool)?.function?.parameters?.properties ?? {})
  if (!keys.length) return given
  const value = (key) => given[key] ?? Object.entries(given)
    .find(([name]) => key.toLowerCase().includes(name) || name.includes(key.toLowerCase()))?.[1]
  return Object.fromEntries(keys.map((key) => [key, value(key)]).filter(([, found]) => found !== undefined))
}

// a value goes into a JSON string of the file, escaped as JSON escapes it
const fill = (template, values) => template.replace(/\{\{(\w+)\}\}/g, (_, name) => JSON.stringify(String(values[name])).slice(1, -1))

http.createServer((req, res) => {
  const chunks = []
  req.on("data", (chunk) => chunks.push(chunk))
  req.on("end", () => {
    if (req.method === "GET" && req.url === "/v1/models") {
      console.log("ANSWER 200", req.method, req.url, "models")
      res.writeHead(200, { "content-type": "application/json; charset=utf-8" })
      return res.end(template("models.json"))
    }
    let request = null
    try { request = JSON.parse(Buffer.concat(chunks).toString()) } catch {}
    if (req.method !== "POST" || req.url !== "/v1/chat/completions" || !Array.isArray(request?.messages)) {
      console.log("ANSWER 404", req.method, req.url)
      res.writeHead(404, { "content-type": "text/plain" })
      return res.end("404 page not found")
    }
    const answer = choose(request)
    const values = { model: request.model, text: answer.text, tool: answer.tool, arguments: JSON.stringify(answer.arguments), call: answer.call }
    let body = fill(template(`${answer.kind}.${request.stream ? "sse" : "json"}`), values)
    if (request.stream && !request.stream_options?.include_usage) body = body.split("\n\n").filter((event) => !event.includes('"usage"')).join("\n\n")
    console.log("ANSWER 200", req.method, req.url, answer.kind, answer.kind === "tool-call" ? `${answer.tool} ${values.arguments}` : JSON.stringify(answer.text))
    res.writeHead(200, { "content-type": request.stream ? "text/event-stream" : "application/json; charset=utf-8" })
    res.end(body)
  })
}).listen(8000)
