// OpenClaw plugin of mwaeckerlin/openclaw:gateway for the model subscriptions
// that LiteLLM serves (litellm-mysubs):
//
//   - the Control UI tab "Subscription login" with the link of
//     LITELLM_SUBSCRIPTION_LOGIN_URL (dist/control-ui/index.js)
//   - a note with that link in the chat of a session whose call to a model of
//     OPENCLAW_SUBSCRIPTION_MODEL_PREFIX failed, and the same note appended to
//     the next message the gateway sends from that session to a chat platform
//   - the route OPENCLAW_ALERT_PATH, which puts a Grafana or Alertmanager
//     alert into the chat of OPENCLAW_ALERT_SESSION_KEY without an agent run,
//     for a caller with the token OPENCLAW_ALERT_TOKEN
//
// model_call_ended carries no error text, so a failure is recognised by the
// model name and the outcome of the call alone.
import { definePluginEntry } from "openclaw/plugin-sdk/plugin-entry"
import { callGatewayFromCli } from "openclaw/plugin-sdk/gateway-runtime"
import { applyBasicWebhookRequestGuards, readJsonWebhookBodyOrReject } from "openclaw/plugin-sdk/webhook-request-guards"
import {
  AlertPayloadError,
  alertText,
  appendNotice,
  bearerMatches,
  createFailureTracker,
  gatewayCredential,
  isSubscriptionModel,
  loginNotice,
  readSettings,
} from "./subscription.js"

const PLUGIN_ID = "litellm-subscription"
const LOGIN_METHOD = `${PLUGIN_ID}.login`
// the largest alert body taken, an Alertmanager group of a few hundred alerts
const MAX_ALERT_BODY = 1024 * 1024
// the notice of a failed model call is tried again after these delays: no
// event says when a busy session takes it, and a real failure ends within
// twelve seconds
const NOTICE_RETRY_DELAYS_MS = [0, 2000, 10000]

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

const respondJson = (res, status, body, headers = {}) => {
  res.statusCode = status
  res.setHeader("content-type", "application/json; charset=utf-8")
  for (const [name, value] of Object.entries(headers)) res.setHeader(name, value)
  res.end(JSON.stringify(body))
  return true
}

export default definePluginEntry({
  id: PLUGIN_ID,
  name: "LiteLLM subscription",
  description: "Sign-in links for LiteLLM subscription models, failed-model notices and monitoring alerts in the chat",
  register(api) {
    const settings = readSettings(process.env)
    const tracker = createFailureTracker()

    // chat.inject writes an assistant note into the transcript of a session
    // and shows it in the Control UI without an agent run; external plugins
    // get no in-process gateway request, so the note goes over the loopback
    // listener with the gateway token or password, the way `openclaw gateway
    // call` does
    const gatewayCall = (method, params) => {
      const credential = gatewayCredential(settings)
      const port = api.runtime.config.current()?.gateway?.port ?? 18789
      return callGatewayFromCli(method, { url: `ws://127.0.0.1:${port}`, ...credential, json: true }, params, {
        progress: false,
        timeoutMs: 15000,
      })
    }
    const postToChat = async (sessionKey, message, label) => {
      try {
        return await gatewayCall("chat.inject", { sessionKey, message, label })
      } catch (error) {
        if (!/session not found/iu.test(String(error?.message))) throw error
      }
      // a fresh installation has no session yet; sessions.create adopts an
      // existing key and creates a missing one
      await gatewayCall("sessions.create", { key: sessionKey })
      return await gatewayCall("chat.inject", { sessionKey, message, label })
    }

    if (settings.loginUrl) {
      api.registerGatewayMethod(LOGIN_METHOD, async ({ respond }) => respond(true, { url: settings.loginUrl }), {
        scope: "operator.read",
        profileAccess: "independent",
      })
      // the page of this tab is the native view of dist/control-ui/index.js
      api.session.controls.registerControlUiDescriptor({
        surface: "tab",
        id: "login",
        label: "Subscription login",
        description: "Sign in again to the provider account used by LiteLLM subscription models",
        icon: "log-in",
        group: "control",
        order: 50,
        requiredScopes: ["operator.read"],
      })

      api.on("model_call_ended", (event, ctx) => {
        if (event.outcome !== "error" || !isSubscriptionModel(event.provider, event.model, settings.modelPrefix)) return
        const sessionKey = event.sessionKey ?? ctx.sessionKey
        if (!sessionKey) return
        const notice = loginNotice(event.model, settings.loginUrl)
        if (!tracker.fail(sessionKey, event.runId ?? ctx.runId, notice)) return
        void (async () => {
          let last
          for (const delay of NOTICE_RETRY_DELAYS_MS) {
            await sleep(delay)
            try {
              await postToChat(sessionKey, notice, "Subscription login")
              api.logger.info?.(`${PLUGIN_ID}: login link posted into session ${sessionKey}`)
              return
            } catch (error) {
              last = error
            }
          }
          api.logger.warn?.(`${PLUGIN_ID}: the login link did not reach session ${sessionKey}: ${last?.message ?? last}`)
        })()
      })

      // the note above stays in the gateway's transcript; a chat platform gets
      // the link with the next message the gateway sends in that session
      api.on("message_sending", (event, ctx) => {
        const notice = ctx?.sessionKey ? tracker.take(ctx.sessionKey) : undefined
        if (!notice || typeof event.content !== "string") return
        return { content: appendNotice(event.content, notice, settings.loginUrl) }
      })
    } else {
      api.logger.info?.(`${PLUGIN_ID}: LITELLM_SUBSCRIPTION_LOGIN_URL is unset, no login tab and no login link`)
    }

    if (settings.alertToken) {
      api.registerHttpRoute({
        path: settings.alertPath,
        auth: "plugin",
        match: "exact",
        handler: async (req, res) => {
          if (!applyBasicWebhookRequestGuards({ req, res, allowMethods: ["POST"] })) return true
          if (!bearerMatches(req.headers.authorization, settings.alertToken)) {
            return respondJson(res, 401, { ok: false, error: "missing or wrong token: send Authorization: Bearer <OPENCLAW_ALERT_TOKEN>" }, {
              "www-authenticate": 'Bearer realm="openclaw-alerts"',
            })
          }
          if (!applyBasicWebhookRequestGuards({ req, res, requireJsonContentType: true })) return true
          const body = await readJsonWebhookBodyOrReject({ req, res, profile: "post-auth", maxBytes: MAX_ALERT_BODY })
          if (!body.ok) return true
          let message
          try {
            message = alertText(body.value, settings)
          } catch (error) {
            if (!(error instanceof AlertPayloadError)) throw error
            return respondJson(res, 400, { ok: false, error: error.message })
          }
          try {
            await postToChat(settings.alertSessionKey, message, "Alert")
          } catch (error) {
            api.logger.warn?.(`${PLUGIN_ID}: an alert did not reach session ${settings.alertSessionKey}: ${error?.message ?? error}`)
            return respondJson(res, 502, { ok: false, error: `the alert did not reach the chat of ${settings.alertSessionKey}: ${error?.message ?? error}` })
          }
          return respondJson(res, 200, { ok: true, sessionKey: settings.alertSessionKey })
        },
      })
    } else {
      api.logger.info?.(`${PLUGIN_ID}: OPENCLAW_ALERT_TOKEN is unset, no alert route`)
    }
  },
})
