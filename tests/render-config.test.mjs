import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const projectRoot = dirname(dirname(fileURLToPath(import.meta.url)));
const renderScript = join(projectRoot, "files", "render-config.js");
const defaultTemplate = join(projectRoot, "files", "openclaw.json.j2");

// every rendering works in a directory of its own, removed when the work ends,
// also when the renderer fails
const renderDirectories = [];
const inRenderDirectory = (work) => {
  const dir = mkdtempSync(join(tmpdir(), "openclaw-render-"));
  renderDirectories.push(dir);
  try {
    return work(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
};

const render = (template, env) =>
  inRenderDirectory((dir) => {
    const templateFile = join(dir, "template.j2");
    const outputFile = join(dir, "openclaw.json");
    writeFileSync(templateFile, template);
    execFileSync("node", [renderScript, templateFile, outputFile], {
      env: { PATH: process.env.PATH, ...env },
      cwd: projectRoot,
    });
    return JSON.parse(readFileSync(outputFile, "utf8"));
  });

const renderDefaultText = (env) =>
  inRenderDirectory((dir) => {
    const outputFile = join(dir, "openclaw.json");
    execFileSync("node", [renderScript, defaultTemplate, outputFile], {
      env: { PATH: process.env.PATH, OPENCLAW_GATEWAY_TOKEN: "test-token", ...env },
      cwd: projectRoot,
    });
    return readFileSync(outputFile, "utf8");
  });

const renderDefault = (env) => JSON.parse(renderDefaultText(env));

// every secret the template can carry, with a value that must never appear
// in the rendered file
const secrets = {
  OPENCLAW_GATEWAY_TOKEN: "secret-gateway-token",
  LITELLM_MASTER_KEY: "secret-litellm-master",
  OPENROUTER_API_KEY: "secret-openrouter",
  OPENAI_API_KEY: "secret-openai",
  ANTHROPIC_API_KEY: "secret-anthropic",
  GEMINI_API_KEY: "secret-gemini",
  OPENCLAW_WHISPER_API_KEY: "secret-whisper",
  OPENCLAW_TELEGRAM_BOT_TOKEN: "secret-telegram",
  OPENCLAW_DISCORD_BOT_TOKEN: "secret-discord",
  OPENCLAW_SLACK_BOT_TOKEN: "secret-slack-bot",
  OPENCLAW_SLACK_APP_TOKEN: "secret-slack-app",
  OPENCLAW_MATTERMOST_BOT_TOKEN: "secret-mattermost",
  OPENCLAW_MATRIX_ACCESS_TOKEN: "secret-matrix",
  OPENCLAW_MSTEAMS_APP_PASSWORD: "secret-msteams",
  OPENCLAW_IRC_ENABLED: "true",
  OPENCLAW_IRC_NICKSERV_PASSWORD: "secret-nickserv",
  OPENCLAW_NOTION_API_KEY: "secret-notion",
  OPENCLAW_TRELLO_API_KEY: "secret-trello",
  OPENCLAW_ELEVENLABS_API_KEY: "secret-elevenlabs",
  OPENCLAW_BRAVE_API_KEY: "secret-brave",
  OPENCLAW_GITHUB_TOKEN: "secret-github",
  OPENCLAW_GITEA_HOST: "https://gitea.example",
  OPENCLAW_GITEA_TOKEN: "secret-gitea",
  OPENCLAW_ALERT_TOKEN: "secret-alert",
  OPENCLAW_HOOKS_TOKEN: "secret-hooks",
};

const renderFails = (env) =>
  inRenderDirectory((dir) =>
    execFileSync("node", [renderScript, defaultTemplate, join(dir, "openclaw.json")], {
      env: { PATH: process.env.PATH, OPENCLAW_GATEWAY_TOKEN: "test-token", ...env },
      stdio: "pipe",
    }),
  );

const LOGIN_URL = "https://litellm.example.org/mysubs";
const PLUGIN_PATH = "/app/plugins/litellm-subscription";

test("no secret value is written into openclaw.json, only its placeholder", () => {
  const text = renderDefaultText(secrets);
  const leaked = Object.values(secrets).filter((value) => value.startsWith("secret-") && text.includes(value));
  assert.deepEqual(leaked, []);
  const config = JSON.parse(text);
  assert.equal(config.gateway.auth.token, "${OPENCLAW_GATEWAY_TOKEN}");
  assert.equal(config.channels.telegram.botToken, "${OPENCLAW_TELEGRAM_BOT_TOKEN}");
  assert.equal(config.models.providers.openai.apiKey, "${OPENAI_API_KEY}");
});

test("secret values containing JSON or template syntax never reach the configuration", () => {
  const secret = 'pa"ss\\w{{ 7 * 7 }}{% if true %}x{% endif %},}';
  const config = render('{ "token": "${MY_SECRET}", "_end": true }', { MY_SECRET: secret });
  assert.deepEqual(config, { token: "${MY_SECRET}" });
});

test("sentinel _end keys are removed at every nesting level", () => {
  const config = render(
    '{ "a": { "x": 1, "_end": true }, "b": [ { "_end": true } ], "_end": true }',
    {},
  );
  assert.deepEqual(config, { a: { x: 1 }, b: [{}] });
});

test("litellm provider is defined exactly once in the template", () => {
  const template = readFileSync(defaultTemplate, "utf8");
  const matches = template.match(/"litellm":\s*\{/g) ?? [];
  assert.equal(matches.length, 1);
});

test("default logging level is info, not debug", () => {
  const config = renderDefault({});
  assert.equal(config.logging.level, "info");
});

test("the retired heartbeat is never written, and an interval stops the start and says why", () => {
  // OpenClaw 2026.11 refuses agents.defaults.heartbeat at its start
  for (const off of [undefined, "0s", "0", "0m", "00h"]) {
    assert.equal(renderDefault(off === undefined ? {} : { OPENCLAW_HEARTBEAT_INTERVAL: off }).agents.defaults.heartbeat, undefined, String(off));
  }
  for (const interval of ["30m", "2h", "1"]) {
    assert.throws(
      () => renderFails({ OPENCLAW_HEARTBEAT_INTERVAL: interval }),
      (error) => error.status === 1 && error.stderr.toString().includes(`OPENCLAW_HEARTBEAT_INTERVAL=${JSON.stringify(interval)}: OpenClaw 2026.11 retired the heartbeat`),
      interval,
    );
  }
});

test("telegram channel defaults to pairing policy with mention required", () => {
  const config = renderDefault({ OPENCLAW_TELEGRAM_BOT_TOKEN: "tg-token" });
  assert.equal(config.channels.telegram.dmPolicy, "pairing");
  assert.equal(config.channels.telegram.groups["*"].requireMention, true);
});

test("no proxy is trusted by default, so containers of the stack reach the gateway directly", () => {
  // OpenClaw 2026.9 answers a client from a trusted proxy range without
  // forwarded headers with 403 proxy_attribution_required; the private
  // ranges cover every docker network, so the MCP gateway was refused
  assert.deepEqual(renderDefault({}).gateway.trustedProxies, []);
  const proxies = ["10.1.2.3/32"];
  assert.deepEqual(renderDefault({ OPENCLAW_TRUSTED_PROXIES_JSON: JSON.stringify(proxies) }).gateway.trustedProxies, proxies);
});

test("every variable the template reads is passed to the gateway by docker-compose.yml", () => {
  const template = readFileSync(defaultTemplate, "utf8");
  const tags = template.match(/\{\{[^}]*\}\}|\{%[^%]*%\}|\$\{\w+\}/g).join(" ");
  const read = new Set(tags.match(/\b[A-Z][A-Z0-9]*_[A-Z0-9_]+\b/g));
  const compose = readFileSync(join(projectRoot, "docker-compose.yml"), "utf8");
  const gateway = compose.slice(compose.indexOf("openclaw-gateway:"), compose.indexOf("\n  openclaw-sandbox:"));
  const passed = new Set(gateway.match(/^ {6}([A-Z][A-Z0-9_]+):/gm).map((line) => line.trim().slice(0, -1)));
  assert.deepEqual([...read].filter((name) => !passed.has(name)), []);
});

test("default template renders valid config with providers and gateway token", () => {
  const config = renderDefault({
    OPENAI_API_KEY: "sk-test",
    LITELLM_MASTER_KEY: "llm-key",
  });
  assert.equal(config.gateway.auth.token, "${OPENCLAW_GATEWAY_TOKEN}");
  assert.equal(config.models.providers.litellm.apiKey, "${LITELLM_MASTER_KEY}");
  assert.equal(config.models.providers.openai.apiKey, "${OPENAI_API_KEY}");
  assert.equal(JSON.stringify(config).includes("_end"), false);
});

test("litellm is enabled by its base URL alone and then carries no key", () => {
  // OpenClaw sends no provider request without an apiKey, so a fixed, public
  // placeholder stands there; the proxy in front replaces the header
  const config = renderDefault({ LITELLM_BASE_URL: "http://litellm-proxy:4000" });
  assert.deepEqual(Object.keys(config.models.providers), ["litellm"]);
  assert.equal(config.models.providers.litellm.baseUrl, "http://litellm-proxy:4000");
  assert.equal(config.models.providers.litellm.apiKey, "proxy-supplied");
  assert.equal(config.auth, undefined);
  assert.equal(config.agents.defaults.model.primary, "litellm/openrouter/~moonshotai/kimi-latest");
});

test("the models of images, compaction and sub-agents follow the environment and stay unset without it", () => {
  const unset = renderDefault({ LITELLM_BASE_URL: "http://litellm:4000" }).agents.defaults;
  assert.equal(unset.imageModel, undefined);
  assert.equal(unset.compaction, undefined);
  assert.equal(unset.subagents.model, undefined);
  const config = renderDefault({
    LITELLM_BASE_URL: "http://litellm:4000",
    OPENCLAW_IMAGE_MODEL: "litellm/vision",
    OPENCLAW_COMPACTION_MODEL: "litellm/summary",
    OPENCLAW_SUBAGENT_MODEL: 'litellm/coding", "injected": "x',
  }).agents.defaults;
  assert.equal(config.imageModel, "litellm/vision");
  assert.equal(config.compaction.model, "litellm/summary");
  // a quote in the value stays inside the string and adds no key
  assert.equal(config.subagents.model, 'litellm/coding", "injected": "x');
  assert.equal(config.subagents.injected, undefined);
});

test("the agent has no tool to request a credential and no path out of the sandbox by default", () => {
  const config = renderDefault({});
  assert.deepEqual(config.tools.deny, ["secrets"]);
  assert.equal(config.tools.elevated.enabled, false);
  assert.equal(config.agents.defaults.sandbox.mode, "all");
});

test("a scoped LiteLLM key and the Hindsight key reach the configuration only as placeholders", () => {
  const text = renderDefaultText({
    LITELLM_BASE_URL: "http://litellm:4000",
    LITELLM_API_KEY: "secret-litellm-virtual",
    OPENCLAW_HINDSIGHT_SHARED_URL: "http://hindsight:8888/mcp/shared/",
    OPENCLAW_HINDSIGHT_OWN_URL: "http://hindsight:8888/mcp/openclaw/",
    OPENCLAW_HINDSIGHT_API_KEY: "secret-hindsight",
  });
  assert.equal(text.includes("secret-litellm-virtual") || text.includes("secret-hindsight"), false);
  const config = JSON.parse(text);
  assert.equal(config.models.providers.litellm.apiKey, "${LITELLM_API_KEY}");
  for (const server of Object.values(config.mcp.servers)) {
    assert.deepEqual(server.headers, { Authorization: "Bearer ${OPENCLAW_HINDSIGHT_API_KEY}" });
  }
});

test("the sandbox SSH target defaults to somebody@openclaw-sandbox:22 and follows OPENCLAW_SANDBOX_SSH_*", () => {
  assert.equal(renderDefault({}).agents.defaults.sandbox.ssh.target, "somebody@openclaw-sandbox:22");
  const config = renderDefault({
    OPENCLAW_SANDBOX_SSH_HOST: "sandbox.internal",
    OPENCLAW_SANDBOX_SSH_USER: "agent",
    OPENCLAW_SANDBOX_SSH_PORT: "2222",
  });
  assert.equal(config.agents.defaults.sandbox.ssh.target, "agent@sandbox.internal:2222");
});

test("the gateway binds to lan by default and follows OPENCLAW_GATEWAY_BIND, also under OPENCLAW_GATEWAY_JSON", () => {
  assert.equal(renderDefault({}).gateway.bind, "lan");
  assert.equal(renderDefault({ OPENCLAW_GATEWAY_BIND: "loopback" }).gateway.bind, "loopback");
  const section = '{"mode":"local","port":18789,"auth":{"mode":"token","token":"${OPENCLAW_GATEWAY_TOKEN}"}}';
  assert.equal(renderDefault({ OPENCLAW_GATEWAY_JSON: section }).gateway.bind, "lan");
  assert.equal(renderDefault({ OPENCLAW_GATEWAY_JSON: section, OPENCLAW_GATEWAY_BIND: "auto" }).gateway.bind, "auto");
  assert.equal(renderDefault({ OPENCLAW_GATEWAY_JSON: '{"mode":"local","bind":"loopback"}' }).gateway.bind, "loopback");
});

test("an invalid sandbox SSH value or bind mode stops the rendering and names the variable", () => {
  const invalid = {
    OPENCLAW_SANDBOX_SSH_HOST: "-oProxyCommand=touch /tmp/x",
    OPENCLAW_SANDBOX_SSH_USER: "a b",
    OPENCLAW_SANDBOX_SSH_PORT: "65536",
    OPENCLAW_GATEWAY_BIND: "0.0.0.0",
  };
  for (const [name, value] of Object.entries(invalid)) {
    assert.throws(
      () => renderFails({ [name]: value }),
      (error) => error.status === 1 && error.stderr.toString().includes(name),
      name,
    );
  }
  assert.equal(renderDefault({ OPENCLAW_SANDBOX_SSH_PORT: "65535" }).agents.defaults.sandbox.ssh.target, "somebody@openclaw-sandbox:65535");
});

test("the Hindsight banks become MCP servers from the environment", () => {
  const config = renderDefault({
    OPENCLAW_HINDSIGHT_SHARED_URL: "http://hindsight:8888/mcp/shared/",
    OPENCLAW_HINDSIGHT_OWN_URL: "http://hindsight:8888/mcp/openclaw/",
  });
  assert.deepEqual(config.mcp, {
    servers: {
      "hindsight-shared": { url: "http://hindsight:8888/mcp/shared/", transport: "streamable-http" },
      "hindsight-openclaw": { url: "http://hindsight:8888/mcp/openclaw/", transport: "streamable-http" },
    },
  });
  assert.equal(renderDefault({}).mcp, undefined);
  const own = renderDefault({ OPENCLAW_MCP_JSON: '{"servers":{}}', OPENCLAW_HINDSIGHT_SHARED_URL: "http://x/" });
  assert.deepEqual(own.mcp, { servers: {} });
});

test("the plugin litellm-subscription is loaded with the login URL or the alert token, and not without", () => {
  const without = renderDefault({});
  assert.equal(without.plugins.entries["litellm-subscription"], undefined);
  assert.equal(without.plugins.load, undefined);
  assert.equal(without.gateway.controlUi.experimental, undefined);
  for (const env of [{ LITELLM_SUBSCRIPTION_LOGIN_URL: LOGIN_URL }, { OPENCLAW_ALERT_TOKEN: "alert-token" }]) {
    const config = renderDefault(env);
    assert.deepEqual(config.plugins.entries["litellm-subscription"], { enabled: true }, JSON.stringify(env));
    assert.deepEqual(config.plugins.load.paths, [PLUGIN_PATH], JSON.stringify(env));
    // the plugins chosen by the environment stay beside it
    assert.ok(config.plugins.entries.duckduckgo, JSON.stringify(env));
  }
  assert.equal(renderDefault({ LITELLM_SUBSCRIPTION_LOGIN_URL: "   " }).plugins.entries["litellm-subscription"], undefined);
});

test("a whole plugins section of OPENCLAW_PLUGINS_JSON keeps its load paths and gets the plugin beside them", () => {
  const config = renderDefault({
    OPENCLAW_ALERT_TOKEN: "alert-token",
    OPENCLAW_PLUGINS_JSON: '{"load":{"paths":["/home/node/own-plugin"]},"entries":{"own-plugin":{"enabled":true}}}',
  });
  assert.deepEqual(config.plugins.load.paths, ["/home/node/own-plugin", PLUGIN_PATH]);
  assert.deepEqual(Object.keys(config.plugins.entries).sort(), ["litellm-subscription", "own-plugin"]);
});

test("the Control UI shows the native page of the login tab with the login URL, and OPENCLAW_CONTROL_UI_CUSTOM_PLUGINS decides", () => {
  assert.deepEqual(renderDefault({ LITELLM_SUBSCRIPTION_LOGIN_URL: LOGIN_URL }).gateway.controlUi.experimental, { customPlugins: true });
  assert.deepEqual(
    renderDefault({ LITELLM_SUBSCRIPTION_LOGIN_URL: LOGIN_URL, OPENCLAW_CONTROL_UI_CUSTOM_PLUGINS: "false" }).gateway.controlUi.experimental,
    { customPlugins: false },
  );
  assert.deepEqual(renderDefault({ OPENCLAW_CONTROL_UI_CUSTOM_PLUGINS: "true" }).gateway.controlUi.experimental, { customPlugins: true });
  assert.equal(renderDefault({ OPENCLAW_ALERT_TOKEN: "alert-token" }).gateway.controlUi.experimental, undefined);
});

test("a valid LITELLM_SUBSCRIPTION_LOGIN_URL passes the start", () => {
  for (const url of [LOGIN_URL, " https://litellm.example.org/mysubs ", "http://litellm:4000/mysubs/", "https://swarm-01/litellm/mysubs?next=%2F#openai", "http://[::1]:4000/mysubs"]) {
    assert.deepEqual(renderDefault({ LITELLM_SUBSCRIPTION_LOGIN_URL: url }).plugins.entries["litellm-subscription"], { enabled: true }, url);
  }
});

test("a malformed LITELLM_SUBSCRIPTION_LOGIN_URL stops the start and says why", () => {
  const malformed = {
    "litellm.example.org/mysubs": "it is no URL",
    "ftp://litellm.example.org/mysubs": "it must start with http:// or https://",
    "javascript:alert(1)": "it must start with http:// or https://",
    "https://admin:secret@litellm.example.org/mysubs": "it carries a user name or password",
    "https://litellm.example.org/my subs": "it contains a space or a control character",
    "https://litellm.example.org/\u0007mysubs": "it contains a space or a control character",
    "https://litellm.example.org:99999/mysubs": "it is no URL",
    "https://litellm.example.org:0/mysubs": "its port is 0",
  };
  for (const [url, problem] of Object.entries(malformed)) {
    assert.throws(
      () => renderFails({ LITELLM_SUBSCRIPTION_LOGIN_URL: url }),
      (error) =>
        error.status === 1 &&
        error.stderr.toString().includes(`LITELLM_SUBSCRIPTION_LOGIN_URL is invalid, ${problem}`) &&
        error.stderr.toString().includes("such as https://litellm.example.org/mysubs"),
      url,
    );
  }
  // a password never reaches the log, whatever form the address has
  for (const [url, fragments] of Object.entries({
    "https://admin:secret@litellm.example.org/mysubs": ["secret"],
    "https://admin:p@ss@litellm.example.org/mysubs": ["p@ss", "ss@"],
    "https://admin:se/cret@litellm.example.org/": ["se/cret", "cret"],
    "admin:secret@litellm.example.org/mysubs": ["secret"],
  })) {
    assert.throws(
      () => renderFails({ LITELLM_SUBSCRIPTION_LOGIN_URL: url }),
      (error) => error.status === 1 && fragments.every((fragment) => !error.stderr.toString().includes(fragment)),
      url,
    );
  }
});

// a refusal runs the renderer CLI and returns its exit status with stdout and stderr together
const renderRefused = (env) =>
  inRenderDirectory((dir) => {
    const result = spawnSync("node", [renderScript, defaultTemplate, join(dir, "openclaw.json")], {
      env: { PATH: process.env.PATH, OPENCLAW_GATEWAY_TOKEN: "test-token", ...env },
      encoding: "utf8",
    });
    return { status: result.status, output: `${result.stdout}${result.stderr}` };
  });
const CREDENTIAL_PARTS = "?token=synthetic-query-marker#synthetic-fragment-marker";
const USER_INFO = "synthetic-user:synthetic-pass@";
// sk-synth fits the ten characters the JSON parser quotes after the token it refuses
const MARKERS = ["synthetic-query-marker", "synthetic-fragment-marker", "synthetic-user", "synthetic-pass", "sk-synth"];

test("a refused LITELLM_SUBSCRIPTION_LOGIN_URL never shows the refused value, only the setting, the reason and the example", () => {
  const refused = [
    [`https://litellm.example.org:0/mysubs${CREDENTIAL_PARTS}`, "its port is 0"],
    [`ftp://litellm.example.org/mysubs${CREDENTIAL_PARTS}`, "it must start with http:// or https://"],
    [`ftp://${USER_INFO}litellm.example.org/mysubs${CREDENTIAL_PARTS}`, "it must start with http:// or https://"],
    [`litellm.example.org/mysubs${CREDENTIAL_PARTS}`, "it is no URL"],
    [`https://litellm.example.org:99999/mysubs${CREDENTIAL_PARTS}`, "it is no URL"],
    [`https://${USER_INFO}litellm.example.org:99999/mysubs${CREDENTIAL_PARTS}`, "it is no URL"],
    [`https://litellm.example.org/my subs${CREDENTIAL_PARTS}`, "it contains a space or a control character"],
    [`https://${USER_INFO}litellm.example.org/my subs${CREDENTIAL_PARTS}`, "it contains a space or a control character"],
    [`https://litellm.example.org/\u0007mysubs${CREDENTIAL_PARTS}`, "it contains a space or a control character"],
    [`https://${USER_INFO}litellm.example.org/\u0007mysubs${CREDENTIAL_PARTS}`, "it contains a space or a control character"],
    [`https://${USER_INFO}litellm.example.org/mysubs${CREDENTIAL_PARTS}`, "it carries a user name or password, which every Control UI user would see"],
  ];
  for (const [url, reason] of refused) {
    const { status, output } = renderRefused({ LITELLM_SUBSCRIPTION_LOGIN_URL: url });
    assert.equal(status, 1, url);
    assert.deepEqual(MARKERS.filter((marker) => output.includes(marker)), [], url);
    assert.equal(output.includes("Invalid URL"), false, url);
    assert.ok(output.includes(`LITELLM_SUBSCRIPTION_LOGIN_URL is invalid, ${reason}, such as https://litellm.example.org/mysubs`), url);
  }
});

test("a configuration that is no JSON after rendering names the setting and never shows the refused value", () => {
  const refused = [
    [{ OPENCLAW_SECRETS_JSON: '{"apiKey": sk-synth}' }, "OPENCLAW_SECRETS_JSON is invalid, it is no JSON"],
    [{ OPENCLAW_GOOGLECHAT_SERVICE_ACCOUNT_JSON: '{"private_key": sk-synth}' }, "OPENCLAW_GOOGLECHAT_SERVICE_ACCOUNT_JSON is invalid, it is no JSON"],
    [{ LITELLM_BASE_URL: `https://${USER_INFO}litellm.example.org/", "k": sk-synth${CREDENTIAL_PARTS}` }, "the rendered configuration is no JSON"],
  ];
  for (const [env, reason] of refused) {
    const { status, output } = renderRefused(env);
    assert.equal(status, 1, Object.keys(env)[0]);
    assert.deepEqual(MARKERS.filter((marker) => output.includes(marker)), [], Object.keys(env)[0]);
    assert.ok(output.includes(reason), Object.keys(env)[0]);
    assert.ok(output.includes(Object.keys(env)[0]), Object.keys(env)[0]);
  }
});

test("the alert token and the webhook token reach the configuration only as placeholders, or not at all", () => {
  const text = renderDefaultText({ OPENCLAW_ALERT_TOKEN: "secret-alert", OPENCLAW_HOOKS_TOKEN: "secret-hooks" });
  assert.equal(text.includes("secret-alert") || text.includes("secret-hooks"), false);
  assert.equal(JSON.parse(text).hooks.token, "${OPENCLAW_HOOKS_TOKEN}");
});

test("the webhooks of OpenClaw are switched on by single variables, and the internal hooks stay", () => {
  const internal = renderDefault({}).hooks.internal;
  assert.deepEqual(renderDefault({}).hooks, { internal });
  const config = renderDefault({ OPENCLAW_HOOKS_TOKEN: "hooks-token" }).hooks;
  assert.deepEqual(config, {
    enabled: true,
    token: "${OPENCLAW_HOOKS_TOKEN}",
    path: "/hooks",
    allowedAgentIds: ["main"],
    allowRequestSessionKey: false,
    internal,
  });
  // passed through as it stands; OpenClaw validates the mapping itself
  const mappings = [{ id: "grafana", text: "{{message}}" }];
  const chosen = renderDefault({
    OPENCLAW_HOOKS_TOKEN: "hooks-token",
    OPENCLAW_HOOKS_ENABLED: "false",
    OPENCLAW_HOOKS_PATH: "/automation/hooks",
    OPENCLAW_HOOKS_ALLOWED_AGENT_IDS_JSON: '["main","ops"]',
    OPENCLAW_HOOKS_ALLOW_REQUEST_SESSION_KEY: "true",
    OPENCLAW_HOOKS_MAPPINGS_JSON: JSON.stringify(mappings),
    OPENCLAW_HOOKS_SESSION_MEMORY_ENABLED: "false",
  }).hooks;
  assert.equal(chosen.enabled, false);
  assert.equal(chosen.path, "/automation/hooks");
  assert.deepEqual(chosen.allowedAgentIds, ["main", "ops"]);
  assert.equal(chosen.allowRequestSessionKey, true);
  assert.deepEqual(chosen.mappings, mappings);
  assert.equal(chosen.internal.entries["session-memory"].enabled, false);
  assert.equal(chosen.internal.entries["command-logger"].enabled, true);
  // OPENCLAW_HOOKS_JSON still replaces the whole section
  assert.deepEqual(renderDefault({ OPENCLAW_HOOKS_TOKEN: "hooks-token", OPENCLAW_HOOKS_JSON: '{"enabled":false}' }).hooks, { enabled: false });
});

test("an invalid webhook, alert or subscription setting stops the start and names the variable", () => {
  const invalid = {
    OPENCLAW_HOOKS_PATH: "/",
    OPENCLAW_HOOKS_ENABLED: "yes",
    OPENCLAW_HOOKS_ALLOW_REQUEST_SESSION_KEY: "1",
    OPENCLAW_CONTROL_UI_CUSTOM_PLUGINS: 'true, "x": 1',
    OPENCLAW_ALERT_PATH: "alerts",
    OPENCLAW_ALERT_SESSION_KEY: "agent main",
    OPENCLAW_SUBSCRIPTION_MODEL_PREFIX: "my subs/",
  };
  for (const [name, value] of Object.entries(invalid)) {
    assert.throws(
      () => renderFails({ OPENCLAW_HOOKS_TOKEN: "hooks-token", OPENCLAW_ALERT_TOKEN: "alert-token", [name]: value }),
      (error) => error.status === 1 && error.stderr.toString().includes(name),
      name,
    );
  }
  assert.throws(
    () => renderFails({ OPENCLAW_HOOKS_TOKEN: "hooks-token", OPENCLAW_ALERT_TOKEN: "alert-token", OPENCLAW_ALERT_PATH: "/hooks/alerts" }),
    (error) => error.status === 1 && error.stderr.toString().includes("lies below the webhook path"),
  );
  assert.equal(renderDefault({ OPENCLAW_ALERT_TOKEN: "alert-token", OPENCLAW_ALERT_PATH: "/hooks/alerts" }).plugins.entries["litellm-subscription"].enabled, true);
});

// trusted-proxy mode takes no gateway token, so these renderings carry none
const renderWithoutTokenText = (env) =>
  inRenderDirectory((dir) => {
    const outputFile = join(dir, "openclaw.json");
    execFileSync("node", [renderScript, defaultTemplate, outputFile], { env: { PATH: process.env.PATH, ...env }, cwd: projectRoot, stdio: "pipe" });
    return readFileSync(outputFile, "utf8");
  });
const PROXY = { OPENCLAW_GATEWAY_AUTH_MODE: "trusted-proxy", OPENCLAW_TRUSTED_PROXIES_JSON: '["10.231.57.10"]' };
const trustedProxyAuth = (env) => JSON.parse(renderWithoutTokenText({ ...PROXY, ...env })).gateway.auth;
const TRUSTED_PROXY_SETTINGS = {
  OPENCLAW_GATEWAY_PASSWORD: "secret-gateway-password",
  OPENCLAW_GATEWAY_TRUSTED_PROXY_USER_HEADER: "X-Auth-Request-Email",
  OPENCLAW_GATEWAY_TRUSTED_PROXY_REQUIRED_HEADERS_JSON: '["X-Auth-Request-Groups"]',
  OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_USERS_JSON: '["alice","bob"]',
  OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_LOOPBACK: "true",
  OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE: "true",
  OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE_SCOPES_JSON: '["operator.read"]',
  OPENCLAW_GATEWAY_AUTH_IDENTITY_SCOPES_JSON: '{"alice":["operator.admin"]}',
};

test("trusted-proxy mode takes the user from the header of the reverse proxy and renders no token", () => {
  const config = JSON.parse(renderWithoutTokenText(PROXY)).gateway;
  assert.deepEqual(config.auth, {
    mode: "trusted-proxy",
    trustedProxy: { userHeader: "x-auth-request-user", allowLoopback: false, deviceAutoApprove: { enabled: false } },
  });
  assert.deepEqual(config.trustedProxies, ["10.231.57.10"]);
  // token mode, the default, keeps its token and gets none of the settings
  assert.deepEqual(renderDefault(TRUSTED_PROXY_SETTINGS).gateway.auth, { mode: "token", token: "${OPENCLAW_GATEWAY_TOKEN}" });
});

test("every setting of the trusted proxy reaches its key in the gateway section", () => {
  assert.deepEqual(trustedProxyAuth(TRUSTED_PROXY_SETTINGS), {
    mode: "trusted-proxy",
    password: "${OPENCLAW_GATEWAY_PASSWORD}",
    identityScopes: { alice: ["operator.admin"] },
    trustedProxy: {
      userHeader: "X-Auth-Request-Email",
      requiredHeaders: ["X-Auth-Request-Groups"],
      allowUsers: ["alice", "bob"],
      allowLoopback: true,
      deviceAutoApprove: { scopes: ["operator.read"], enabled: true },
    },
  });
  // each one alone, beside the defaults of the others
  const defaults = trustedProxyAuth({}).trustedProxy;
  const single = {
    OPENCLAW_GATEWAY_TRUSTED_PROXY_USER_HEADER: (auth) => auth.trustedProxy.userHeader === "X-Auth-Request-Email",
    OPENCLAW_GATEWAY_TRUSTED_PROXY_REQUIRED_HEADERS_JSON: (auth) => auth.trustedProxy.requiredHeaders?.[0] === "X-Auth-Request-Groups",
    OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_USERS_JSON: (auth) => auth.trustedProxy.allowUsers?.join() === "alice,bob",
    OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_LOOPBACK: (auth) => auth.trustedProxy.allowLoopback === true,
    OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE: (auth) => auth.trustedProxy.deviceAutoApprove.enabled === true,
    OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE_SCOPES_JSON: (auth) => auth.trustedProxy.deviceAutoApprove.scopes?.[0] === "operator.read",
    OPENCLAW_GATEWAY_AUTH_IDENTITY_SCOPES_JSON: (auth) => auth.identityScopes?.alice?.[0] === "operator.admin",
    OPENCLAW_GATEWAY_PASSWORD: (auth) => auth.password === "${OPENCLAW_GATEWAY_PASSWORD}",
  };
  for (const [name, reached] of Object.entries(single)) {
    const auth = trustedProxyAuth({ [name]: TRUSTED_PROXY_SETTINGS[name] });
    assert.ok(reached(auth), name);
    assert.equal(Object.keys(auth.trustedProxy).length, Object.keys(defaults).length + (["OPENCLAW_GATEWAY_TRUSTED_PROXY_REQUIRED_HEADERS_JSON", "OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_USERS_JSON"].includes(name) ? 1 : 0), name);
  }
});

test("the gateway password reaches the configuration only as its placeholder", () => {
  const text = renderWithoutTokenText({ ...PROXY, OPENCLAW_GATEWAY_PASSWORD: "secret-gateway-password" });
  assert.equal(text.includes("secret-gateway-password"), false);
  assert.equal(JSON.parse(text).gateway.auth.password, "${OPENCLAW_GATEWAY_PASSWORD}");
});

test("trusted-proxy mode with a gateway token, without a trusted proxy, or with notes and no password stops the start and says why", () => {
  assert.throws(
    () => renderWithoutTokenText({ ...PROXY, OPENCLAW_GATEWAY_TOKEN: "test-token" }),
    (error) => error.status === 1 && error.stderr.toString().includes("OPENCLAW_GATEWAY_AUTH_MODE=trusted-proxy takes no OPENCLAW_GATEWAY_TOKEN"),
  );
  for (const notes of [{ OPENCLAW_ALERT_TOKEN: "alert-token" }, { LITELLM_SUBSCRIPTION_LOGIN_URL: LOGIN_URL }]) {
    assert.throws(
      () => renderWithoutTokenText({ ...PROXY, ...notes }),
      (error) => error.status === 1 && error.stderr.toString().includes(`OPENCLAW_GATEWAY_AUTH_MODE=trusted-proxy with ${Object.keys(notes)[0]} needs OPENCLAW_GATEWAY_PASSWORD`),
      JSON.stringify(notes),
    );
    assert.equal(trustedProxyAuth({ ...notes, OPENCLAW_GATEWAY_PASSWORD: "gateway-password" }).password, "${OPENCLAW_GATEWAY_PASSWORD}");
  }
  for (const proxies of [undefined, "[]", '"10.231.57.10"']) {
    assert.throws(
      () => renderWithoutTokenText({ OPENCLAW_GATEWAY_AUTH_MODE: "trusted-proxy", ...(proxies === undefined ? {} : { OPENCLAW_TRUSTED_PROXIES_JSON: proxies }) }),
      (error) => error.status === 1 && error.stderr.toString().includes("needs OPENCLAW_TRUSTED_PROXIES_JSON with the address of the reverse proxy"),
      String(proxies),
    );
  }
});

test("an invalid setting of the trusted proxy or auth mode stops the start and names the variable", () => {
  const invalid = [
    ["OPENCLAW_GATEWAY_AUTH_MODE", "oidc"],
    ["OPENCLAW_GATEWAY_TRUSTED_PROXY_USER_HEADER", "X-Auth Request-User"],
    ["OPENCLAW_GATEWAY_TRUSTED_PROXY_USER_HEADER", 'x", "allowUsers": ["*'],
    ["OPENCLAW_GATEWAY_TRUSTED_PROXY_REQUIRED_HEADERS_JSON", '["X Auth"]'],
    ["OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_USERS_JSON", '"alice"'],
    ["OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_USERS_JSON", "[1]"],
    ["OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_USERS_JSON", "[alice]"],
    ["OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_LOOPBACK", "yes"],
    ["OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE", "1"],
    ["OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE_SCOPES_JSON", '{"scope":"operator.read"}'],
    ["OPENCLAW_GATEWAY_AUTH_IDENTITY_SCOPES_JSON", '["alice"]'],
    ["OPENCLAW_GATEWAY_AUTH_IDENTITY_SCOPES_JSON", '{"alice":"operator.admin"}'],
  ];
  for (const [name, value] of invalid) {
    assert.throws(
      () => renderWithoutTokenText({ ...PROXY, [name]: value }),
      (error) => error.status === 1 && error.stderr.toString().includes(`${name}=${JSON.stringify(value)} is invalid`),
      `${name}=${value}`,
    );
  }
});

// the last test of the file: node:test runs the tests of a file in order
test("no rendering leaves its directory behind", () => {
  assert.ok(renderDirectories.length > 0);
  assert.deepEqual(renderDirectories.filter((dir) => existsSync(dir)), []);
});
