// The logic of the plugin litellm-subscription without the OpenClaw SDK, so the
// unit tests run it on any Node: its settings, which model is a subscription
// model, the notice with the login link, the token check of the alert route
// and the chat text of a Grafana or Alertmanager alert.
import { createHash, timingSafeEqual } from "node:crypto"

export const DEFAULT_MODEL_PREFIX = "mysubs/"
export const DEFAULT_ALERT_PATH = "/alerts"
export const DEFAULT_ALERT_SESSION_KEY = "agent:main:main"

// alerts listed one by one in the chat; Alertmanager groups can hold hundreds
const MAX_LISTED_ALERTS = 20
// characters of one alert message in the chat
const MAX_ALERT_TEXT = 4000

export class AlertPayloadError extends Error {}

// the gateway entrypoint exports a Docker secret with its newlines written as
// the two characters \n, so a secret file that ends in a newline ends in \n
export const cleanSecret = (value) => String(value ?? "").replace(/(?:\\n|\s)+$/u, "").trim()

// LITELLM_SUBSCRIPTION_LOGIN_URL is checked by files/render-config.js before
// the gateway starts, so a value that reaches the plugin is a valid URL
export const readSettings = (env) => ({
  loginUrl: String(env.LITELLM_SUBSCRIPTION_LOGIN_URL ?? "").trim(),
  modelPrefix: String(env.OPENCLAW_SUBSCRIPTION_MODEL_PREFIX ?? "").trim() || DEFAULT_MODEL_PREFIX,
  alertToken: cleanSecret(env.OPENCLAW_ALERT_TOKEN),
  alertPath: String(env.OPENCLAW_ALERT_PATH ?? "").trim() || DEFAULT_ALERT_PATH,
  alertSessionKey: String(env.OPENCLAW_ALERT_SESSION_KEY ?? "").trim() || DEFAULT_ALERT_SESSION_KEY,
  // as OpenClaw resolves them from the same variables, a \n of a secret file
  // included, or the gateway refuses them
  gatewayToken: String(env.OPENCLAW_GATEWAY_TOKEN ?? ""),
  gatewayPassword: String(env.OPENCLAW_GATEWAY_PASSWORD ?? ""),
})

// the credential of a call over the loopback listener: the token, or in
// trusted-proxy mode, which takes no token, the password OpenClaw accepts from
// a caller inside the gateway
export const gatewayCredential = ({ gatewayToken, gatewayPassword }) => {
  if (gatewayToken) return { token: gatewayToken }
  if (gatewayPassword) return { password: gatewayPassword }
  throw new Error("neither OPENCLAW_GATEWAY_TOKEN nor OPENCLAW_GATEWAY_PASSWORD is set in the gateway, the chat cannot be reached")
}

// the model id of a provider call, with or without the provider in front
export const isSubscriptionModel = (provider, model, prefix) => {
  const name = String(model ?? "")
  const own = provider && name.startsWith(`${provider}/`) ? name.slice(provider.length + 1) : name
  return own.startsWith(prefix)
}

export const loginNotice = (model, url) => `The model ${model} failed. You may need to sign in to its provider account again: ${url}`

export const appendNotice = (content, notice, url) =>
  String(content).includes(url) ? String(content) : `${content}\n\n${notice}`

export const bearerMatches = (header, token) => {
  if (!token || typeof header !== "string") return false
  const match = /^Bearer[ \t]+(\S+)[ \t]*$/iu.exec(header)
  if (!match) return false
  // both sides hashed to the same length, so the comparison takes the same
  // time for every wrong token
  const digest = (value) => createHash("sha256").update(value).digest()
  return timingSafeEqual(digest(match[1]), digest(token))
}

// once per failed run of a session, and the notice for the next message that
// leaves the gateway in that session
export const createFailureTracker = ({ ttlMs = 10 * 60 * 1000, max = 1000, now = Date.now } = {}) => {
  const runs = new Map()
  const pending = new Map()
  const bound = (map) => {
    while (map.size > max) map.delete(map.keys().next().value)
  }
  return {
    fail(sessionKey, runId, notice) {
      const key = JSON.stringify([sessionKey, runId ?? ""])
      if (runs.has(key)) return false
      runs.set(key, now())
      bound(runs)
      pending.delete(sessionKey)
      pending.set(sessionKey, { notice, at: now() })
      bound(pending)
      return true
    },
    take(sessionKey) {
      const entry = pending.get(sessionKey)
      if (!entry) return undefined
      pending.delete(sessionKey)
      return now() - entry.at <= ttlMs ? entry.notice : undefined
    },
  }
}

const text = (value) => (typeof value === "string" ? value.trim() : "")

const httpUrl = (value) => {
  try {
    const url = new URL(text(value))
    return url.protocol === "http:" || url.protocol === "https:" ? url.href : ""
  } catch {
    return ""
  }
}

const labelValues = (alert) =>
  Object.values(alert?.labels && typeof alert.labels === "object" ? alert.labels : {}).filter((value) => typeof value === "string")

const alertLine = (alert) => {
  const status = text(alert.status).toUpperCase()
  const name = text(alert.labels?.alertname) || "alert"
  const what = text(alert.annotations?.summary) || text(alert.annotations?.description)
  const source = httpUrl(alert.generatorURL)
  return `- ${status ? `[${status}] ` : ""}${name}${what ? `: ${what}` : ""}${source ? ` (${source})` : ""}`
}

// the chat text of a webhook body: {"text": "<message>"}, a Grafana webhook (title and
// message rendered by Grafana) or an Alertmanager webhook (alerts only); the
// login link follows when a label of an alert, or the text, names a
// subscription model
export const alertText = (payload, { loginUrl, modelPrefix }) => {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    throw new AlertPayloadError("The request body must be a JSON object.")
  }
  let message
  let subscription
  if (text(payload.text)) {
    message = text(payload.text)
    subscription = message.includes(modelPrefix)
  } else if (Array.isArray(payload.alerts) && payload.alerts.some((alert) => alert && typeof alert === "object")) {
    const alerts = payload.alerts.filter((alert) => alert && typeof alert === "object")
    subscription = alerts.some((alert) => labelValues(alert).some((value) => value.startsWith(modelPrefix)))
    const status = text(payload.status || alerts[0].status).toUpperCase()
    const name = text(payload.commonLabels?.alertname) || text(alerts[0].labels?.alertname) || "Alert"
    const title = text(payload.title) || `${status ? `[${status}] ` : ""}${name}`
    const more = alerts.length > MAX_LISTED_ALERTS ? `\n- ${alerts.length - MAX_LISTED_ALERTS} more alerts` : ""
    const body = text(payload.message) || alerts.slice(0, MAX_LISTED_ALERTS).map(alertLine).join("\n") + more
    message = `${title}\n\n${body}`
  } else {
    throw new AlertPayloadError('The request body must contain non-empty "text" or an "alerts" list with an alert object. Send a Grafana or Alertmanager webhook, or {"text": "<message>"}.')
  }
  if (message.length > MAX_ALERT_TEXT) message = `${message.slice(0, MAX_ALERT_TEXT)}\n[shortened]`
  if (loginUrl && subscription && !message.includes(loginUrl)) {
    message += `\n\nYou may need to sign in to the provider account for these models again: ${loginUrl}`
  }
  return message
}
