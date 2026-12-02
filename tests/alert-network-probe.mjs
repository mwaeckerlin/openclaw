// The probe of tests/alert-network.sh, run with node from standard input in a
// container that stands in the network gateway-grafana alone, as Grafana and
// Alertmanager stand there.
//
// Arguments: <name>=<address>… of every other container in that network.
// It tries every TCP port of each, asks every port that takes a connection
// what an unknown caller gets (the root, the Control UI, the plugin page, the
// webhooks, the APIs, the alert route and the websocket, all without a
// token), prints that measurement as one line «MEASURED <json>», and then one
// line «PASS <contract>» or «FAIL <contract>: <detail>» per contract.
import dns from "node:dns/promises"
import net from "node:net"

const RELAY = "openclaw-alert-relay"
const RELAY_PORT = 8080
const ALERT_PATH = process.env.ALERT_PATH || "/alerts"
const ALERT_TOKEN = process.env.ALERT_TOKEN
// the body limit of the alert route (MAX_ALERT_BODY in
// files/litellm-subscription/index.js, client_max_body_size in
// files/alert-relay.conf)
const ALERT_BODY_LIMIT = 1024 * 1024

const hosts = process.argv.slice(2).map((entry) => {
  const [name, address] = entry.split("=")
  return { name, address: address.split("/")[0] }
})

// a closed port of a container on the same bridge refuses at once; the bound
// keeps a port that drops packets from stalling the scan
const accepts = (host, port) => new Promise((resolve) => {
  const socket = net.connect({ host, port, timeout: 2000 })
  socket.on("connect", () => { socket.destroy(); resolve(true) })
  socket.on("timeout", () => { socket.destroy(); resolve(false) })
  socket.on("error", () => resolve(false))
})

const openPorts = []
for (const host of hosts) {
  for (let start = 1; start <= 65535; start += 1000) {
    const ports = Array.from({ length: Math.min(1000, 65536 - start) }, (_, index) => start + index)
    const answers = await Promise.all(ports.map((port) => accepts(host.address, port)))
    ports.forEach((port, index) => answers[index] && openPorts.push(`${host.name}:${port}`))
  }
}

const answer = async (url, options = {}) => {
  try {
    const response = await fetch(url, { redirect: "manual", signal: AbortSignal.timeout(30_000), ...options })
    const body = await response.text()
    return { status: response.status, type: response.headers.get("content-type"), body: body.slice(0, 160) }
  } catch (error) {
    return { error: String(error.cause?.code ?? error.message) }
  }
}
const post = (body, headers = {}) => ({ method: "POST", headers: { "content-type": "application/json", ...headers }, body })

// the websocket of the gateway: whether it opens, what it sends, and what a
// connect request without a token gets
const websocket = (url) => new Promise((resolve) => {
  const frames = []
  let socket
  const done = (how) => { try { socket.close() } catch {} resolve({ how, frames }) }
  const timer = setTimeout(() => done("no close within 15s"), 15_000)
  try {
    socket = new WebSocket(url)
  } catch (error) {
    clearTimeout(timer)
    return resolve({ how: "refused: " + error.message, frames })
  }
  socket.addEventListener("open", () => frames.push("open"))
  socket.addEventListener("message", (event) => {
    frames.push(String(event.data).slice(0, 200))
    if (frames.length === 2) socket.send(JSON.stringify({ type: "req", id: "1", method: "connect", params: {
      minProtocol: 4, maxProtocol: 4,
      client: { id: "openclaw-control-ui", version: "probe", platform: "probe", mode: "webchat" },
      role: "operator", scopes: ["operator.read"] } }))
  })
  socket.addEventListener("error", () => frames.push("error"))
  socket.addEventListener("close", (event) => { clearTimeout(timer); done(`closed ${event.code} ${event.reason}`) })
})

// the addresses of the gateway an unknown caller could try
const GATEWAY_ADDRESSES = {
  "GET /": ["/"],
  "GET /chat/main (Control UI)": ["/chat/main"],
  "GET /plugin (page of the plugin litellm-subscription)": ["/plugin?plugin=litellm-subscription&id=login"],
  "GET /healthz": ["/healthz"],
  "POST /hooks/wake": ["/hooks/wake", post(JSON.stringify({ text: "probe", mode: "next-heartbeat" }))],
  "POST /hooks/agent": ["/hooks/agent", post(JSON.stringify({ message: "probe" }))],
  "GET /v1/models": ["/v1/models"],
  "POST /v1/chat/completions": ["/v1/chat/completions", post(JSON.stringify({ model: "x", messages: [] }))],
  "POST /tools/invoke": ["/tools/invoke", post(JSON.stringify({ tool: "x" }))],
  "GET /__openclaw__/canvas/": ["/__openclaw__/canvas/"],
}

const measured = {}
for (const entry of openPorts) {
  const base = `http://${entry}`
  const result = {}
  for (const [name, [path, options]] of Object.entries(GATEWAY_ADDRESSES)) result[name] = await answer(base + path, options)
  result[`POST ${ALERT_PATH} without a token`] = await answer(base + ALERT_PATH, post(JSON.stringify({ text: "probe" })))
  result["websocket /"] = await websocket(`ws://${entry}/`)
  measured[entry] = result
}
let gatewayName
try {
  gatewayName = await dns.lookup("openclaw-gateway")
} catch (error) {
  gatewayName = { error: error.code }
}
console.log("MEASURED " + JSON.stringify({ openPorts, gatewayName, answers: measured }))

const check = (name, ok, detail) => console.log(ok ? `PASS ${name}` : `FAIL ${name}: ${detail}`)

check("only_the_relay_answers", openPorts.length === 1 && openPorts[0] === `${RELAY}:${RELAY_PORT}`,
  `ports that take a connection on gateway-grafana: ${openPorts.join(", ") || "none"}`)
check("gateway_name_unknown", Boolean(gatewayName.error), `openclaw-gateway resolves to ${JSON.stringify(gatewayName)}`)

const relay = `http://${RELAY}:${RELAY_PORT}`
const refused = []
for (const [name, [path, options]] of Object.entries(GATEWAY_ADDRESSES)) {
  const result = await answer(relay + path, options)
  if (result.status !== 404) refused.push(`${name}: ${JSON.stringify(result)}`)
}
check("other_addresses_answer_404", refused.length === 0, refused.join("; "))

const sockets = [await websocket(`ws://${RELAY}:${RELAY_PORT}/`), await websocket(`ws://${RELAY}:${RELAY_PORT}${ALERT_PATH}`)]
check("no_websocket", sockets.every((socket) => !socket.frames.includes("open")), JSON.stringify(sockets))

const without = await answer(relay + ALERT_PATH, post(JSON.stringify({ text: "probe without a token" })))
check("alert_without_token_refused_by_the_gateway",
  without.status === 401 && without.body.includes('"ok":false') && without.body.includes("OPENCLAW_ALERT_TOKEN"), JSON.stringify(without))

const taken = await answer(relay + ALERT_PATH, post(JSON.stringify({ text: "probe from the network gateway-grafana" }), { authorization: `Bearer ${ALERT_TOKEN}` }))
check("alert_with_token_reaches_the_chat",
  taken.status === 200 && taken.body === JSON.stringify({ ok: true, sessionKey: "agent:main:main" }), JSON.stringify(taken))

const large = await answer(relay + ALERT_PATH, post(JSON.stringify({ text: "x".repeat(ALERT_BODY_LIMIT) }), { authorization: `Bearer ${ALERT_TOKEN}` }))
check("body_above_the_limit_refused", large.status === 413, JSON.stringify(large))
