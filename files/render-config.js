#!/usr/bin/env node
const fs = require('fs');
const nunjucks = require('nunjucks');

const templateFile = process.argv[2];
const outputFile = process.argv[3];

if (!templateFile || !outputFile) {
  console.error('Usage: render-config.js <template-file> <output-file>');
  process.exit(1);
}

// values that end up in a command line of OpenClaw (ssh target, bind mode), in
// a JSON value of the template without quoting, or in a link and a route of
// the plugin litellm-subscription
const urlPath = /^(\/[A-Za-z0-9._~-]+)+$/;
const boolean = [/^(true|false)$/, 'true or false'];
const headerName = /^[A-Za-z0-9][A-Za-z0-9_-]*$/;
const allowed = {
  OPENCLAW_GATEWAY_BIND: [/^(loopback|lan|tailnet|auto|custom)$/, 'one of loopback, lan, tailnet, auto, custom'],
  OPENCLAW_GATEWAY_AUTH_MODE: [/^(none|token|password|trusted-proxy)$/, 'one of none, token, password, trusted-proxy'],
  OPENCLAW_GATEWAY_TRUSTED_PROXY_USER_HEADER: [headerName, 'an HTTP header name such as X-Auth-Request-User'],
  OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_LOOPBACK: boolean,
  OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE: boolean,
  OPENCLAW_SANDBOX_SSH_HOST: [/^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$/, 'a host name or IPv4 address'],
  OPENCLAW_SANDBOX_SSH_USER: [/^[A-Za-z_][A-Za-z0-9_.-]*$/, 'a user name'],
  OPENCLAW_SANDBOX_SSH_PORT: [/^([1-9][0-9]{0,3}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5])$/, 'a port number from 1 to 65535'],
  OPENCLAW_CONTROL_UI_CUSTOM_PLUGINS: boolean,
  OPENCLAW_HOOKS_ENABLED: boolean,
  OPENCLAW_HOOKS_ALLOW_REQUEST_SESSION_KEY: boolean,
  OPENCLAW_HOOKS_PATH: [urlPath, 'an absolute URL path other than /, such as /hooks'],
  OPENCLAW_ALERT_PATH: [urlPath, 'an absolute URL path other than /, such as /alerts'],
  OPENCLAW_ALERT_SESSION_KEY: [/^[A-Za-z0-9][A-Za-z0-9_.:-]*$/, 'a session key such as agent:main:main'],
  OPENCLAW_SUBSCRIPTION_MODEL_PREFIX: [/^[A-Za-z0-9][A-Za-z0-9_.:\/-]*$/, 'the start of a model name, such as mysubs/'],
};

// LITELLM_SUBSCRIPTION_LOGIN_URL, the same rules as the Hermes image applies
// to it: a link every Control UI user sees and clicks. Each reason is fixed
// text, because the parser's message can quote the address
const loginUrlProblem = (raw) => {
  if ([...raw].some((character) => /\s/u.test(character) || character.charCodeAt(0) < 32 || character.charCodeAt(0) === 127)) {
    return 'it contains a space or a control character';
  }
  let url;
  try {
    url = new URL(raw);
  } catch {
    return 'it is no URL';
  }
  if (url.protocol !== 'http:' && url.protocol !== 'https:') return 'it must start with http:// or https://';
  if (!url.hostname) return 'it names no host';
  if (url.username || url.password) return 'it carries a user name or password, which every Control UI user would see';
  if (url.port === '0') return 'its port is 0';
  return undefined;
};

const isJson = (raw) => {
  try {
    JSON.parse(raw);
    return true;
  } catch {
    return false;
  }
};

// JSON settings of the trusted proxy, written into the template without quoting
const stringList = (raw, item = /\S/) => {
  let value;
  try {
    value = JSON.parse(raw);
  } catch (error) {
    return `it is no JSON (${error.message})`;
  }
  if (!Array.isArray(value) || value.some((entry) => typeof entry !== 'string' || !item.test(entry))) return 'it must be a JSON list of strings';
  return undefined;
};
const jsonSettings = {
  OPENCLAW_GATEWAY_TRUSTED_PROXY_REQUIRED_HEADERS_JSON: [(raw) => stringList(raw, headerName), 'such as ["X-Auth-Request-Email"]'],
  OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_USERS_JSON: [stringList, 'such as ["alice","bob"]'],
  OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE_SCOPES_JSON: [stringList, 'such as ["operator.read","operator.write"]'],
  OPENCLAW_GATEWAY_AUTH_IDENTITY_SCOPES_JSON: [(raw) => {
    let value;
    try {
      value = JSON.parse(raw);
    } catch (error) {
      return `it is no JSON (${error.message})`;
    }
    if (!value || typeof value !== 'object' || Array.isArray(value)) return 'it must be a JSON object';
    const wrong = Object.entries(value).find(([, scopes]) => stringList(JSON.stringify(scopes)));
    return wrong ? `the scopes of ${JSON.stringify(wrong[0])} must be a JSON list of strings` : undefined;
  }, 'such as {"alice":["operator.admin"]}'],
};

