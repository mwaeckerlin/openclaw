# OpenClaw with an SSH sandbox

Run OpenClaw with commands and development work in a separate SSH sandbox. The gateway connects the models and chat channels; dedicated services hold the credentials the sandbox uses through MCP and the OpenCode gateway.

A single Compose stack connects the Control UI, a development sandbox, optional container builds, shared memory and monitoring alerts. Operators configure it through environment variables and Docker secrets. Users can delegate development to OpenCode and reopen a provider sign-in page directly from the conversation.

This deployment requires an operator familiar with Docker, networks and credentials. Read [Security](#security) before exposing the gateway beyond the local machine.

![Gateway and SSH sandbox](doc/overview.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml overview
cloud Docker {
  component [Openclaw:Gateway] {
    (secrets) . [Gateway]
  }
  component [Openclaw:Sandbox] {
    [Ubuntu]
  }
}
:User: --> [Gateway] : control
:Agent: --> [Ubuntu] : execute\ncommands
[Gateway] -> [Ubuntu] : ssh
@enduml
```

</details>

<a id="use"></a>

## Usage

### Chat

Open the address supplied by the operator. The default local Control UI is [http://localhost:18789/](http://localhost:18789/). In token mode, enter the gateway token in the Control UI's sign-in field and press Enter. In a deployment configured for [OIDC sign-in](#oidc-sign-in), use the identity provider account the operator has admitted.

If the browser requests device approval, the operator approves it on the gateway. Write the task in the chat composer and press Enter. Configured chat channels provide another way to talk to the same gateway.

Keep API keys, passwords and private keys out of the conversation. The operator configures service credentials; the agent uses the services made available to it. If a credential reaches the conversation, revoke it.

### Subscription login

When the operator configures a LiteLLM subscription sign-in address, the **Pages** menu of the sidebar contains **Subscription login**. Open it and select **Sign in at LiteLLM**. The provider sign-in page opens in a new browser tab; the Control UI stays open. The page also shows the address for copying.

A failed subscription model can add its sign-in link to the chat. The notice identifies a failed model call; an expired sign-in is one possible cause. Sign in again when needed, then submit the task again. The operator configures the address and permitted plugin pages under [Subscription login settings](#subscription-login-settings).

### Development tasks

Give the agent the repository, goal and acceptance criteria. Its packaged skill delegates software changes to OpenCode. By default, OpenCode works on the checkout in the agent's sandbox. Ask for the central OpenCode server when the work should be followed or taken over in its web interface; that server uses its own workspace.

The agent can continue an existing delegated session. The operator configures the local gateway and central server under [OpenCode](#opencode).

### Monitoring alerts

With alert delivery configured, Grafana and Alertmanager can post notes into the chat without a model call. The default destination is the main session, so alerts can still appear when its model fails. A note may include a subscription sign-in link when its text or model labels identify a subscription model.

The operator configures authentication, payloads and network access under [Alerts](#alerts).

### Scheduled jobs

The scheduler of the gateway runs its cron jobs at their time, also when the gateway signs users in through a proxy. An agent turn records the answer of the model, and a command job runs on the gateway and records its exit code and its output; each run stands in the run history of its job. Creating a job needs `operator.admin`, for example through the cron tools of the MCP gateway, such as `openclaw_cron_add`. The image runs the scheduler with the defaults of OpenClaw; `OPENCLAW_CRON_ENABLED` under [Agent and model configuration](#agent-and-model-configuration) and `OPENCLAW_CRON_JSON` under [Schema root sections](#schema-root-sections) change them.

## Administration

### Installation

The local setup uses Docker Compose and an owner-readable `.env` file. It publishes the Control UI on loopback by default.

#### Credentials

For the OpenAI setup below, store an [OpenAI API key](https://platform.openai.com/api-keys) in `OPENAI_API_KEY`. The commands generate the gateway token and SSH key pair:

```bash
(umask 077
  ssh-keygen -t ed25519 -f openclaw-key -N "" -C "openclaw-sandbox"
  cat > .env <<EOF
OPENCLAW_GATEWAY_TOKEN=$(pwgen 40 1)
OPENCLAW_SANDBOX_SSH_PUBLIC_KEY=$(cat openclaw-key.pub)
OPENCLAW_SANDBOX_SSH_PRIVATE_KEY=$(sed -z 's/\n/\\n/g' openclaw-key)
OPENAI_API_KEY=sk-...[PLACE-TOKEN-HERE]
EOF
  rm openclaw-key openclaw-key.pub)
```

The `umask 077` makes the created `.env` file readable and writable only by its owner. It contains credentials.

#### MCP device pairing

If you use the MCP gateway (enabled by default), generate a device keypair for secure gateway-to-MCP communication:

```bash
node generate-device-pairing.mjs
```

The command appends `OPENCLAW_DEVICE_IDENTITY` and `OPENCLAW_DEVICE_PAIRING` to `.env`. The MCP gateway uses the private key to authenticate, and the OpenClaw gateway pre-registers the public key so the device is trusted on first connect. The gateway imports a new pairing with `openclaw doctor --fix --non-interactive` at its start, once; a pairing it already holds is not imported again.

Use `--stdout` to print the values instead of writing to `.env`.

#### Start

In the foreground, with the logs in real time:

```bash
npm start
```

In the background, as a daemon:

```bash
npm run start:daemon
```

Control UI: `http://localhost:18789/`

The local setup uses plain HTTP and binds the gateway port to `127.0.0.1`. For access from another machine, use a TLS reverse proxy and restrict direct access to the gateway port.

### Operation

#### Upgrades

A new image can include a new OpenClaw release and a state migration. Before starting the gateway, the entrypoint runs `openclaw doctor --fix --non-interactive` for existing state when the release marker differs, or when a new device pairing must be imported. It records a successful conversion in `.migrated-release`. If Doctor reports an incomplete migration, startup logs a warning and the next start tries again. A fresh installation without state or pairing needs no migration. Doctor reports pre-migration SQLite backups during conversion, using names such as `state/openclaw.sqlite.pre-startup-migration-<uuid>.bak`. Check the reported path and keep a verified backup of the deployment's named volumes before upgrading.

#### Logs and health

Inspect service status and gateway logs on the deployment host:

```sh
docker compose ps
docker compose logs --tail 100 openclaw-gateway
```

The image health check requests `/healthz` on `127.0.0.1:18789` inside the gateway. A `tailnet` bind does not answer that loopback check. The default log level is `info`; use `OPENCLAW_LOGGING_LEVEL` to change it and review the sensitive-log trade-off in [Security](#security).

#### Stop

```sh
npm stop
```

This runs `docker compose down`. The named volumes retain gateway state, sandbox workspaces and inner Docker data. The stack declares `openclaw-config`, `openclaw-workspace` and `openclaw-docker`; a backup and restore must account for all data used by the deployment.

### Configuration

The gateway renders its configuration from environment variables at startup. The variables below select defaults and integrations; whole-section JSON overrides replace the corresponding template sections. `OVERWRITE_CONFIG=false` preserves the existing active file on the volume. A value that is not valid for its variable, such as an SSH host that starts with `-`, stops the gateway at its start with a message naming the variable.

#### Automatic secret mapping

The gateway entrypoint iterates over all files in `/run/secrets/` and exports each as an environment variable. The filename is uppercased and dashes are replaced by underscores, e.g.:

| Environment Variable | Secret Name | Alternative Secret Name |
|---|---|---|
| `OPENAI_API_KEY` | `openai_api_key` | `openai-api-key` |
| `OPENCLAW_SANDBOX_SSH_PRIVATE_KEY` | `openclaw_sandbox_ssh_private_key` | `openclaw-sandbox-ssh-private-key` |
| … | … | … |

The sandbox reads its public key from `OPENCLAW_SANDBOX_SSH_PUBLIC_KEY`, and where that is not set, from `/run/secrets/openclaw_sandbox_ssh_public_key`; the sandbox maps no other secret.

Every mounted gateway secret is exported with this naming conversion. Its value takes precedence over an environment variable of the same name.

The template's credential fields keep placeholders such as `"botToken": "${OPENCLAW_TELEGRAM_BOT_TOKEN}"`. OpenClaw resolves them from the gateway environment when it loads the configuration. Keep this placeholder form in JSON overrides too; a literal credential supplied through a whole-section override is stored as supplied.

#### Core configuration

| Variable | Required | Description |
|---|---|---|
| `OPENCLAW_GATEWAY_TOKEN` | yes, unless `OPENCLAW_GATEWAY_AUTH_MODE=trusted-proxy` | Shared secret for Control UI; with the sign-in of [OIDC Sign-in](#oidc-sign-in) it must stay unset |
| `OPENCLAW_SANDBOX_SSH_PUBLIC_KEY` | yes | SSH public key (ed25519) for sandbox access |
| `OPENCLAW_SANDBOX_SSH_PRIVATE_KEY` | yes | SSH private key, `\n`-encoded (gateway → sandbox) |

#### Feature configuration

| Variable | Required | Description |
|---|---|---|
| `OPENAI_API_KEY` | no | Enables the OpenAI provider and supplies Whisper's key when no Whisper override is set; primary-model selection follows the provider order under [LiteLLM configuration](#litellm-configuration) |
| `OPENROUTER_API_KEY` | no | Enables OpenRouter; takes precedence over OpenAI, Anthropic and Google for automatic primary-model selection |
| `ANTHROPIC_API_KEY` | no | Enables Anthropic and its model discovery |
| `GEMINI_API_KEY` | no | Enables the Google provider and Gemini model discovery |
| `GOOGLE_API_KEY` | no | Supplies `GEMINI_API_KEY` when the latter is unset |
| `OPENCLAW_WHISPER_API_KEY` | no | Whisper API key override; if unset and `OPENAI_API_KEY` is set, the rendered configuration uses `OPENAI_API_KEY` for Whisper |
| `OVERWRITE_CONFIG` | no | Writes the rendered template when unset or set to `true`, `1`, `yes` or `on`. `false` retains an existing active file; a missing file is always created. Catalog normalization, configured model discovery and startup migration still run. Configure the deployment through environment variables and section overrides |
| `OPENCLAW_GATEWAY_BIND` | no | Interface the gateway listens on inside its container: `lan` (default, all interfaces, needed for the published port and for the other containers of the stack), `loopback`, `tailnet`, `auto` or `custom`; also applies when `OPENCLAW_GATEWAY_JSON` sets no `bind`. The health check asks `127.0.0.1`, so with `tailnet` the container reports unhealthy |
| `OPENCLAW_SANDBOX_SSH_HOST` | no | Host name or IPv4 address of the sandbox the gateway connects to by SSH (default: `openclaw-sandbox`) |
| `OPENCLAW_SANDBOX_SSH_USER` | no | SSH user in the sandbox (default: `somebody`, the user of `mwaeckerlin/openclaw:sandbox`; its home holds the workspaces) |
| `OPENCLAW_SANDBOX_SSH_PORT` | no | SSH port of the sandbox, 1 to 65535 (default: `22`) |
| `OPENCLAW_STATE_DIR` | no | OpenClaw state directory path inside the gateway container (defaults to `~/.openclaw`) |
| `OPENCLAW_UMASK` | no | Umask of the agent's SSH sessions in the sandbox and of OpenClaw in the gateway, such as `0007`; set it on both services; empty: the default of the images, see [File permissions](#file-permissions) |
| `OPENCLAW_WORKSPACE_GID` | no | Group id, such as `500`, that gets `~/workspaces` and the folder of each scope in the sandbox with mode 2770, so its members read and write the agent's files; set on the sandbox; empty: OpenClaw's modes, see [File permissions](#file-permissions) |
| `OPENCLAW_GATEWAY_PORT` | no | Published host port of the gateway (default: 18789) |
| `OPENCLAW_GATEWAY_BIND_ADDRESS` | no | Host address the gateway port is published on; default `127.0.0.1` (loopback only). Trade-off: the Control UI uses plain HTTP token auth, so the port is not exposed beyond the local machine by default. Configure a TLS reverse proxy and restrict direct access before publishing it on another address, such as `0.0.0.0` |
| `GITHUB_TOKEN` | no | GitHub token for the separate `mcp-github` service (sandbox-side MCP); independent from `OPENCLAW_GITHUB_TOKEN`, which enables the gateway-side ACPX GitHub MCP server |
| `OPENCLAW_LOGGING_LEVEL` | no | Gateway log level (default: `info`). Trade-off: `debug` logs request details and may leak sensitive data into logs. Use it temporarily for diagnosis |
| `OPENCLAW_ELEVENLABS_API_KEY` | — | ElevenLabs API key; enables TTS via ElevenLabs (otherwise Microsoft TTS) |
| `OPENCLAW_NOTION_API_KEY` | — | Notion API key; enables Notion skill |
| `OPENCLAW_GITHUB_TOKEN` | — | GitHub personal access token; enables GitHub MCP server via ACPX (token stays gateway-side, sandbox only sees MCP tools) |
| `MCP_GITHUB_URL` | no (compose default) | MCP GitHub endpoint used from the sandbox. Default in this setup: `http://mcp-github:4000`. This value is written to `/etc/environment` by the sandbox entrypoint so the non-root SSH user can read it. |
| `MCP_GITEA_URL` | no (empty) | MCP Gitea endpoint used from the sandbox, such as `http://mcp-gitea:4000`; written to `/etc/environment` like `MCP_GITHUB_URL`. Empty: the agent's SSH sessions get no such variable |
| `MCP_GITLAB_URL` | no (empty) | MCP GitLab endpoint used from the sandbox, such as `http://mcp-gitlab:4000`; written to `/etc/environment` like `MCP_GITHUB_URL`. Empty: the agent's SSH sessions get no such variable |
| `OPENCLAW_GITEA_HOST` | — | Gitea host URL for ACPX MCP server setup |
| `OPENCLAW_GITEA_TOKEN` | — | Gitea personal access token; enables Gitea MCP server via ACPX |
| `OPENCLAW_GITEA_INSECURE` | — | Optional Gitea MCP setting (`GITEA_INSECURE`) |
| `OPENCLAW_TRELLO_API_KEY` | — | Trello API key; enables Trello skill |
| `OPENCLAW_TELEGRAM_BOT_TOKEN` | — | Telegram bot token; enables Telegram channel |
| `OPENCLAW_DISCORD_BOT_TOKEN` | — | Discord bot token; enables Discord channel |
| `OPENCLAW_SLACK_BOT_TOKEN` | — | Slack bot token; enables Slack channel |
| `OPENCLAW_SLACK_APP_TOKEN` | — | Slack app token for socket mode (`channels.slack.appToken`) |
| `OPENCLAW_BRAVE_API_KEY` | — | Brave Search API key; enables Brave plugin (else DuckDuckGo, which OpenClaw installs from npm on the first start) |
| `OPENCLAW_GOOGLECHAT_SERVICE_ACCOUNT_JSON` | — | Google Chat service account JSON; enables Google Chat channel |
| `OPENCLAW_GOOGLECHAT_SERVICE_ACCOUNT_FILE` | — | Path to Google Chat service account file |
| `OPENCLAW_MATTERMOST_BOT_TOKEN` | — | Mattermost bot token; enables Mattermost channel |
| `OPENCLAW_MATTERMOST_BASE_URL` | — | Mattermost base URL |
| `OPENCLAW_MATRIX_HOMESERVER` | — | Matrix homeserver URL |
| `OPENCLAW_MATRIX_ACCESS_TOKEN` | — | Matrix access token; enables Matrix channel |
| `OPENCLAW_MSTEAMS_APP_ID` | — | Microsoft Teams app ID |
| `OPENCLAW_MSTEAMS_APP_PASSWORD` | — | Microsoft Teams app password |
| `OPENCLAW_MSTEAMS_TENANT_ID` | — | Microsoft Teams tenant ID |
| `OPENCLAW_IRC_NICKSERV_PASSWORD` | — | IRC NickServ password |

#### File permissions

`OPENCLAW_UMASK` sets the umask on `openclaw-sandbox` and `openclaw-gateway`. Set it on both. Unset or empty, both keep the default of their images: the agent's SSH sessions run with umask 0002, so the agent creates folders with mode 775 and files with mode 664, and OpenClaw runs with umask 0022. The 0002 comes from `pam_umask` in `/etc/pam.d/common-session` of the sandbox: `/etc/login.defs` has `USERGROUPS_ENAB yes` and no `UMASK`, so it copies the owner bits of the 0022 of sshd to the group bits for `somebody`, whose group bears its name. With `0007`, every new folder and file is readable and writable for its group and closed to others, as a workspace needs whose group other services use to read and change it, such as a home that Nextcloud, Jellyfin and Immich serve. A value that is no octal umask from 0 to 0777 stops the start with a message that names the setting.

| Service | What takes the umask |
|---|---|
| `openclaw-sandbox` | Every SSH session of the agent and every program it starts: the commands of its `exec` tool, its file tools, git, OpenCode and the Docker client. The entrypoint passes the value to `pam_umask` of the SSH daemon and creates the folders of the skills it installs with it. OpenClaw's file tools create a new file with mode 600 whatever the umask, so the SSH daemon runs every command through `openclaw-ssh-session` (`ForceCommand`), which hands those two commands to `openclaw-ssh-file-tool`. It reaches the file as OpenClaw does, opening every folder on the way without following a link, and gives a file the command created, if it then is a regular file of the agent with one link and mode 600, the mode of the umask, such as 660 under `0007`; a file the tool overwrote keeps its mode. Every other command, a login shell and sftp or scp run as the SSH daemon runs them, with their input, output and exit status, and the session gets no `SSH_ORIGINAL_COMMAND`. |
| `openclaw-gateway` | OpenClaw, every program it starts, and the `openclaw` command run with `docker exec`. The files the entrypoint writes before OpenClaw starts, such as `openclaw.json` and the SSH key, keep the default. |

A file the agent changes keeps its mode. A file copied with its mode keeps at most the mode of its source: the skills the sandbox installs into the workspaces, a file of `docker cp`, and the files of a new workspace, which OpenClaw copies from the gateway into the sandbox with `tar` in an SSH session. OpenClaw creates the folder of a new scope, and missing folders above it, with mode 0700, and takes the write access of the group from `~/workspaces` and from the folder of a scope each time it starts using that scope; `OPENCLAW_WORKSPACE_GID` gives it back.

`OPENCLAW_WORKSPACE_GID` on `openclaw-sandbox`, such as `500`, shares the folders OpenClaw keeps in the agent's home with that group, so that every file tool shows the user the same folders, such as Nextcloud, Jellyfin and Immich on the home of the user. The entrypoint creates the group `workspace` with that id and adds `somebody` to it. Before the command of every SSH session, `/etc/ssh/sshrc` runs `openclaw-workspace-modes`, which gives `~/workspaces` and the folder of each scope in it (`openclaw-ssh-*`) the group and mode 2770; chmod 2770 also sets the ACL mask to `rwx`, so the default ACL of the home applies again. A scope folder that lacks the group or the mode, such as a new one, gets the group and its read and write access on everything of `somebody` in it, and the setgid bit on its folders; a file of another member of the group keeps its group and mode. The entrypoint does the same at the start as `somebody`. `PermitUserRC no` keeps a `~/.ssh/rc` of the agent from replacing `/etc/ssh/sshrc`. `~/.ssh` and the staging folders of OpenClaw (`<scope>.bootstrap-<id>`) keep mode 700 and the group `somebody`. A value that is no group id, or the id of a group the image already has, such as `0`, stops the start with a message that names the setting.

OpenClaw refuses a workspace when a folder above `~/workspaces` is writable for its group or for others and has no sticky bit, with the message «writable by other users». The home of the agent, mounted on `/home/somebody`, therefore gives its group no write access in its mode or ACL mask.

The group of `OPENCLAW_WORKSPACE_GID` writes in `~/workspaces` and in the folders of the scopes, so a program of that group, such as Nextcloud or FileBrowser, can put files there that the agent's commands run when they work in a scope: a `.git/config` with `core.fsmonitor` or `core.hooksPath`, a script in `.git/hooks`, the scripts of a `package.json` or a `Makefile`. `~/.profile`, `~/.bashrc` and `~/.gitconfig` lie in the home, where the group cannot write. `PermitUserRC no` keeps the SSH daemon from running `~/.ssh/rc`, and `~/.ssh` keeps mode 700. These programs reach the home of one user only as that user's own tools, so a file they put there runs with the rights of that same user.

The key the gateway logs in with lies outside the home in `/etc/ssh/authorized_keys/somebody` (`AuthorizedKeysFile` in `files/sshd-openclaw.conf`), mode 644 in a folder with mode 755, both owned by root; the entrypoint writes it there on every start. The agent can neither replace it nor add a key, and the SSH daemon's `StrictModes` check does not depend on the mode of the home. A program of the group can swap a folder for a link while the entrypoint works, so the entrypoint changes everything in the home as `somebody` and stops the start with a message when `~/.ssh` is no folder. As root it runs `chown -h` only on the home, `~/.ssh` and `~/workspaces`, and only when another user owns them, such as a folder Docker created for a mount; `chown -h` changes the entry itself, never the target of a link. A file another member of the group wrote keeps its owner, group and mode. A skill folder or a scope folder holding files `somebody` may not change stays as it is, with a warning in the log, and the start goes on.

The default umask stays as it is because the mode travels with a file. `COPY` in a Dockerfile keeps the mode a file has in the build context and gives the file to root, so a program that runs as another user in an image the agent builds cannot read a file the agent wrote under `0007`. With `OPENCLAW_UMASK=0007`, a Dockerfile the agent builds sets the modes itself, such as `COPY --chmod=644`.

#### LiteLLM configuration

When `LITELLM_BASE_URL`, `LITELLM_API_KEY` or `LITELLM_MASTER_KEY` is set, the template enables LiteLLM and selects `litellm/openrouter/~moonshotai/kimi-latest` by default. An explicit `OPENCLAW_PRIMARY_MODEL` takes precedence. Otherwise the template selects the first configured provider in this order: OpenRouter, OpenAI, Anthropic, Google. Their default models are `openrouter/~moonshotai/kimi-latest`, `openai/gpt-4.6`, `anthropic/claude-opus-4.6` and `google/gemini-3.1-pro-preview`, respectively.

Without a key in the gateway: set only `LITELLM_BASE_URL` to a proxy in front of LiteLLM that puts the credential (a scoped virtual key) into the `Authorization` header. OpenClaw sends no provider request without some key, so the gateway sends the fixed public value `Bearer proxy-supplied`, which the proxy replaces; model discovery sends no header. The gateway container then needs no `litellm_master_key` secret.

| Variable | Default | Description |
|---|---|---|
| `LITELLM_MASTER_KEY` | — | Bearer token for LiteLLM API authentication; leave unset when a proxy adds the credential |
| `LITELLM_API_KEY` | — | Scoped LiteLLM virtual key, e.g. as Docker secret `litellm_api_key`; takes precedence over `LITELLM_MASTER_KEY` |
| `LITELLM_URL` | `LITELLM_BASE_URL` | Base URL of LiteLLM for model discovery |
| `LITELLM_BASE_URL` | `http://litellm:4000` | Base URL for connecting to LiteLLM; enables the provider on its own |

#### Subscription login settings

LiteLLM with the plugin [litellm-mysubs](https://pypi.org/project/litellm-mysubs/) serves models through the subscription of a provider account, such as ChatGPT, under names that start with `mysubs/`. Such a model fails when the login of that account expired, and the operator signs in again on the page `/mysubs` of LiteLLM. The gateway shows where:

The **Subscription login** tab shows **Sign in at LiteLLM** and the configured address. The link opens a new browser tab. This plugin supplies a native Control UI page; its existing browser suite exercises it on `http://127.0.0.1:18789/`. Use HTTPS when providing access beyond the local host. 
In the chat, an errored call to a model matching `OPENCLAW_SUBSCRIPTION_MODEL_PREFIX` creates the configured sign-in notice once per session and run. The plugin posts it into that session without starting an agent run and appends it to the next outgoing chat-platform message, within its pending-notice window. A message that already contains the link remains unchanged.

OpenClaw's `model_call_ended` hook reports the provider, model, duration, outcome and call metadata, including `runId` (`/app/docs/plugins/hooks/prompt-and-session.md` in the image). It supplies no provider error text. The plugin identifies a failed subscription model call by its model name and outcome alone, and the note says that the subscription *may* need a new login: a model of the subscription that fails for another reason, such as a rate limit, gets the same note.

An authentication or billing failure can make OpenClaw temporarily disable a credential. Other LiteLLM models using that credential can be affected too. The bundled OpenClaw documentation scales ordinary cooldowns by the profile's recent error count: 30s after the first failure, 1min after the second and 5min from the third, capped there. Rate limits use the provider's timing separately. Billing and permanent-authentication failures initially disable the credential for 10min. A disabled inline key cannot make another model request until its window expires. A request that makes no model call creates no new model-failure notice. Check the gateway diagnostics when a credential remains disabled after signing in again. See `/app/docs/concepts/model-failover.md` in the image.

| Variable | Default | Description |
|---|---|---|
| `LITELLM_SUBSCRIPTION_LOGIN_URL` | — | Address of the login page, such as `https://litellm.example.org/mysubs`; switches on the tab and the note. Surrounding whitespace is trimmed first. The address must start with `http://` or `https://`, name a host, carry no user name or password, no space or control character and no port 0, or the gateway stops at its start with a message that names the variable and the reason |
| `OPENCLAW_SUBSCRIPTION_MODEL_PREFIX` | `mysubs/` | Start of the model names that are subscription models; the name may carry the provider in front (`litellm/mysubs/openai-codex/gpt-5.5`) |
| `OPENCLAW_CONTROL_UI_CUSTOM_PLUGINS` | `true` with `LITELLM_SUBSCRIPTION_LOGIN_URL`, else unset | `gateway.controlUi.experimental.customPlugins`: whether the Control UI runs the native pages of installed plugins, the page of the tab among them. Trade-off: native pages run with the rights of the logged-in operator; the Dockerfile adds `litellm-subscription`. Plugins installed at startup or through `PLUGINS` get the same native-page rights. `false` keeps the note in the chat and leaves the tab without its page |

#### Alerts

With `OPENCLAW_ALERT_TOKEN` set, best as the Docker secret `openclaw_alert_token`, the gateway takes alerts of [Grafana](https://grafana.com/docs/grafana/latest/alerting/configure-notifications/manage-contact-points/integrations/webhook-notifier/) and [Alertmanager](https://prometheus.io/docs/alerting/latest/configuration/#webhook_config) and writes each as a note into the chat of `OPENCLAW_ALERT_SESSION_KEY`. No model is asked: the alert also arrives while the subscription model is the one that fails. Where a label value of an alert starts with `OPENCLAW_SUBSCRIPTION_MODEL_PREFIX`, or the message text contains that prefix, the note ends with the login link of the previous section.

| Variable | Default | Description |
|---|---|---|
| `OPENCLAW_ALERT_TOKEN` | — | Token of the route, best the Docker secret `openclaw_alert_token`; switches the route on. A trailing newline of the secret file is dropped |
| `OPENCLAW_ALERT_PATH` | `/alerts` | Path of the route, an absolute URL path. When `OPENCLAW_ALERT_TOKEN` and `OPENCLAW_HOOKS_TOKEN` are both set, it must be neither `OPENCLAW_HOOKS_PATH` nor a path below it |
| `OPENCLAW_ALERT_SESSION_KEY` | `agent:main:main` | Session whose chat shows the alerts, by default the main session of the agent `main`. A missing session is created |

The route:

- **URL:** `POST http://openclaw-alert-relay:8080/alerts` from a container on the network `gateway-grafana` of this stack (`<project>_gateway-grafana`, `openclaw_gateway-grafana` for a stack started in the directory `openclaw`), or `http://127.0.0.1:18789/alerts` on the gateway host. The path follows `OPENCLAW_ALERT_PATH` on both.
- **Auth:** `Authorization: Bearer <OPENCLAW_ALERT_TOKEN>`. A request without it, with another token or with the token in the query gets 401.
- **Payload:** `Content-Type: application/json`, one of: the webhook of a Grafana contact point (its `title` and `message`), the webhook of Alertmanager (`alerts` with `status`, `labels.alertname`, `annotations.summary` or `annotations.description` and `generatorURL`), or `{"text": "<message>"}`. Up to 1MB; at most 20 alerts are listed. Alert text longer than 4000 characters is cut and marked shortened; a subscription sign-in hint can follow it.
- **Answer:** 200 `{"ok": true, "sessionKey": "agent:main:main"}`; 400 with the reason for JSON without text or alerts, 405 for another method than POST, 415 for a request without a JSON content type, 502 when the chat cannot be reached, reporting delivery failure to the sender.

Alertmanager, with the token as the file of a Docker secret:

```yaml
receivers:
  - name: openclaw
    webhook_configs:
      - url: http://openclaw-alert-relay:8080/alerts
        send_resolved: true
        http_config:
          authorization:
            type: Bearer
            credentials_file: /run/secrets/openclaw_alert_token
```

Grafana: a contact point of the integration *Webhook* with the URL `http://openclaw-alert-relay:8080/alerts`, the method `POST`, and in its optional settings the authorization scheme `Bearer` with the token as credentials (`authorization_scheme` and `authorization_credentials` in provisioning files and the API).

The gateway itself is not on `gateway-grafana`. The relay `openclaw-alert-relay` (image `mwaeckerlin/openclaw:alert-relay`, built on [mwaeckerlin/nginx](https://github.com/mwaeckerlin/nginx)) stands there alone and forwards the alert route, and only that address, to the gateway over the internal network `gateway-alert-relay`. Every other address answers 404 from the relay, so Grafana, Alertmanager or any container that joins the network reaches neither the Control UI nor the webhooks, the APIs or the websocket of the gateway, and the relay refuses a body above 1MB with 413. The relay takes `OPENCLAW_ALERT_PATH` from the same environment as the gateway.

Trade-off: the route is open to every container on `gateway-grafana` and, with `OPENCLAW_GATEWAY_BIND_ADDRESS`, to the network the gateway port is published on; the token is the barrier, and the route does not slow down wrong guesses. Use a long random token. The gateway writes the note over its own loopback listener with `OPENCLAW_GATEWAY_TOKEN`, and in trusted-proxy mode with `OPENCLAW_GATEWAY_PASSWORD`, because OpenClaw grants a plugin of the image no in-process call of `chat.inject`; without either, no note reaches the chat and the route answers 502.

#### Webhooks

The webhooks of OpenClaw (`POST /hooks/wake`, `POST /hooks/agent`, see `/app/docs/automation/cron-jobs/webhooks.md` in the image) wake the agent or start an agent turn. `OPENCLAW_HOOKS_TOKEN` switches them on beside the internal hooks of the image, which `OPENCLAW_HOOKS_JSON` would replace as a whole:

| Variable | Default | Description |
|---|---|---|
| `OPENCLAW_HOOKS_TOKEN` | — | Token of the webhooks, best the Docker secret `openclaw_hooks_token`; `openclaw.json` keeps `${OPENCLAW_HOOKS_TOKEN}`. Use another token than `OPENCLAW_ALERT_TOKEN`: this one starts agent runs |
| `OPENCLAW_HOOKS_ENABLED` | `true` | `true` or `false` |
| `OPENCLAW_HOOKS_PATH` | `/hooks` | Absolute URL path, not `/` |
| `OPENCLAW_HOOKS_ALLOWED_AGENT_IDS_JSON` | `["main"]` | Agents a webhook may address |
| `OPENCLAW_HOOKS_ALLOW_REQUEST_SESSION_KEY` | `false` | `true` lets the caller choose the session |
| `OPENCLAW_HOOKS_MAPPINGS_JSON` | — | `hooks.mappings` for paths `/hooks/<name>` |

#### OIDC sign-in

The Control UI can sign you in at your identity provider, such as Authentik, instead of asking for the gateway token. OpenClaw has no OpenID Connect client of its own: it takes the user from a reverse proxy that signed the visitor in (`gateway.auth.mode` `trusted-proxy`, `/app/docs/gateway/trusted-proxy-auth.md` in the image). [mwaeckerlin/reverse-proxy](https://github.com/mwaeckerlin/reverse-proxy) is such a proxy: with `OIDC_AUTH` it signs the visitor in through an [oauth2-proxy](https://oauth2-proxy.github.io/oauth2-proxy/), forwards the user as `X-Auth-Request-User` and removes that header from every request of the browser. The gateway then accepts that header from the proxy's address alone; a request with the header from another address gets 401, or 403 where it also carries forwarded client headers.

| Variable | Default | Description |
|---|---|---|
| `OPENCLAW_GATEWAY_AUTH_MODE` | `token` | `token`, `password`, `none` or `trusted-proxy`; `trusted-proxy` switches the sign-in through the reverse proxy on. Another value stops the gateway at its start |
| `OPENCLAW_TRUSTED_PROXIES_JSON` | `[]` | Addresses or CIDR ranges of the reverse proxy, such as `["172.31.250.10"]`; in trusted-proxy mode at least one, or the gateway stops at its start |
| `OPENCLAW_GATEWAY_TRUSTED_PROXY_USER_HEADER` | `x-auth-request-user` | Header that carries the signed-in user, the one mwaeckerlin/reverse-proxy sends: the Authentik username with the subject mode "Based on the username" |
| `OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_USERS_JSON` | every signed-in user | Users the gateway admits, such as `["alice","bob"]`; another user gets 401 |
| `OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE` | `false` | `true` pairs a new browser of a signed-in user at once; `false` leaves the pairing to an approval on the gateway host, as in token mode |
| `OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE_SCOPES_JSON` | OpenClaw's `["operator.read","operator.write","operator.approvals","operator.questions"]` | Scopes of a browser paired that way; `operator.admin` here makes every signed-in user an administrator |
| `OPENCLAW_GATEWAY_AUTH_IDENTITY_SCOPES_JSON` | — | More scopes for the sessions of single users, such as `{"alice":["operator.admin"]}`; they create no pairing |
| `OPENCLAW_GATEWAY_TRUSTED_PROXY_REQUIRED_HEADERS_JSON` | — | Headers that must come beside the user, such as `["x-auth-request-email"]` |
| `OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_LOOPBACK` | `false` | `true` trusts a proxy on the loopback address of the gateway's own container; every process in that container can then sign in as any user, the agent too where `OPENCLAW_AGENT_SANDBOX_MODE` lets it run there |
| `OPENCLAW_GATEWAY_PASSWORD` | — | Password of the callers inside the gateway, best the Docker secret `openclaw_gateway_password`: the notes of [Alerts into the Chat](#alerts) and [Subscription Login](#subscription-login-settings) reach the chat with it, and the `openclaw` command in the container signs in with it, such as `docker compose exec openclaw-gateway openclaw devices remove <deviceId>`; without it that command is refused with `unauthorized`. OpenClaw takes it only from the gateway's own loopback address |

With `OPENCLAW_GATEWAY_JSON` unset, the renderer applies these consistency checks in trusted-proxy mode: `OPENCLAW_GATEWAY_TOKEN` and the Docker secret `openclaw_gateway_token` must stay unset; `OPENCLAW_TRUSTED_PROXIES_JSON` must name at least one proxy; and `OPENCLAW_GATEWAY_PASSWORD` is required with `OPENCLAW_ALERT_TOKEN` or `LITELLM_SUBSCRIPTION_LOGIN_URL`. A failed check stops startup and names the relevant setting. Malformed values of the checked settings also stop startup.

A compose file beside `docker-compose.yml` sets this up, with the reverse proxy and the oauth2-proxy configured for Authentik as the [README of mwaeckerlin/reverse-proxy](https://github.com/mwaeckerlin/reverse-proxy#oidc-authentication) describes; here the client id is `openclaw` and the redirect URI `https://openclaw.example.com/oauth2/callback`. The gateway port is not published. The proxy has a fixed address on a network it shares with the gateway alone, and so has the MCP gateway (see [MCP gateway in trusted-proxy mode](#mcp-gateway-in-trusted-proxy-mode)):

```yaml
services:
  openclaw-gateway:
    ports: !reset []
    environment:
      OPENCLAW_GATEWAY_AUTH_MODE: trusted-proxy
      OPENCLAW_TRUSTED_PROXIES_JSON: '["172.31.250.10","172.31.250.26"]'
      OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_USERS_JSON: '["alice","openclaw-mcp-gateway"]'
      OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE: "true"
      OPENCLAW_ALLOWED_ORIGINS_JSON: '["https://openclaw.example.com"]'
      OPENCLAW_CONTROL_UI_ALLOW_HOST_HEADER_ORIGIN_FALLBACK: "false"
    secrets:
      - openclaw_gateway_password
      - openclaw_alert_token
    networks:
      - proxy-openclaw

  openclaw-mcp-gateway:
    environment:
      OPENCLAW_GATEWAY_TRUSTED_PROXY_USER: openclaw-mcp-gateway
    networks:
      gateway-mcp-gateway:
        ipv4_address: 172.31.250.26

  reverse-proxy:
    image: mwaeckerlin/reverse-proxy
    ports:
      - "${BIND_ADDRESS:+${BIND_ADDRESS:-}:}80:8080"
      - "${BIND_ADDRESS:+${BIND_ADDRESS:-}:}443:8443"
    environment:
      FORWARD: |-
        openclaw.example.com             openclaw-gateway:18789
        openclaw.example.com/monitoring  openclaw-alert-relay:8080
      OIDC_AUTH: |-
        openclaw.example.com             oauth2-proxy:4180
        openclaw.example.com/monitoring  off
    networks:
      proxy-oauth2:
      proxy-openclaw:
        ipv4_address: 172.31.250.10
      gateway-grafana:

  oauth2-proxy:
    image: quay.io/oauth2-proxy/oauth2-proxy
    environment:
      OAUTH2_PROXY_PROVIDER: oidc
      OAUTH2_PROXY_OIDC_ISSUER_URL: https://auth.example.com/application/o/openclaw/
      OAUTH2_PROXY_CLIENT_ID: openclaw
      OAUTH2_PROXY_CLIENT_SECRET_FILE: /run/secrets/oidc_client_secret
      OAUTH2_PROXY_COOKIE_SECRET_FILE: /run/secrets/oidc_cookie_secret
      OAUTH2_PROXY_HTTP_ADDRESS: 0.0.0.0:4180
      OAUTH2_PROXY_REVERSE_PROXY: "true"
      OAUTH2_PROXY_SET_XAUTHREQUEST: "true"
      OAUTH2_PROXY_UPSTREAMS: static://202
      OAUTH2_PROXY_EMAIL_DOMAINS: "*"
      OAUTH2_PROXY_SCOPE: openid email profile
      OAUTH2_PROXY_CODE_CHALLENGE_METHOD: S256
      OAUTH2_PROXY_SKIP_PROVIDER_BUTTON: "true"
      OAUTH2_PROXY_SESSION_COOKIE_MINIMAL: "true"
      OAUTH2_PROXY_COOKIE_SAMESITE: lax
      OAUTH2_PROXY_INSECURE_OIDC_ALLOW_UNVERIFIED_EMAIL: "true"
      OAUTH2_PROXY_WHITELIST_DOMAINS: auth.example.com
    secrets:
      - oidc_client_secret
      - oidc_cookie_secret
    networks:
      - proxy-oauth2

secrets:
  openclaw_gateway_password:
    file: secrets/openclaw_gateway_password
  openclaw_alert_token:
    file: secrets/openclaw_alert_token
  oidc_client_secret:
    file: secrets/oidc_client_secret
  oidc_cookie_secret:
    file: secrets/oidc_cookie_secret

networks:
  proxy-oauth2:
  proxy-openclaw:
    internal: true
    ipam:
      config:
        - subnet: 172.31.250.0/28
          # dynamic addresses come from the first /29; the fixed address .10 lies outside
          ip_range: 172.31.250.0/29
  # the gateway and the MCP gateway, nothing else
  gateway-mcp-gateway:
    internal: true
    ipam:
      config:
        - subnet: 172.31.250.16/28
          # dynamic addresses come from the first /29; the fixed address .26 lies outside
          ip_range: 172.31.250.16/29
```

mwaeckerlin/reverse-proxy sends no `x-openclaw-scopes`, and this example requires none, so on the HTTP API every allowed user, and the MCP gateway as well, gets `operator.admin`. [Administrators by group](#administrators-by-group) limits that to the members of a group.

Docker Swarm gives a service no fixed address. There the gateway trusts two subnets: the subnet of the overlay network it shares with the proxy, such as `traefik-<name>`, and a fixed `ipam` subnet of the network of the gateway and the MCP gateway, which only those two join, such as `OPENCLAW_TRUSTED_PROXIES_JSON=["10.254.24.0/24","10.254.64.0/24"]`. Every other container on those two networks can then sign in as any user. OpenClaw refuses a trusted-proxy request whose source is one of the gateway's own interface addresses, so the gateway's own address inside those subnets signs nobody in.

A path the proxy forwards without a sign-in goes to the relay `openclaw-alert-relay` of [Alerts into the Chat](#alerts), never to the gateway port: the gateway opens its websocket on every path, so a sign-in-free path to port 18789 lets anyone reach the websocket handshake of the gateway. The relay forwards the alert route alone and answers every other address with 404. The reverse proxy forwards a base path with everything below it, so the alert route lies below that base: `OPENCLAW_ALERT_PATH=/monitoring/alerts` in `.env` moves it there, for the gateway and for its relay alike. `openclaw.example.com/monitoring off` exempts the base from the sign-in, and the reverse proxy reaches the relay over `gateway-grafana`, the network Grafana and Alertmanager of another stack join to post to `http://openclaw-alert-relay:8080/monitoring/alerts`. The webhooks of [Webhooks](#webhooks) have no relay, so they stay off any sign-in-free path of the gateway's host.

##### MCP gateway in trusted-proxy mode

OpenClaw accepts no gateway token in trusted-proxy mode, so the MCP gateway of this stack (`openclaw-mcp-gateway` 1.1.10 or later) signs in as a trusted proxy of its own. It sends its user name in the header of `OPENCLAW_GATEWAY_TRUSTED_PROXY_USER_HEADER`, the further headers of its settings, and the address of the agent's MCP call as `X-Forwarded-For`, because OpenClaw requires that the forwarded client address of a request from a trusted proxy resolves to a client that is neither on loopback nor a trusted proxy. The gateway trusts the fixed address of the MCP gateway on `gateway-mcp-gateway`. That network carries the gateway and the MCP gateway alone: a further container on it could take the trusted address while the MCP gateway is down and sign in as any user. Docker hands out its dynamic addresses from the first half of the subnet (`ip_range`), so the gateway never takes the fixed address of the MCP gateway. The [MCP device pairing](#mcp-device-pairing) stays as in token mode.

| Variable | Default | Description |
|---|---|---|
| `OPENCLAW_GATEWAY_TRUSTED_PROXY_USER` | — | User name of the MCP gateway, such as `openclaw-mcp-gateway`, one the identity provider cannot issue, because an account of that name would sign in through the proxy as the MCP gateway. Set, the MCP gateway signs in as trusted proxy and reads no token; it belongs in `OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_USERS_JSON` where that list is set. Empty, the MCP gateway signs in with `OPENCLAW_GATEWAY_TOKEN` |
| `OPENCLAW_GATEWAY_TRUSTED_PROXY_HEADERS_JSON` | `{}` | Further headers of the MCP gateway, each header the gateway requires in `OPENCLAW_GATEWAY_TRUSTED_PROXY_REQUIRED_HEADERS_JSON`, such as `{"x-openclaw-scopes":"operator.admin,operator.read"}`; it holds no credential |
| `OPENCLAW_GATEWAY_TRUSTED_PROXY_HEADERS_JSON_FILE` | — | Path of a Docker secret file in the MCP gateway with further headers whose values are credentials, as a JSON object; the MCP gateway removes their values from its answers to the agent |

`docker-compose.yml` hands `OPENCLAW_GATEWAY_TRUSTED_PROXY_USER_HEADER` to the gateway and to the MCP gateway, so both use the same header.

##### Administrators by group

OpenClaw takes no group header, and its websocket grants no scopes per request: the header `x-openclaw-scopes` on the upgrade request only narrows the scopes of the session (`applyConnectionScopeCap` in upstream `src/gateway/server/ws-connection/connect-admission.ts`, line 9 of `/app/dist/message-handler-BPwNwgiB.mjs` in OpenClaw 2026.12.10). On the HTTP API the same header declares the scopes of the request, and without it every signed-in user gets every operator scope, `operator.admin` included (`resolveTrustedHttpOperatorScopes` in upstream `src/gateway/http-auth-utils.ts`, line 9 of `/app/dist/http-auth-utils-Dm3MNAZp.mjs` in OpenClaw 2026.12.10). Administrators by group therefore need a proxy that sends `x-openclaw-scopes` with the scopes of the user's groups, and these settings of the gateway:

- `OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE_SCOPES_JSON` names every scope a group may get, `operator.admin` included. The header of each request narrows the session and the grant that automatic approval writes for a new device.
- `OPENCLAW_GATEWAY_TRUSTED_PROXY_REQUIRED_HEADERS_JSON` `["x-openclaw-scopes"]` refuses every request without the header.
- The MCP gateway sends the header as well, through `OPENCLAW_GATEWAY_TRUSTED_PROXY_HEADERS_JSON`.

Traefik in front of an Authentik outpost sends it: its forward-auth middleware lists the header in `authResponseHeaders`, so Traefik removes it from the browser's request and sets the value of the outpost's answer, and a scope mapping of the Authentik proxy provider adds the header through `ak_proxy.user_attributes.additionalHeaders`. mwaeckerlin/reverse-proxy sends no such header. The proxy provider runs in the mode `forward_single` («Forward auth (single application)») and lists the scope mapping beside its managed mappings. This scope mapping (scope name `ak_proxy`), the one the test runs, sends OpenClaw's default scopes for the members of the group `openclaw-users`, adds `operator.admin` for the group `openclaw-admins` and sends no header for anybody else, whom the gateway then refuses with 401:

```python
if not ak_is_group_member(request.user, name="openclaw-users"):
    return {}
scopes = ["operator.read", "operator.write", "operator.approvals", "operator.questions"]
if ak_is_group_member(request.user, name="openclaw-admins"):
    scopes = scopes + ["operator.admin"]
return {"ak_proxy": {"user_attributes": {"additionalHeaders": {"X-OpenClaw-Scopes": ",".join(scopes)}}}}
```

As in the Traefik example of Authentik, a router of its own sends the paths of the outpost below `/outpost.goauthentik.io/`, where the sign-in starts and returns, to the outpost:

```yaml
http:
  routers:
    openclaw:
      rule: Host(`openclaw.example.com`)
      middlewares: [authentik]
      service: openclaw-gateway
    authentik-outpost:
      rule: Host(`openclaw.example.com`) && PathPrefix(`/outpost.goauthentik.io/`)
      priority: 100
      service: authentik-outpost
  middlewares:
    authentik:
      forwardAuth:
        address: http://authentik-server:9000/outpost.goauthentik.io/auth/traefik
        trustForwardHeader: false
        authResponseHeaders:
          - X-authentik-username
          - X-authentik-groups
          - X-OpenClaw-Scopes
  services:
    openclaw-gateway:
      loadBalancer:
        servers:
          - url: http://openclaw-gateway:18789
    authentik-outpost:
      loadBalancer:
        servers:
          - url: http://authentik-server:9000
```

`tests/forward-auth/` runs this setup with a proxy outpost of its own.

A proxy provider in the mode `forward_single` takes the URL of its application as its external host ([forward auth in the Authentik documentation](https://docs.goauthentik.io/add-secure-apps/providers/proxy/forward_auth/)). Where several providers of one outpost serve the same host, the outpost can answer a request for the gateway with a provider without the scope mapping, which sends no `X-OpenClaw-Scopes`. The gateway requires that header, so it refuses the user with 401 and grants no scope. So either give each provider of the outpost a host of its own, or add the scope mapping to every provider of that outpost.

With Traefik, `OPENCLAW_GATEWAY_TRUSTED_PROXY_USER_HEADER` is `x-authentik-username`.

Trade-off: `openclaw security audit` reports automatic approval with `operator.admin` as critical, because the scopes of every new device then depend on the header of the proxy alone. Automatic approval writes the grant into the record of the device, together with an operator token for that grant. The gateway hands that token to no browser that signs in through the trusted proxy, so the browser holds no credential of its own. Upstream `/app/docs/web/control-ui/connect-and-pair.md` states that supported HTTP routes accept a device token by itself as bearer authentication, so the token in the gateway state carries the full grant. Through the proxy, the header narrows each session to the user's current groups. On another way to the gateway port the header is missing: the sandbox reaches the port over `gateway-sandbox`, and the alert relay over `gateway-alert-relay`, and the gateway refuses both without a credential. A member removed from the administrator group therefore keeps `operator.admin` on that device until `openclaw devices remove <deviceId>` in the gateway container removes it, which needs `OPENCLAW_GATEWAY_PASSWORD`; `openclaw devices list` there names the device ids.

Without such a proxy, `OPENCLAW_GATEWAY_AUTH_IDENTITY_SCOPES_JSON` grants `operator.admin` by user name, and OpenClaw's named operator roles (`gateway.roles`, upstream `/app/docs/gateway/operator-scopes.md`) limit the scopes of each user.

##### Plain HTTP

Automatic approval pairs a browser on plain `http://` as well: browsers attach a device identity on every origin, and the session gets the scopes of its paired device (upstream `/app/docs/gateway/trusted-proxy-auth.md`, «Control UI pairing behavior»).

#### Hindsight memory

[Hindsight](https://github.com/vectorize-io/hindsight) serves one MCP endpoint per memory bank, `http://<service>:8888/mcp/<bank_id>/`. The agent gets two of them as MCP servers, `hindsight-shared` and `hindsight-openclaw`:

| Variable | Default | Description |
|---|---|---|
| `OPENCLAW_HINDSIGHT_SHARED_URL` | — | MCP URL of the bank all agents share |
| `OPENCLAW_HINDSIGHT_OWN_URL` | — | MCP URL of the bank of this agent |
| `OPENCLAW_HINDSIGHT_TRANSPORT` | `streamable-http` | MCP transport of both servers (`streamable-http` or `sse`) |
| `OPENCLAW_HINDSIGHT_API_KEY` | — | Key the gateway sends to both banks as `Authorization: Bearer`, e.g. as Docker secret `openclaw_hindsight_api_key` |

`OPENCLAW_MCP_JSON`, when set, replaces the whole `mcp` section, the Hindsight servers included.

#### OpenCode

The agent hands every software development task to [OpenCode](https://opencode.ai), the coding agent, which the skill `opencode-delegation` tells it to use. OpenCode runs in two places:

- **In the sandbox**, on the agent's own checkout, with the agent's tools and Docker. OpenCode comes with [mwaeckerlin/sandbox-base](https://github.com/mwaeckerlin/sandbox-base) and reaches the models of LiteLLM and the Hindsight memory banks through the service `openclaw-opencode-gateway`, an instance of `mwaeckerlin/opencode:gateway`. The gateway holds the keys and adds them on the way, so the sandbox holds none. The agent runs `opencode run "<task>"` in the checkout; this is the default whenever `OPENCODE_GATEWAY_URL` is set.
- **On the central OpenCode server** of the cluster, [mwaeckerlin/opencode](https://github.com/mwaeckerlin/opencode), in the server's own workspace, which the user follows in its web interface. The command `opencode-delegate "<task>"` sends the task to OpenCode's HTTP API, waits until OpenCode is done, and prints the answer into the conversation, with the session id for a follow-up (`--session <id>`). It asks the server for its version first: an OpenCode 2 server gets the API below `/api`, an older OpenCode 1 server the API of OpenCode 1, and an error answer to that question, such as HTTP 502 from a proxy while the server restarts, ends the command with its status. With OpenCode 2 the task goes with an id of its own, and the command prints the answer to that message, also when somebody else prompts the same session in the browser just before or after it, and without waiting for the end of that later task. The answer also takes in what the task gets back from a background job while it runs, such as the result of a subagent. A prompt that the browser sends into the running task ends that task's answer for the command, which then prints the newest text before that prompt. A notification that another client queues after the task counts toward the task's answer, and work that a background job hands back after the task has ended is not waited for. The agent takes this way when the user wants to follow or take over the work in the browser, or when no gateway is set. `opencode run --attach` reaches the server as well, but in OpenCode 1.18 it prints no answer without a terminal.

| Variable | Default | Description |
|---|---|---|
| `OPENCODE_GATEWAY_URL` | `http://openclaw-opencode-gateway:8080` in the compose file | Gateway of the OpenCode in the sandbox; set on the sandbox service, whose entrypoint exports it to `/etc/environment`; empty: no OpenCode in the sandbox |
| `OPENCODE_MODELS` | — | Comma separated model names of LiteLLM for the OpenCode in the sandbox, the first is the default; set on the sandbox service |
| `OPENCODE_SMALL_MODEL` | *(empty)* | Model name of LiteLLM for small tasks of the OpenCode in the sandbox, such as session titles; set on the sandbox service; empty: OpenCode chooses |
| `HINDSIGHT_SHARED_BANK` | — | Memory bank shared by all agents, MCP server `hindsight-shared` of the OpenCode in the sandbox; set on the sandbox service; empty: none |
| `HINDSIGHT_OWN_BANK` | — | Memory bank of this agent, MCP server `hindsight-own` of the OpenCode in the sandbox; set on the sandbox service; empty: none |
| `OPENCLAW_OPENCODE_URL` | — | URL of the central OpenCode server (`opencode serve`, default port 4096), e.g. `http://opencode:4096`, or of the proxy that adds its password; set on the sandbox service; empty: no delegation |
| `OPENCLAW_OPENCODE_TIMEOUT` | `7200` | Seconds a delegated task may take before `opencode-delegate` stops waiting, a whole number from 1 to 999999999; set on the sandbox service |

The service `openclaw-opencode-gateway` takes `LITELLM_URL` and `HINDSIGHT_URL` (defaults `http://litellm:4000` and `http://hindsight:8888`) and the key files `LITELLM_API_KEY_FILE` and `HINDSIGHT_API_KEY_FILE`, Docker secrets of its own; it shares the network `sandbox-opencode-gateway` with the sandbox and nothing else.

The sandbox reaches the central server directly, so it shares a network with it, and nothing else of the stack needs to. OpenCode's password (`OPENCODE_PASSWORD` or `OPENCODE_SERVER_PASSWORD` on the server) never belongs into the sandbox, because the agent could read it there. OpenCode 1 runs without a password unless one is set. OpenCode 2 always asks for one and generates a new one at every start when none is set. For OpenCode 2, and wherever the network between sandbox and OpenCode is not closed, give the server a fixed password, put a proxy in front of OpenCode that adds it as HTTP basic auth (user `opencode`), and point `OPENCLAW_OPENCODE_URL` at the proxy.

When configured, model lists are discovered dynamically from providers:

- LiteLLM: `LITELLM_URL/v1/models` updates `models.providers.litellm.models`; discovery uses `LITELLM_BASE_URL` when `LITELLM_URL` is unset.
- OpenAI: `${OPENCLAW_OPENAI_BASE_URL:-https://api.openai.com/v1}/models` updates `models.providers.openai.models`, unless `OPENCLAW_OPENAI_MODELS_JSON` is set.
- OpenRouter and Anthropic use their provider model-list endpoints unless their explicit model JSON lists are set.
- Google lists models through its Gemini endpoint and keeps those that support `generateContent`. `GOOGLE_API_KEY` supplies `GEMINI_API_KEY` when the latter is unset.

#### Agent and model configuration

| Variable | Default | Description |
|---|---|---|
| `OPENCLAW_PRIMARY_MODEL` | _(auto)_ | Primary model override; without it, the template selects the first configured provider and its model as described under [LiteLLM configuration](#litellm-configuration) |
| `OPENCLAW_IMAGE_MODEL` | _(primary)_ | Model that reads images, `provider/model` such as `litellm/vision` |
| `OPENCLAW_COMPACTION_MODEL` | _(primary)_ | Model that summarises a long conversation, `provider/model` such as `litellm/summary` |
| `OPENCLAW_SUBAGENT_MODEL` | _(primary)_ | Model of the sub-agents the agent starts, `provider/model` such as `litellm/coding` |
| `OPENCLAW_HEARTBEAT_INTERVAL` | `0s` | Unset, or a zero duration such as `0s`. The inspected OpenClaw 2026.11.12 documentation describes migration from heartbeat monitors to automation jobs (`/app/docs/gateway/heartbeat.md` in the image). This deployment writes no heartbeat; any other value stops startup with a message naming the variable |
| `OPENCLAW_TIMEOUT_SECONDS` | `300` | Agent execution timeout in seconds |
| `OPENCLAW_MAX_CONCURRENT` | `5` | Maximum concurrent agents |
| `OPENCLAW_CRON_ENABLED` | _(unset)_ | Writes `cron.enabled` when set; the default template omits the `cron` section when unset |
| `OPENCLAW_BASE_PATH` | _(empty)_ | Base path for Control UI (e.g. `/openclaw` behind reverse proxy) |
| `OPENCLAW_AGENT_SCOPE` | `agent` | Sandbox scope for agent sessions; allowed: `session`, `agent`, `shared` |
| `OPENCLAW_DM_SCOPE` | `main` | DM scope for session routing; allowed: `main`, `per-peer`, `per-channel-peer`, `per-account-channel-peer` |
| `OPENCLAW_SESSION_VISIBILITY` | `agent` | Session visibility for tools; allowed: `agent`, `global` |
| `OPENCLAW_SESSION_TOOLS_VISIBILITY` | `all` | Which tools are visible in sandbox sessions; allowed: `all`, `none` |

#### Plugin configuration

| Variable | Default | Description |
|---|---|---|
| `OPENCLAW_PLUGINS_JSON` | — | Full `plugins` section as JSON |
| `OPENCLAW_PLUGIN_ENTRIES_JSON` | — | Additional `plugins.entries` object merged into the generated config |
| `PLUGINS` | — | Manual install spec passed to `openclaw plugins install` |

Example:

```bash
OPENCLAW_PLUGIN_ENTRIES_JSON='{"matrix":{"enabled":true,"config":{"homeserver":"https://matrix.example","accessToken":"${OPENCLAW_MATRIX_ACCESS_TOKEN}"}}}'
PLUGINS='@openclaw/matrix'
```

#### Schema root sections

Each root section in `files/openclaw.json.j2` is configurable via a section JSON variable:

`OPENCLAW_<SECTION>_JSON`

Example:

```bash
OPENCLAW_GATEWAY_JSON='{"mode":"local","bind":"lan","port":18789,"auth":{"mode":"token","token":"${OPENCLAW_GATEWAY_TOKEN}"}}'
```

Supported section variables (from official OpenClaw schema roots):

`OPENCLAW_META_JSON`, `OPENCLAW_ENV_JSON`, `OPENCLAW_WIZARD_JSON`, `OPENCLAW_DIAGNOSTICS_JSON`, `OPENCLAW_LOGGING_JSON`, `OPENCLAW_UPDATE_JSON`, `OPENCLAW_TELEMETRY_JSON`, `OPENCLAW_BROWSER_JSON`, `OPENCLAW_UI_JSON`, `OPENCLAW_SECRETS_JSON`, `OPENCLAW_AUTH_JSON`, `OPENCLAW_ACCESS_GROUPS_JSON`, `OPENCLAW_ACP_JSON`, `OPENCLAW_MODELS_JSON`, `OPENCLAW_NODE_HOST_JSON`, `OPENCLAW_AGENTS_JSON`, `OPENCLAW_WORKTREE_ROOT_JSON`, `OPENCLAW_WORKTREE_ACCELERATION_JSON`, `OPENCLAW_TOOLS_JSON`, `OPENCLAW_SECURITY_JSON`, `OPENCLAW_BINDINGS_JSON`, `OPENCLAW_BROADCAST_JSON`, `OPENCLAW_ATTACHMENTS_JSON`, `OPENCLAW_MESSAGES_JSON`, `OPENCLAW_TTS_JSON`, `OPENCLAW_COMMANDS_JSON`, `OPENCLAW_APPROVALS_JSON`, `OPENCLAW_SESSION_JSON`, `OPENCLAW_CRON_JSON`, `OPENCLAW_TRANSCRIPTS_JSON`, `OPENCLAW_HOOKS_JSON`, `OPENCLAW_CHANNELS_JSON`, `OPENCLAW_DISCOVERY_JSON`, `OPENCLAW_TALK_JSON`, `OPENCLAW_GATEWAY_JSON`, `OPENCLAW_CLOUD_WORKERS_JSON`, `OPENCLAW_DESKTOP_JSON`, `OPENCLAW_MEMORY_JSON`, `OPENCLAW_MCP_JSON`, `OPENCLAW_SKILLS_JSON`, `OPENCLAW_PLUGINS_JSON`, `OPENCLAW_SURFACES_JSON`, `OPENCLAW_PROXY_JSON`.

The value is JSON, also for a root that is a single value: `OPENCLAW_WORKTREE_ROOT_JSON='"/home/node/worktrees"'`.

If `OPENCLAW_<SECTION>_JSON` is set, it replaces that full section from the template. If not set, the template defaults and feature toggles apply.

Plugin configurations are supported in two modes:

- complete plugin section replacement via `OPENCLAW_PLUGINS_JSON`
- additive plugin entry mapping via `OPENCLAW_PLUGIN_ENTRIES_JSON`

#### Individual overrides

In addition to section-level JSON overrides, common single settings can be overridden directly via environment variables.

Most useful groups:

- Models and providers: `OPENCLAW_MODELS_MODE`, `OPENCLAW_OPENAI_BASE_URL`, `OPENCLAW_OPENAI_MODELS_JSON`, `OPENCLAW_LITELLM_*`, `OPENCLAW_AGENT_MODELS_JSON`
- Agent runtime: `OPENCLAW_AGENT_SANDBOX_MODE`, `OPENCLAW_AGENT_WORKSPACE_ACCESS`, `OPENCLAW_SUBAGENT_*`
- Tools and media: `OPENCLAW_TOOLS_DENY_JSON` (default `["secrets"]`), `OPENCLAW_TOOLS_ELEVATED_ENABLED` (default `false`), `OPENCLAW_TOOLS_FS_WORKSPACE_ONLY`, `OPENCLAW_LOOP_DETECTION_*`, `OPENCLAW_MEDIA_AUDIO_*`, `OPENCLAW_TTS_*`
- Messaging and hooks: `OPENCLAW_MESSAGES_QUEUE_*`, `OPENCLAW_COMMANDS_*`, `OPENCLAW_HOOKS_*` (the webhooks in [Webhooks](#webhooks)), `OPENCLAW_ALERT_*` ([Alerts into the Chat](#alerts))
- Channels: `OPENCLAW_TELEGRAM_*`, `OPENCLAW_DISCORD_*`, `OPENCLAW_SLACK_*`, `OPENCLAW_WHATSAPP_*`, `OPENCLAW_GOOGLECHAT_*`, `OPENCLAW_MATTERMOST_*`, `OPENCLAW_SIGNAL_*`, `OPENCLAW_IRC_*`
- Gateway and UI: `OPENCLAW_GATEWAY_*` (the sign-in of [OIDC Sign-in](#oidc-sign-in) among them), `OPENCLAW_CONTROL_UI_*`, `OPENCLAW_ALLOWED_ORIGINS_JSON`, `OPENCLAW_TAILSCALE_*`, `OPENCLAW_TRUSTED_PROXIES_JSON`
- Plugins and MCP/ACPX: `OPENCLAW_PLUGIN_*`, `OPENCLAW_ACPX_*`, `OPENCLAW_GITHUB_TOKEN`, `OPENCLAW_GITEA_*`, `PLUGINS`

For token/secret-based channels, there is intentionally no separate `*_ENABLED` toggle: the token/secret is the feature enabler.

Special case:

- `OPENCLAW_ALLOWED_ORIGINS_JSON` sets `gateway.controlUi.allowedOrigins`.
- There is no built-in default for `allowedOrigins`; if not set, the field is not written.

Model handling:

- Agent model mappings can be set via `OPENCLAW_AGENT_MODELS_JSON`.
- Provider model catalogs are managed per provider (`models.providers.*.models`), including LiteLLM discovery via `LITELLM_URL` with `LITELLM_API_KEY`, `LITELLM_MASTER_KEY` or, behind a proxy, no key.

For a full technical variable reference, use the gateway service environment block in `docker-compose.yml` and the template defaults in `files/openclaw.json.j2`.

### Docker in Docker

The `openclaw-dind` service provides the sandbox's own Docker daemon. To disable it, remove that service and the sandbox's `DOCKER_HOST` variable, and remove the sandbox's dependency on the service.

Enable it when the agent needs to build, run and test containerized applications. Writing, research and scripts that use no container runtime can operate without it.

Security warning: The AI has full control of the DinD daemon. It can destroy all inner images and containers or exhaust disk space on the `openclaw-docker` volume. The daemon runs without root and uses its own Docker data volume. Its service remains privileged. Enable it only for workloads that may control and consume those resources.

#### DinD in Docker Swarm

Docker Swarm does not support `privileged: true` in stack deploy files. Docker-in-Docker is therefore not supported in this Swarm setup.

#### Production checklist

- [ ] All secrets via `docker secret`, not environment variables
- [ ] Encrypted overlay network (`--opt encrypted`)
- [ ] Port 18789 behind TLS reverse proxy (nginx, Traefik, Kong)
- [ ] Firewall restricts access to gateway port
- [ ] Consider `read_only: true` + `tmpfs` mounts if OpenClaw supports it

### Security

The default configuration separates the gateway's service credentials from the agent's command sessions. Commands and file tools run in the SSH sandbox. The gateway's environment and configuration volume are not mounted into it. Model, channel and MCP credentials belong in the gateway or their dedicated services; the sandbox receives its SSH public key.

The template denies the `secrets` tool, disables elevated execution and limits file tools to the workspace. Its credential fields use `${VARIABLE}` placeholders, which OpenClaw resolves from the gateway environment. The MCP gateway filters credentials from replies returned to the sandbox, including log text; its own [test register](https://github.com/mwaeckerlin/openclaw-mcp-gateway/blob/master/TESTS.md) describes that boundary.

A model can still ask for a credential in chat. The packaged skill tells the agent to refuse one. Anything a user writes in the conversation reaches the model and transcript. Revoke a credential that reaches the conversation.

#### Containers

The sandbox provides the agent's tools and workspace. Its SSH daemon starts the agent's sessions as `somebody`. File-tool restrictions apply to those tools; shell commands can still read the sandbox's system files, including `/etc/passwd` and `/proc`. Keep host secrets and production data out of its environment and mounted volumes.

The gateway, sandbox and integration services use `no-new-privileges`. The sandbox has `pids_limit: 256`. The optional Docker daemon is a privileged service whose daemon runs without root. The agent controls its inner containers, images and persistent `openclaw-docker` data; the service receives no host Docker socket. Restarting it preserves that named volume.

#### Networks

The stack connects service pairs through dedicated bridge networks. Most networks use Compose's ordinary bridge configuration; `gateway-alert-relay` is explicitly internal. Gateway and sandbox share `gateway-sandbox` for SSH. That connection does not block requests in the opposite direction, so gateway authentication and tool policy remain separate controls.

Only the gateway's UI/API port is published. Its default host address is `127.0.0.1`; `OPENCLAW_GATEWAY_BIND_ADDRESS` changes it. For access from another machine, put a TLS reverse proxy in front and restrict direct access to the gateway. A deployment operated only through a chat platform, such as Telegram, can remove the published UI port.

Network separation does not encrypt traffic. Use encrypted overlay networks for a suitable Swarm deployment, such as `networks.<network>.driver_opts.encrypted: "true"`, or an appropriate service mesh. Docker Swarm does not support this stack's privileged Docker-in-Docker service; see [Docker in Docker](#docker-in-docker).

#### Credentials

Use Docker secrets for production credentials. Docker makes a mounted secret available under `/run/secrets/<name>`; the gateway converts its name to an uppercase environment variable and replaces dashes with underscores. A vault can supply the deployment's secrets where its platform uses one.

Keep `${VARIABLE}` placeholders in whole-section JSON overrides. A literal credential in an override is stored as supplied. `OPENCLAW_TOOLS_JSON`, `OPENCLAW_AGENTS_JSON` and a sandbox mode other than `all` can change the default execution and credential restrictions. `OPENCLAW_TOOLS_ELEVATED_ENABLED=true` enables execution in the gateway; removing `secrets` from `OPENCLAW_TOOLS_DENY_JSON` exposes that tool. Review each override before enabling it.

MCP services hold the tokens their APIs require. The sandbox can use the operations those tokens permit, so scope each token to the work it needs. This applies to the OpenClaw command gateway and the GitHub, Gitea and GitLab services. The OpenCode gateway similarly holds the model and memory credentials used by OpenCode in the sandbox.

#### SSH host keys

The template sets `strictHostKeyChecking: false`. The SSH connection therefore relies on the deployment's network and DNS rather than a pinned host key. Consider host-key pinning when hardening that connection.

#### Tool policy

`tools.fs.workspaceOnly: true` limits file tools to the workspace. Shell execution remains subject to the container's permissions. Loop detection is enabled to limit repeated tool and agent calls and their model costs.

#### Control UI

`OPENCLAW_CONTROL_UI_ALLOW_HOST_HEADER_ORIGIN_FALLBACK` defaults to `true`. For a public reverse proxy, set it to `false` and configure `OPENCLAW_ALLOWED_ORIGINS_JSON`. OpenClaw reports the enabled fallback as a dangerous configuration flag.

When a browser requires device approval, list its request on the deployment host and approve that request ID:

```sh
docker compose exec openclaw-gateway openclaw devices list
docker compose exec openclaw-gateway openclaw devices approve <requestId>
```

With `LITELLM_SUBSCRIPTION_LOGIN_URL`, custom plugin pages default to enabled. They run with the signed-in operator's rights, including pages from plugins installed through `PLUGINS`. Review those plugins before enabling them. `OPENCLAW_CONTROL_UI_CUSTOM_PLUGINS=false` retains the chat notice and disables the native page.

#### Trusted proxies

`OPENCLAW_TRUSTED_PROXIES_JSON` defaults to `[]`. Configure the actual reverse proxy address. Trusting a whole container network can admit forged user headers from another service and can also reject direct clients that send none of the expected forwarding headers.

In `trusted-proxy` mode, use a fixed proxy address on a network shared only with the gateway and remove the gateway's published host port. The user header identifies the signed-in username. Keep Authentik's user-controlled username changes disabled when `OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_USERS_JSON` grants access by that name. An email address can change and does not provide that stable username policy.

An unset allowed-users list admits every authenticated user. `OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE=true` approves a signed-in user's browser automatically. Review its scopes and any per-user administrator scope before enabling it. [OIDC sign-in](#oidc-sign-in) lists the settings, the MCP gateway as trusted proxy on its own network, and administrators by group.

#### Service permissions

The gateway-side ACPX GitHub and Gitea integrations use `permissionMode: approve-all`. Their token scopes determine the operations available to the agent.

Chat channels default to pairing unknown direct-message senders; Telegram groups also require a mention by default. An open policy such as `OPENCLAW_TELEGRAM_DM_POLICY=open` lets additional senders operate the agent.

The alert route requires `OPENCLAW_ALERT_TOKEN` and does not slow down wrong-token attempts. It is reachable through the relay on `gateway-grafana` and through any published gateway address. Use a long random token. [Alerts](#alerts) describes its payload and authentication.

The inner Docker daemon listens without TLS or authentication on port 2375, selected by `DOCKER_TCP_PORT`, in `sandbox-dind`. The sandbox controls that daemon by design. Keep that network and the daemon's port private to the intended services.

## Development

### Tests

```bash
npm install
npm run build
npm test
```

`npm test` runs the groups listed in [TESTS.md](TESTS.md). The tests cover:

- Feature and test registers, template defaults, credential escaping, input validation and Compose wiring.
- Gateway configuration validation and startup health; migration of earlier releases' state with conversations preserved.
- Repeated sandbox startup on a populated workspace volume, configured MCP endpoints in SSH sessions, and access to a real Gitea through its credential-holding MCP service.
- Development delegation to OpenCode in the sandbox and on the central server, keeping service keys outside the sandbox; access to both Hindsight banks with a mounted secret.
- The native Subscription login page in Chromium and Firefox, one sign-in notice after a failed subscription model call, authenticated alert delivery without a model call, and refusal of an unauthenticated alert. These tests use LiteLLM, Alertmanager and Grafana.
- Alert-network access through the relay alone, with probes for the gateway's ports and routes.
- OIDC sign-in through the reverse proxy, Authentik and oauth2-proxy in Chromium and Firefox; refusal of excluded users and forged user headers through the proxy and from another address.
- Sign-in through Authentik and Traefik with forward auth to an Authentik outpost in Chromium and Firefox: the Control UI without a token prompt, device pairing over plain http, `operator.admin` for the admin group alone, in the session and in the grant of the device, refusal of forged headers and of a user without a scope header, the MCP gateway's commands as trusted proxy, a scheduled agent turn with qwen3:0.6b on Ollama and a scheduled command job run at their time, the gateway password from the gateway's own loopback alone, and the removal of a paired device with `openclaw devices remove` in the gateway container. The stack needs the image mwaeckerlin/openclaw-mcp-gateway 1.1.11 or later, whose device list shows the scopes of each device token.
- Gateway and sandbox together with synthetic credentials, checking tool restrictions and the absence of those credentials from the sandbox.

These are test requirements; the current run's journal supplies its results.

### Images and publication

The gateway image `mwaeckerlin/openclaw:gateway` builds on the official [`openclaw/openclaw`](https://hub.docker.com/r/openclaw/openclaw) image, which supplies the upstream OpenClaw release. The sandbox image `mwaeckerlin/openclaw:sandbox` builds on [mwaeckerlin/sandbox-base](https://github.com/mwaeckerlin/sandbox-base), the relay of the alert route `mwaeckerlin/openclaw:alert-relay` on [mwaeckerlin/nginx](https://github.com/mwaeckerlin/nginx).

GitHub Actions ([.github/workflows/docker.yml](.github/workflows/docker.yml)) builds the three images for amd64 and arm64 on every push to `master`, and in its hourly check when a parent image or a download changed or the image is a week old, pushes them, runs the test groups of `npm test` on the pushed images in nine ranges (`npm run test:range:contracts`, `test:range:image`, `test:range:tools`, `test:range:opencode`, `test:range:e2e`, `test:range:migration-2026.6.9`, `test:range:migration-2026.9.6`, `test:range:forward-auth-chromium` and `test:range:forward-auth-firefox`), one job each per architecture, and publishes them on Docker Hub with the reusable workflow of [mwaeckerlin/scratch](https://github.com/mwaeckerlin/scratch). Besides `gateway`, `sandbox` and `alert-relay`, each image carries the tags `<tag>-YYYYMMDD`, `<tag>-<version>` and `<tag>-<version>-YYYYMMDD`, the version taken from `package.json`. `npm run deploy` pushes the locally built images.

## Internals

![Services and connections](doc/architecture.svg)

<details>
<summary>PlantUML source</summary>

```plantuml

@startuml architecture
actor User as user

cloud docker {

  node "mwaeckerlin/openclaw:gateway" as gw {
    [Gateway] as ctrl
    storage "openclaw-config" as cfg
    ctrl - cfg
  }

  node "mwaeckerlin/openclaw-mcp-gateway" {
    [MCP OpenClaw Server] as mcp
  }

  node "mwaeckerlin/openclaw:sandbox" as sb {
    [Sandbox] as sshd
    storage "openclaw-workspace" as ws
    sshd -right- ws
  }

  node "mwaeckerlin/dockindock" as dind {
    [Docker] as dd
    storage "openclaw-docker" as dv
    dd -left- dv
  }

  node "mwaeckerlin/mcp-github" {
    [Github-Gateway] as gh
  }
}

user --> ctrl : "HTTP"
ctrl --> sshd : "SSH"
sshd --up--> mcp : openclaw\ncommands
mcp --up--> ctrl : forward\ncommands
sshd -left-> dd : docker
sshd --> gh
gh ----> [GitHub]
@enduml
```

</details>
