// The logic of the plugin litellm-subscription without the OpenClaw SDK
// (files/litellm-subscription/subscription.js). The plugin in the gateway, its
// route, its tab and its notice run end to end in tests/subscription.sh.
import { test } from "node:test"
import assert from "node:assert/strict"
import {
  AlertPayloadError,
  alertText,
  appendNotice,
  bearerMatches,
  cleanSecret,
  createFailureTracker,
  gatewayCredential,
  isSubscriptionModel,
  loginNotice,
  readSettings,
} from "../files/litellm-subscription/subscription.js"

const LOGIN = "https://litellm.example.org/mysubs"
const settings = { loginUrl: LOGIN, modelPrefix: "mysubs/" }

test("the settings come from the environment with their defaults", () => {
  assert.deepEqual(readSettings({}), {
    loginUrl: "",
    modelPrefix: "mysubs/",
    alertToken: "",
    alertPath: "/alerts",
    alertSessionKey: "agent:main:main",
    gatewayToken: "",
    gatewayPassword: "",
  })
  assert.deepEqual(
    readSettings({
      LITELLM_SUBSCRIPTION_LOGIN_URL: ` ${LOGIN} `,
      OPENCLAW_SUBSCRIPTION_MODEL_PREFIX: "chatgpt/",
      OPENCLAW_ALERT_TOKEN: "alert-token\\n",
      OPENCLAW_ALERT_PATH: "/grafana/alerts",
      OPENCLAW_ALERT_SESSION_KEY: "agent:main:alerts",
      OPENCLAW_GATEWAY_TOKEN: "gateway-token",
      OPENCLAW_GATEWAY_PASSWORD: "gateway-password\\n",
    }),
    {
      loginUrl: LOGIN,
      modelPrefix: "chatgpt/",
      alertToken: "alert-token",
      alertPath: "/grafana/alerts",
      alertSessionKey: "agent:main:alerts",
      gatewayToken: "gateway-token",
      // the gateway resolves the same value, so it stays as it is
      gatewayPassword: "gateway-password\\n",
    },
  )
})

test("the chat is reached with the gateway token, and in trusted-proxy mode with the gateway password", () => {
  assert.deepEqual(gatewayCredential({ gatewayToken: "gateway-token", gatewayPassword: "gateway-password" }), { token: "gateway-token" })
  assert.deepEqual(gatewayCredential({ gatewayToken: "", gatewayPassword: "gateway-password" }), { password: "gateway-password" })
  assert.throws(() => gatewayCredential({ gatewayToken: "", gatewayPassword: "" }), /neither OPENCLAW_GATEWAY_TOKEN nor OPENCLAW_GATEWAY_PASSWORD/)
})

test("a secret file that ends in a newline gives the token without it", () => {
  // the entrypoint writes the newline of /run/secrets/<name> as the two characters \n
  assert.equal(cleanSecret("abc\\n"), "abc")
  assert.equal(cleanSecret("abc\\n\\n "), "abc")
  assert.equal(cleanSecret("a\\nb"), "a\\nb")
  assert.equal(cleanSecret(undefined), "")
})

test("a subscription model is recognised by its name, with or without the provider", () => {
  assert.equal(isSubscriptionModel("litellm", "mysubs/openai-codex/gpt-5.5", "mysubs/"), true)
  assert.equal(isSubscriptionModel("litellm", "litellm/mysubs/openai-codex/gpt-5.5", "mysubs/"), true)
  assert.equal(isSubscriptionModel("litellm", "openai/gpt-5.5", "mysubs/"), false)
  assert.equal(isSubscriptionModel("litellm", "gpt-mysubs/x", "mysubs/"), false)
  assert.equal(isSubscriptionModel("litellm", undefined, "mysubs/"), false)
  assert.equal(isSubscriptionModel("litellm", "chatgpt/gpt-5.5", "chatgpt/"), true)
})

test("the notice names the model and the login link, and is appended once", () => {
  const notice = loginNotice("mysubs/openai-codex/gpt-5.5", LOGIN)
  assert.equal(notice, `The model mysubs/openai-codex/gpt-5.5 failed. You may need to sign in to its provider account again: ${LOGIN}`)
  assert.equal(appendNotice("The request failed.", notice, LOGIN), `The request failed.\n\n${notice}`)
  assert.equal(appendNotice(`Sign in at ${LOGIN}`, notice, LOGIN), `Sign in at ${LOGIN}`)
})

