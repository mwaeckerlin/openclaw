# OpenClaw sandbox architecture

| Entry | Value |
| --- | --- |
| Reader | Operators who deploy the stack, developers who change it |
| Subject | The services of `docker-compose.yml`, their images, networks, volumes and secrets |
| Basis | `docker-compose.yml`, the Dockerfiles, `files/`, [README.md](README.md), [FEATURES.md](FEATURES.md), [TESTS.md](TESTS.md) |
| Date | 2026-12-01 |

The glossary identifies the services and external products used by the stack.

## 1. Introduction and Goals

The stack runs [OpenClaw](#agent-runtime) with command sessions in an SSH sandbox. The gateway and dedicated integration services hold their configured service credentials. The sandbox receives tool endpoints and an SSH public key.

### 1.1 Requirements overview

The operator configures `.env`, pairs the MCP gateway once and starts the stack. Users give tasks through the Control UI or a [chat platform](#chat-platform); the agent runs commands in the sandbox and reports the result. A failed subscription model call through [LiteLLM](#model-proxy) produces a sign-in notice. The Control UI tab "Subscription login" opens the configured provider sign-in page. [Grafana and Alertmanager](#monitoring-service) send alerts into the chat. The scheduler of the gateway runs cron jobs at their time, agent turns and commands on the gateway. [FEATURES.md](FEATURES.md) describes F1 to F21.

![openclaw user story](doc/openclaw-user-story.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml openclaw-user-story
hide empty description
[*] --> Configured : operator writes .env
Configured --> Paired : generate device pairing
Paired --> Running : npm start
Running --> ControlUI : open http://localhost:18789/
ControlUI --> ControlUI : approve the browser once
Running --> Chat : message on a chat platform
ControlUI --> Working : task in the Control UI
Chat --> Working : gateway hands the task to the agent
Working --> Chat : answer in the conversation
Working --> Chat : subscription model failed, login link
Chat --> Login : tab Subscription login
Login --> ControlUI : signed in again at the model proxy
Running --> Chat : alert of the monitoring service
Running --> [*] : npm stop
@enduml
```

</details>

### 1.2 Quality goals

| Goal | What it means | Feature |
| --- | --- | --- |
| Credential separation | the default stack keeps gateway and integration credentials out of the sandbox and denies the secrets tool | F8 |
| Configuration by environment | every setting is a variable, rendered into `openclaw.json` on each start | F1 |
| Persistence | configuration, conversations, workspace and inner images survive a recreate and an upgrade | F3, F5 |
| Local by default | the gateway port is published on `127.0.0.1` only | F11 |

### 1.3 Stakeholders

| Role | Expectation |
| --- | --- |
| Operator | starts the stack with `.env` and Docker secrets, never edits a file in a volume |
| Chat user | talks to the agent through the Control UI or a [chat platform](#chat-platform) |
| Developer | changes images and tests, and finds every test in [TESTS.md](TESTS.md) |

## 2. Architecture Constraints

- The sandbox, the inner container runtime and the MCP services come from `mwaeckerlin/…` images; the gateway builds on the image of [OpenClaw](#agent-runtime), `openclaw/openclaw`.
- No container mounts a directory of the host; data lives on named volumes.
- The sandbox's SSH daemon starts the agent's sessions as `somebody`. Its daemon runs as root; the other product services use their image users. `openclaw-dind` is the only privileged service, with a rootless Docker daemon.
- The template reads environment variables and uses `${VARIABLE}` placeholders for its credential fields. Mounted gateway secrets are exported into the environment. A whole-section JSON override is stored as supplied, including literal values. Operators can keep credentials out of that file by using environment placeholders in their overrides.
- `docker compose build` builds this project's gateway, sandbox and alert-relay images. The shared workflow of `mwaeckerlin/scratch` publishes them through [GitHub Actions](#ci-service) from `master`.

## 3. Context and Scope

### 3.1 Business context

![openclaw context](doc/openclaw-context.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml openclaw-context
left to right direction
actor "Operator / chat user" as user
rectangle "OpenClaw sandbox stack" as stack
cloud "[[#chat-platform Chat platform]]" as chat
cloud "[[#model-provider Model provider]]" as model
cloud "[[#memory-service Memory service]]" as memory
cloud "[[#code-hosting-service Code hosting service]]" as code
cloud "[[#development-agent Development agent server]]" as dev
cloud "[[#monitoring-service Monitoring service]]" as monitoring
user --> stack : Control UI
user --> chat : messages
chat --> stack : bot API
stack --> model : prompts
stack --> memory : MCP
stack --> code : MCP
stack --> dev : delegated task
monitoring --> stack : alerts
@enduml
```

</details>

### 3.2 Technical context

| Partner | Interface | Direction |
| --- | --- | --- |
| Operator | HTTP and WebSocket on port 18789 (`OPENCLAW_GATEWAY_PORT`) of `OPENCLAW_GATEWAY_BIND_ADDRESS` (default `127.0.0.1`), the Control UI with token login, or behind a reverse proxy with the sign-in at the identity provider ([9.8](#98-sign-in-through-the-reverse-proxy)) | in |
| [Chat platform](#chat-platform) | the bot API of each platform, from the gateway | out |
| [Model provider](#model-provider) or [LiteLLM](#model-proxy) | HTTPS API, keys in the gateway | out |
| [Memory service](#memory-service) | MCP over HTTP, `OPENCLAW_HINDSIGHT_SHARED_URL`, `OPENCLAW_HINDSIGHT_OWN_URL` | out |
| [Code hosting service](#code-hosting-service) | API through `mcp-github`, which alone holds `GITHUB_TOKEN`, through the MCP servers for Gitea and GitLab at `MCP_GITEA_URL` and `MCP_GITLAB_URL`, which hold their tokens, and the gateway-side MCP servers with `OPENCLAW_GITHUB_TOKEN` and `OPENCLAW_GITEA_TOKEN` | out |
| [Development agent server](#development-agent) | HTTP, `OPENCLAW_OPENCODE_URL`, from the sandbox | out |
| [Tool services](#tool-service) | HTTPS APIs for web search, speech and notes, keys in the gateway | out |
| [Monitoring service](#monitoring-service) | `POST /alerts` (`OPENCLAW_ALERT_PATH`) with `Authorization: Bearer <OPENCLAW_ALERT_TOKEN>`, the webhook of its alerts, to `openclaw-alert-relay:8080` over the network `gateway-grafana` | in |
| Operator's browser | the login page of the subscription models of [LiteLLM](#model-proxy), `LITELLM_SUBSCRIPTION_LOGIN_URL`, opened from the Control UI and the chat | out |

## 4. Solution Strategy

- The agent is treated as untrusted: the gateway runs [OpenClaw](#agent-runtime) and holds the secrets, every session of the agent runs sandboxed in the SSH sandbox, and the tool policy denies `secrets`, the `gateway` tool and elevated mode.
- Every credentialed service the sandbox uses runs in a container of its own that holds the key: `openclaw-mcp-gateway` for safe `openclaw` commands, `mcp-github` for the [code hosting service](#code-hosting-service), `openclaw-opencode-gateway` for [LiteLLM](#model-proxy) and [Hindsight](#memory-service).
- Dedicated bridge networks connect the service pairs listed in the deployment view. Gateway and sandbox share one for SSH. Authentication remains required on reachable gateway APIs; network membership alone does not enforce its tool policy.
- The gateway renders `openclaw.json` from the environment on every start and stops on an invalid sandbox target, bind mode, login address, path or switch before [OpenClaw](#agent-runtime) reads it.
- What [OpenClaw](#agent-runtime) does not offer by configuration, the image adds as a plugin of its own, `litellm-subscription`, loaded from the image through `plugins.load.paths`: the login tab, the login note in the chat and the alert route. A note reaches the chat through `chat.inject`, which writes into the transcript without an agent run.

## 5. Building Block View

### 5.1 Stack

![openclaw building blocks](doc/openclaw-building-blocks.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml openclaw-building-blocks
package "mwaeckerlin" {
  component "openclaw-gateway" as gw
  component "openclaw-sandbox" as sb
  component "openclaw-mcp-gateway" as mcpgw
  component "openclaw-opencode-gateway" as ocgw
  component "openclaw-dind" as dind
  component "mcp-github" as mcp
  component "litellm-subscription" as plugin
}
package "OpenClaw" {
  component "[[#agent-runtime Agent runtime]]" as rt
}
package "GitHub, Inc." {
  component "[[#code-hosting-service Code hosting service]]" as gh
}
package "Vectorize" {
  component "[[#memory-service Memory service]]" as hs
}
gw ..> rt : image
gw ..> plugin : loads
plugin --> gw : chat.inject
gw --> sb : SSH
gw --> hs : MCP
sb --> mcpgw : openclaw commands
mcpgw --> gw : gateway API
sb --> dind : Docker API
sb --> mcp : MCP
sb --> ocgw : models, banks
mcp --> gh : API
@enduml
```

</details>

### 5.2 Services

| Service | Image | Task | Volume |
| --- | --- | --- | --- |
| `openclaw-gateway` | `mwaeckerlin/openclaw:gateway` | runs the agent, holds its service credentials, renders `openclaw.json`, loads the plugin `litellm-subscription` | `openclaw-config` on `/home/node/.openclaw` |
| `openclaw-sandbox` | `mwaeckerlin/openclaw:sandbox` | SSH sandbox on `mwaeckerlin/sandbox-base` with the agent's tools, skills and [OpenCode](#development-agent) | `openclaw-workspace` on `/home/somebody` |
| `openclaw-mcp-gateway` | `mwaeckerlin/openclaw-mcp-gateway` | MCP server for safe `openclaw` commands, holds the gateway token, or in trusted-proxy mode signs in as a trusted proxy with its own user | none |
| `openclaw-opencode-gateway` | `mwaeckerlin/opencode:gateway` | adds the keys of [LiteLLM](#model-proxy) and [Hindsight](#memory-service) for [OpenCode](#development-agent) in the sandbox | none |
| `openclaw-dind` | `mwaeckerlin/dockindock` | rootless inner container runtime for the sandbox, TCP port 2375 | `openclaw-docker` on `/docker-data` |
| `mcp-github` | `mwaeckerlin/mcp-github` | MCP server for the [code hosting service](#code-hosting-service), holds `GITHUB_TOKEN` | none |
| `openclaw-alert-relay` | `mwaeckerlin/openclaw:alert-relay` | on `mwaeckerlin/nginx`, the only service in `gateway-grafana`: forwards the alert route to the gateway and answers every other address with 404 | none |

### 5.3 litellm-subscription plugin

The plugin lies in `/app/plugins/litellm-subscription` of the gateway image (source `files/litellm-subscription`); its `node_modules/openclaw` links the package of [OpenClaw](#agent-runtime), as a managed install does. The gateway loads it when `LITELLM_SUBSCRIPTION_LOGIN_URL` or `OPENCLAW_ALERT_TOKEN` is set.

| Part | Registration | Active with |
| --- | --- | --- |
| Tab "Subscription login" | Control UI descriptor `tab` `login`, the native page `dist/control-ui/index.js` (the agent runtime takes a plugin's browser entry only from a subdirectory of `dist`), the gateway method `litellm-subscription.login` with scope `operator.read` that answers the address | `LITELLM_SUBSCRIPTION_LOGIN_URL` and the custom plugin pages of the Control UI |
| Login note | hook `model_call_ended`: an error of a model of `OPENCLAW_SUBSCRIPTION_MODEL_PREFIX` posts the note into the session once per run; hook `message_sending`: the next message of that session to a chat platform carries it | `LITELLM_SUBSCRIPTION_LOGIN_URL` |
| Alert route | HTTP route `OPENCLAW_ALERT_PATH` with plugin-managed auth, the bearer token compared in constant time | `OPENCLAW_ALERT_TOKEN` |

`subscription.js` holds the logic without the SDK of the agent runtime and is tested on its own; `index.js` registers the parts.

## 6. Runtime View

### 6.1 Message to command

![openclaw runtime message](doc/openclaw-runtime-message.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml openclaw-runtime-message
actor User as user
participant "[[#chat-platform Chat platform]]" as chat
participant "openclaw-gateway" as gw
participant "[[#model-provider Model provider]]" as model
participant "openclaw-sandbox" as sb
user -> chat : message
chat -> gw : update
gw -> model : prompt with tools
model --> gw : tool call
gw -> sb : command over SSH
sb --> gw : output
gw -> model : output
model --> gw : answer
gw -> chat : answer
chat --> user : answer
@enduml
```

</details>

### 6.2 Gateway startup

The gateway exports mounted files from `/run/secrets/` as upper-case variables. It renders `openclaw.json` with environment placeholders in the template's credential fields. A whole-section JSON override retains the values supplied by the operator. The renderer refuses an invalid host, user, port or bind mode before OpenClaw starts and names the affected setting. On state written by an older OpenClaw release, the startup migration runs once for the current release and preserves conversations.

### 6.3 Development task

The skill `opencode-delegation` sends a development task to [OpenCode](#development-agent) in the sandbox, which reaches [LiteLLM](#model-proxy) and [Hindsight](#memory-service) through `openclaw-opencode-gateway`; where the user wants to follow the work in a browser, `opencode-delegate` sends it to the [OpenCode server](#development-agent) given by `OPENCLAW_OPENCODE_URL` and waits for the answer, 7200s by default.

### 6.4 Alert delivery

[Grafana or Alertmanager](#monitoring-service) posts its webhook to `/alerts` of `openclaw-alert-relay` with the alert token; the relay forwards that address, and no other, to the gateway, with a body of at most 1MB. The plugin checks the token before reading the body. A non-empty `text` field supplies the message directly. Otherwise it uses an `alerts` list, with the payload's title and message where supplied and generated alert text as the fallback. It calls `chat.inject` for `OPENCLAW_ALERT_SESSION_KEY` over the loopback listener of the gateway with the gateway token, or the gateway password in trusted-proxy mode; where the session does not exist yet, `sessions.create` creates it first. The Control UI shows the note at once. No model is asked, so an alert about a failing model arrives all the same. When the chat cannot be reached, the route answers 502 to report delivery failure to the sender.

### 6.5 Failed subscription model

A call of the agent to a model of `OPENCLAW_SUBSCRIPTION_MODEL_PREFIX` ends in an error at [LiteLLM](#model-proxy). OpenClaw reports it to the plugin through `model_call_ended` with the provider, the model and the outcome, without the error text. The plugin posts the login note into the session of the run once, through `chat.inject`, and tries again after delays of 2s and 10s where that fails; the next message the gateway sends from that session to a [chat platform](#chat-platform) carries the note at its end.

## 7. Deployment View

### 7.1 Single host

`npm start` runs every service on one host with [Docker](#container-engine) (`docker compose`). The stack declares these service networks:

| Network | Services |
| --- | --- |
| `gateway-sandbox` | `openclaw-gateway`, `openclaw-sandbox` |
| `gateway-mcp-gateway` | `openclaw-gateway`, `openclaw-mcp-gateway`; no other service joins it, because in trusted-proxy mode the gateway trusts the address of `openclaw-mcp-gateway` in it |
| `sandbox-mcp-gateway` | `openclaw-sandbox`, `openclaw-mcp-gateway` |
| `sandbox-dind` | `openclaw-sandbox`, `openclaw-dind` |
| `sandbox-mcp-github` | `openclaw-sandbox`, `mcp-github` |
| `sandbox-opencode-gateway` | `openclaw-sandbox`, `openclaw-opencode-gateway` |
| `gateway-alert-relay` | `openclaw-gateway`, `openclaw-alert-relay`; internal |
| `gateway-grafana` | `openclaw-alert-relay`, and [Grafana or Alertmanager](#monitoring-service) of another stack, which joins it as `<project>_gateway-grafana` |

Only the gateway port is published, on `OPENCLAW_GATEWAY_BIND_ADDRESS` (default `127.0.0.1`).

### 7.2 Docker Swarm

On a swarm, the networks get `driver_opts.encrypted: "true"`, the credentials come as Docker secrets, and the Control UI is reached through a TLS reverse proxy with its address in `OPENCLAW_TRUSTED_PROXIES_JSON`. Docker Swarm ignores the host address of a port mapping.

### 7.3 Images

The shared workflow of `mwaeckerlin/scratch` builds `gateway`, `sandbox` and `alert-relay` on pushes to `master` and when its hourly check finds a changed parent image or download, or an image at least a week old, natively for amd64 and arm64, pushes them under an architecture tag, runs the test groups of `npm test` on the pushed images in ranges of one job each per architecture (`test-jobs`, `tests/test-range.sh`), and publishes each under its tag, the tag with the build date, the tag with the version and the tag with version and date on [Docker Hub](#image-registry).

## 8. Cross-cutting Concepts

### 8.1 Secrets

The default template stores environment placeholders in `openclaw.json`; OpenClaw resolves them when loading the configuration. Whole-section JSON overrides can contain literal credentials and require the same care as other secret-bearing configuration. The sandbox receives the SSH public key and tool endpoints. OpenCode's service keys remain in `openclaw-opencode-gateway`, the GitHub token in `mcp-github`, and the gateway token in `openclaw-mcp-gateway`. The gateway receives the alert token (`openclaw_alert_token`) and webhook token (`openclaw_hooks_token`). The alert token stays outside `openclaw.json`; the webhook token appears as an environment placeholder in the default template.

### 8.2 Configuration

`docker-compose.yml` exposes the configuration variables. The gateway renders the template at startup. With `OVERWRITE_CONFIG=false`, it retains the existing configuration file instead of replacing it from the template; normalization, model discovery and state migration still run. Section variables such as `OPENCLAW_TOOLS_JSON` replace a whole section; individual variables set one value.

### 8.3 Persistence

The volumes `openclaw-config`, `openclaw-workspace` and `openclaw-docker` hold all state. A new named `openclaw-config` volume inherits the files and ownership prepared at `/home/node/.openclaw` in the gateway image; no separate ownership service runs.

### 8.4 Tests

`npm test` runs the groups registered in [TESTS.md](TESTS.md), covering configuration, Compose wiring, runner ownership and source admission, image behavior, integrations, sign-in and stack security. The register maps each test to its feature.

## 9. Architecture Decisions

### 9.1 SSH sandbox

Every session of the agent runs sandboxed in a separate container over SSH, and elevated mode is off: a command of the agent cannot read the process environment that holds the secrets.

### 9.2 Rootless Docker daemon

`mwaeckerlin/dockindock` runs the sandbox's inner Docker daemon as an unprivileged user and stores its state in `openclaw-docker`. The service still needs `privileged: true`. The agent controls its inner containers, images and stored data.

### 9.3 Credential services

`openclaw-mcp-gateway`, `mcp-github` and `openclaw-opencode-gateway` hold their configured credentials and add them to requests from the sandbox. The agent uses their exposed operations without receiving those credentials.

### 9.4 Gateway on loopback

The Control UI uses token login over plain HTTP, so its port is published on `127.0.0.1` unless `OPENCLAW_GATEWAY_BIND_ADDRESS` names another address.

### 9.5 Notes through chat.inject

An alert and the login note reach the chat as notes of `chat.inject`, which writes into the transcript and the open Control UI without an agent run, so they arrive also when the model is what fails. The webhooks of [OpenClaw](#agent-runtime) start an agent run for every request. A plugin of the image gets no in-process call of a gateway method, so the plugin calls `chat.inject` over the loopback listener with the gateway token, or in trusted-proxy mode with the gateway password ([9.8](#98-sign-in-through-the-reverse-proxy)), as `openclaw gateway call` does.

### 9.6 Native login page

The login tab uses the plugin's native browser entry. Its link opens the configured provider sign-in page in a separate tab, where that provider can use its own cookies and storage. The Control UI must allow custom plugin pages. The deployment defaults to loopback HTTP; remote access belongs behind a TLS reverse proxy.

### 9.7 Alert relay

[OpenClaw](#agent-runtime) serves the Control UI, the webhooks, its APIs, the websocket and the plugin routes on one port, so a network that reaches the alert route of the gateway reaches all of them, each behind its own token or login. The relay `openclaw-alert-relay` stands in `gateway-grafana` in place of the gateway and forwards one exact path; the gateway still checks the token and answers every method, so the relay holds no secret and decides nothing but the address.

### 9.8 Sign-in through the reverse proxy

OpenClaw has no OpenID Connect client; its mode `trusted-proxy` takes the user from a header of a reverse proxy that signed the visitor in, such as `mwaeckerlin/reverse-proxy` with `OIDC_AUTH`. The gateway accepts that header only from the addresses of `OPENCLAW_TRUSTED_PROXIES_JSON`, and OpenClaw takes no gateway token in this mode, so the plugin writes its notes into the chat with the gateway password, which OpenClaw accepts only from the gateway's own loopback address.

The MCP gateway signs in as a second trusted proxy: it sends its own user in the user header, the headers the gateway requires, and its client's address as `X-Forwarded-For`, and the gateway lists its fixed address in `gateway-mcp-gateway` among the trusted proxies and its user among the allowed users. That network carries no other service, so no other container can send from the trusted address. Its pre-paired device identity gives its websocket calls their scopes.

OpenClaw reads no group header. A trusted-proxy request takes its scopes from the proxy only through `x-openclaw-scopes`: on the websocket that header caps the scopes of the device, on HTTP it declares them, and without it an HTTP request gets every operator scope including admin. The deployment therefore grants administrators by group in the reverse proxy: the proxy sends `x-openclaw-scopes` per group, the gateway requires the header, and browser pairing approves devices with every scope up to admin, which the header narrows per request. A paired browser keeps that grant outside the proxy, where no header narrows it, until `openclaw devices remove <deviceId>` removes the device. OpenClaw's security audit reports that approval scope as critical ([11.1](#111-risks)); the alternative is fixed scopes per user name in `OPENCLAW_GATEWAY_AUTH_IDENTITY_SCOPES_JSON`.

## 10. Quality Requirements

### 10.1 Quality scenarios

| Scenario | Expected result | Test |
| --- | --- | --- |
| Gateway and sandbox run together with test credentials | the agent gets no tool to request or reach a credential, and the sandbox holds none | `tests/stack-security.sh` |
| A credential value in a template field backed by an environment placeholder contains JSON or template syntax | `openclaw.json` stores the placeholder; OpenClaw resolves the value from its environment | `tests/render-config.test.mjs` |
| The gateway starts on the state of a former release | it starts and the conversation is kept | `tests/state-migration.sh` |
| The stack is started without `OPENCLAW_GATEWAY_BIND_ADDRESS` | the gateway port is bound to `127.0.0.1` | `tests/compose-contract.sh` |
| A subscription model fails at a real [LiteLLM](#model-proxy) | the chat shows the login link once, the Control UI the login tab | `tests/subscription.sh` |
| [Grafana or Alertmanager](#monitoring-service) sends an alert, with and without the token | with it the chat shows the alert and no model is asked, without it 401 | `tests/subscription.sh` |
| A container in `gateway-grafana` tries every port and address | only port 8080 of the relay answers, only the alert route reaches the gateway | `tests/alert-network.sh` |
| A browser signs in at Authentik and opens the Control UI over plain HTTP behind Traefik with forward auth to an Authentik outpost, as an administrator and as a user; a client sends the sign-in headers itself | no token prompt, the device is paired, only the administrator gets admin, in the session and in the grant of the device; forged headers without a sign-in get the redirect of the outpost to the sign-in, forged headers of a signed-in user or from an untrusted address get 401 or 403; the MCP gateway runs its `openclaw` commands, and a refusal of the gateway reaches the agent as an error | `tests/forward-auth.sh` |

## 11. Risks and Technical Debt

### 11.1 Risks

- The gateway holds its configured service credentials: a flaw in [OpenClaw](#agent-runtime) or a dependency of the gateway image can expose them without the agent's help.
- No configuration stops a language model from asking for a credential in the chat; whatever the user types reaches the model.
- The Control UI accepts the browser without a configured origin (`OPENCLAW_CONTROL_UI_ALLOW_HOST_HEADER_ORIGIN_FALLBACK`, default `true`); behind a public reverse proxy it is switched off.
- The gateway-side MCP servers of the [code hosting service](#code-hosting-service) approve every tool call; the scope of the token is the boundary.
- The gateway connects to the sandbox with `strictHostKeyChecking: false` and relies on the isolation of the Docker network.
- With the login address, the Control UI runs the native pages of every installed plugin with the rights of the logged-in operator, those of `PLUGINS` included.
- The alert route does not slow down wrong tokens; its token is the barrier on `gateway-grafana`, where the relay lets nothing else of the gateway through.
- Administrators by group rest on automatic browser pairing with every scope up to `operator.admin`, which OpenClaw's security audit reports as critical: the scopes of each new browser depend on the header of the proxy alone, and a paired browser keeps its grant outside the proxy until the operator removes the device.
- In trusted-proxy mode any container on `gateway-mcp-gateway` that takes the fixed address of the MCP gateway signs in as any user; the network carries the gateway and the MCP gateway alone.
- The plugin uses SDK interfaces of [OpenClaw](#agent-runtime) that are marked experimental (Control UI descriptors, native pages, plugin routes); a release that changes them breaks the tab, the note or the route, which `tests/subscription.sh` shows.

### 11.2 Technical debt

- `openclaw-dind` runs with `privileged: true`.
- The gateway builds on an image outside `mwaeckerlin/…`, the image of [OpenClaw](#agent-runtime) itself.

## 12. Glossary

### 12.1 Terms

| Term | Meaning |
| --- | --- |
| Gateway | the service `openclaw-gateway`, which runs the agent and holds the secrets |
| Sandbox | the service `openclaw-sandbox`, where the agent's sessions run |
| Control UI | the web interface of the gateway on port 18789 |
| Skill | an instruction file of the agent, installed into the workspaces |
| MCP | Model Context Protocol, the interface between the agent and a tool server |

### 12.2 External products

| Role | Software | Purpose |
| --- | --- | --- |
| <a id="agent-runtime"></a>Agent runtime | OpenClaw, open-source project | the agent software that the gateway runs, from the image <code>openclaw/openclaw</code> |
| <a id="model-provider"></a>Model provider | OpenAI, Anthropic, Google, OpenRouter | the service of the language model that answers the agent |
| <a id="model-proxy"></a>Model proxy | BerriAI (LiteLLM), with the open-source plugin litellm-mysubs | an OpenAI-compatible endpoint in front of several model providers, self-hosted, with the subscription models of a provider account and their login page |
| <a id="monitoring-service"></a>Monitoring service | Grafana Labs (Grafana), Prometheus open-source project (Alertmanager) | the self-hosted alerting that watches the model proxy and sends its alerts as webhooks |
| <a id="chat-platform"></a>Chat platform | Telegram Messenger, Meta (WhatsApp), Discord, Salesforce (Slack), Google (Chat), Microsoft (Teams), Mattermost, Signal, Matrix, IRC networks | the messaging service through which a user talks to the agent |
| <a id="memory-service"></a>Memory service | Vectorize (Hindsight) | the self-hosted long-term memory with a bank shared by every agent and a bank of its own |
| <a id="code-hosting-service"></a>Code hosting service | GitHub, Inc., Gitea | the service that holds the repositories the agent works on |
| <a id="development-agent"></a>Development agent server | OpenCode, open-source project | the coding agent, in the sandbox on the agent's own checkout and as the central server of the cluster that a user can follow in the browser |
| <a id="tool-service"></a>Tool service | Brave, ElevenLabs, Notion, Trello (Atlassian) | web search, speech, notes and boards for the agent |
| <a id="image-registry"></a>Image registry | Docker, Inc. | the registry that serves the published images |
| <a id="container-engine"></a>Container engine | Docker, Inc. | Docker Engine with Compose and Swarm, which runs the stack and its test stacks |
| <a id="ci-service"></a>CI service | GitHub, Inc. | the service that runs the workflow which builds, tests and publishes the images |