try {
  const template = fs.readFileSync(templateFile, 'utf8');
  const env = process.env;

  for (const [name, [pattern, expected]] of Object.entries(allowed)) {
    const value = env[name];
    if (value && !pattern.test(value)) {
      throw new Error(`${name}=${JSON.stringify(value)} is invalid, it must be ${expected}`);
    }
  }
  const loginUrl = (env.LITELLM_SUBSCRIPTION_LOGIN_URL || '').trim();
  const problem = loginUrl && loginUrlProblem(loginUrl);
  if (problem) {
    // user name, password, query and fragment can carry a credential, so no part of the address reaches the log
    throw new Error(`LITELLM_SUBSCRIPTION_LOGIN_URL is invalid, ${problem}, such as https://litellm.example.org/mysubs; its value is not shown`);
  }
  for (const [name, [check, example]] of Object.entries(jsonSettings)) {
    const reason = env[name] && check(env[name]);
    if (reason) throw new Error(`${name}=${JSON.stringify(env[name])} is invalid, ${reason}, ${example}`);
  }
  // OpenClaw refuses a shared token in trusted-proxy mode and rejects every
  // request without a trusted proxy; both stop the start here with the setting
  if (env.OPENCLAW_GATEWAY_AUTH_MODE === 'trusted-proxy' && !env.OPENCLAW_GATEWAY_JSON) {
    if (env.OPENCLAW_GATEWAY_TOKEN) {
      throw new Error('OPENCLAW_GATEWAY_AUTH_MODE=trusted-proxy takes no OPENCLAW_GATEWAY_TOKEN, OpenClaw refuses a shared token beside the reverse proxy; remove the variable or the Docker secret openclaw_gateway_token, and give the callers inside the gateway OPENCLAW_GATEWAY_PASSWORD');
    }
    const proxies = env.OPENCLAW_TRUSTED_PROXIES_JSON || '[]';
    if (stringList(proxies) || JSON.parse(proxies).length === 0) {
      throw new Error(`OPENCLAW_GATEWAY_AUTH_MODE=trusted-proxy needs OPENCLAW_TRUSTED_PROXIES_JSON with the address of the reverse proxy, such as ["172.31.250.10"]; it is ${JSON.stringify(proxies)}`);
    }
    const notes = ['OPENCLAW_ALERT_TOKEN', 'LITELLM_SUBSCRIPTION_LOGIN_URL'].filter((name) => (env[name] || '').trim());
    if (notes.length && !env.OPENCLAW_GATEWAY_PASSWORD) {
      throw new Error(`OPENCLAW_GATEWAY_AUTH_MODE=trusted-proxy with ${notes.join(' and ')} needs OPENCLAW_GATEWAY_PASSWORD, best the Docker secret openclaw_gateway_password: the gateway writes the notes into the chat with it, because this mode takes no token`);
    }
  }
  const heartbeat = (env.OPENCLAW_HEARTBEAT_INTERVAL || '').trim();
  if (heartbeat && !/^0+[smhd]?$/.test(heartbeat)) {
    throw new Error(`OPENCLAW_HEARTBEAT_INTERVAL=${JSON.stringify(heartbeat)}: OpenClaw 2026.11 retired the heartbeat for automation jobs (/app/docs/gateway/heartbeat.md in the image); unset it or set 0s`);
  }
  const hooksPath = env.OPENCLAW_HOOKS_PATH || '/hooks';
  const alertPath = env.OPENCLAW_ALERT_PATH || '/alerts';
  if (env.OPENCLAW_HOOKS_TOKEN && env.OPENCLAW_ALERT_TOKEN && (alertPath === hooksPath || alertPath.startsWith(`${hooksPath}/`))) {
    throw new Error(`OPENCLAW_ALERT_PATH=${JSON.stringify(alertPath)} is invalid, it lies below the webhook path OPENCLAW_HOOKS_PATH=${JSON.stringify(hooksPath)}`);
  }

  // Configure nunjucks with custom filters
  const nunjucksEnv = new nunjucks.Environment(null, { autoescape: false });
  nunjucksEnv.addFilter('int', (val) => parseInt(val, 10) || 0);

  // Render Jinja2 template with nunjucks (env vars as context). Secrets stay
  // ${VAR} placeholders inside JSON strings: OpenClaw resolves them from its
  // environment when it loads the configuration, so no token is ever written
  // in clear text into openclaw.json on the persistent volume, and a secret
  // never passes through the template engine or the JSON text
  const rendered = nunjucksEnv.renderString(template, env);

  // Parse and post-process. The parser's message quotes the rendered text,
  // which can hold a credential of a *_JSON setting or of an address, so the
  // refusal names the settings and the position only
  let config;
  try {
    config = JSON.parse(rendered);
  } catch (error) {
    const read = [...new Set(template.match(/\b[A-Z][A-Z0-9]*_[A-Z0-9_]+\b/g))].filter((name) => env[name]);
    const noJson = read.find((name) => name.endsWith('_JSON') && !isJson(env[name]));
    if (noJson) throw new Error(`${noJson} is invalid, it is no JSON; its value is not shown`);
    const at = /\(line (\d+) column (\d+)\)/.exec(error.message);
    const quoted = read.filter((name) => !name.endsWith('_JSON') && /["\\\u0000-\u001f]/.test(env[name]));
    throw new Error(`the rendered configuration is no JSON${at ? ` at line ${at[1]} column ${at[2]}` : ''}, a value written into a JSON string holds a double quote, a backslash or a control character${quoted.length ? `: ${quoted.join(', ')}` : ''}; no value is shown`);
  }

  // Remove "_end" sentinel keys structurally (they keep the rendered template
  // valid JSON without trailing commas); no regex on the JSON text, which would
  // corrupt string values containing ",}" or ",]"
  const stripEnd = (node) => {
    if (Array.isArray(node)) node.forEach(stripEnd);
    else if (node && typeof node === 'object') {
      delete node._end;
      Object.values(node).forEach(stripEnd);
    }
  };
  stripEnd(config);

  // Merge channels_* into single channels object
  const channels = {};
  for (const key of Object.keys(config)) {
    if (key.startsWith('channels_')) {
      Object.assign(channels, config[key]);
      delete config[key];
    }
  }
  if (Object.keys(channels).length > 0) {
    config.channels = channels;
  }

  // Merge plugins_* helper sections into plugins.entries and plugins.load.paths
  // (if present), also into a plugins section of OPENCLAW_PLUGINS_JSON
  const pluginEntryMaps = [];
  const pluginLoadPaths = [];
  for (const key of Object.keys(config)) {
    if (key.startsWith('plugins_')) {
      const section = config[key];
      if (section && typeof section === 'object' && section.entries && typeof section.entries === 'object') {
        pluginEntryMaps.push(section.entries);
      }
      if (Array.isArray(section?.load?.paths)) {
        pluginLoadPaths.push(...section.load.paths);
      }
      delete config[key];
    }
  }
  if (pluginEntryMaps.length > 0 || pluginLoadPaths.length > 0) {
    if (!config.plugins || typeof config.plugins !== 'object') {
      config.plugins = {};
    }
    if (!config.plugins.entries || typeof config.plugins.entries !== 'object') {
      config.plugins.entries = {};
    }
    for (const entries of pluginEntryMaps) {
      Object.assign(config.plugins.entries, entries);
    }
    if (pluginLoadPaths.length > 0) {
      if (!config.plugins.load || typeof config.plugins.load !== 'object') {
        config.plugins.load = {};
      }
      const paths = Array.isArray(config.plugins.load.paths) ? config.plugins.load.paths : [];
      config.plugins.load.paths = [...new Set([...paths, ...pluginLoadPaths])];
    }
  }

  // the gateway takes its bind mode only from here, also under OPENCLAW_GATEWAY_JSON
  if (config.gateway && typeof config.gateway === 'object' && config.gateway.bind === undefined) {
    config.gateway.bind = env.OPENCLAW_GATEWAY_BIND || 'lan';
  }

  fs.writeFileSync(outputFile, JSON.stringify(config, null, 2));
  console.log(`Configuration rendered to ${outputFile}`);
} catch (error) {
  console.error('Failed to render template:', error.message);
  console.error(error.stack);
  process.exit(1);
}