test("only the bearer token itself opens the alert route", () => {
  assert.equal(bearerMatches("Bearer alert-token", "alert-token"), true)
  assert.equal(bearerMatches("bearer alert-token", "alert-token"), true)
  for (const header of [undefined, "", "alert-token", "Basic alert-token", "Bearer wrong-token", "Bearer alert-token extra", "Bearer alert-toke", "Bearer alert-token2"]) {
    assert.equal(bearerMatches(header, "alert-token"), false, String(header))
  }
  assert.equal(bearerMatches("Bearer ", ""), false)
  assert.equal(bearerMatches("Bearer anything", ""), false)
})

test("a failed run posts once, and the next message of its session gets the notice once", () => {
  let clock = 0
  const tracker = createFailureTracker({ ttlMs: 1000, now: () => clock })
  assert.equal(tracker.fail("agent:main:main", "run-1", "notice-1"), true)
  assert.equal(tracker.fail("agent:main:main", "run-1", "notice-1"), false)
  assert.equal(tracker.fail("agent:main:main", "run-2", "notice-2"), true)
  assert.equal(tracker.fail("agent:main:other", "run-1", "notice-3"), true)
  assert.equal(tracker.take("agent:main:main"), "notice-2")
  assert.equal(tracker.take("agent:main:main"), undefined)
  clock = 1001
  assert.equal(tracker.take("agent:main:other"), undefined)
  assert.equal(tracker.take("agent:main:unknown"), undefined)
})

test("the tracker keeps a bounded number of runs and sessions", () => {
  const tracker = createFailureTracker({ max: 2 })
  for (const run of ["a", "b", "c"]) tracker.fail(`session-${run}`, run, `notice-${run}`)
  assert.equal(tracker.take("session-a"), undefined)
  assert.equal(tracker.take("session-c"), "notice-c")
  // the run forgotten first can post again
  assert.equal(tracker.fail("session-a", "a", "notice-a"), true)
})

test("a plain text alert reaches the chat as it stands, with the link where it names a subscription model", () => {
  assert.equal(alertText({ text: "  Disk full on swarm-01  " }, settings), "Disk full on swarm-01")
  assert.equal(
    alertText({ text: "mysubs/openai-codex/gpt-5.5 fails" }, settings),
    `mysubs/openai-codex/gpt-5.5 fails\n\nYou may need to sign in to the provider account for these models again: ${LOGIN}`,
  )
  assert.equal(alertText({ text: "mysubs/x fails" }, { ...settings, loginUrl: "" }), "mysubs/x fails")
})

test("alerts are listed with their status, name, summary and source, at most twenty", () => {
  const alerts = Array.from({ length: 22 }, (_, index) => ({
    status: "firing",
    labels: { alertname: `Alert${index}` },
    annotations: { summary: `summary ${index}` },
    generatorURL: index === 0 ? "http://prometheus:9090/graph?g0.expr=up" : "javascript:alert(1)",
  }))
  const lines = alertText({ status: "firing", alerts }, settings).split("\n")
  assert.equal(lines[0], "[FIRING] Alert0")
  assert.equal(lines[2], "- [FIRING] Alert0: summary 0 (http://prometheus:9090/graph?g0.expr=up)")
  assert.equal(lines[3], "- [FIRING] Alert1: summary 1")
  assert.equal(lines.filter((line) => line.startsWith("- [FIRING]")).length, 20)
  assert.equal(lines.at(-1), "- 2 more alerts")
})

test("an alert with a label of a subscription model gets the login link", () => {
  const alert = { status: "firing", labels: { alertname: "SubscriptionFailing", model_group: "mysubs/openai-codex/gpt-5.5" } }
  assert.ok(alertText({ alerts: [alert] }, settings).endsWith(`You may need to sign in to the provider account for these models again: ${LOGIN}`))
  assert.ok(!alertText({ alerts: [{ ...alert, labels: { alertname: "DiskFull" } }] }, settings).includes(LOGIN))
})

test("a long alert is shortened", () => {
  const message = alertText({ text: "x".repeat(5000) }, settings)
  assert.equal(message.length, 4000 + "\n[shortened]".length)
  assert.ok(message.endsWith("\n[shortened]"))
})

test("a body without text or alerts is refused with the reason", () => {
  for (const body of [null, [], "text", {}, { text: "  " }, { alerts: [] }, { alerts: ["x"] }]) {
    assert.throws(() => alertText(body, settings), AlertPayloadError, JSON.stringify(body))
  }
})
