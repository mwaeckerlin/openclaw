- 2026-12-23 **1.1.24**
    - OpenClaw 2026.12.18 shows the heading "Proxy sign-in failed" where it showed "Proxy authentication required" when the gateway refuses a user signed in through the proxy (openclaw/openclaw#223048). The OIDC test of a signed-in user outside the allowed users waited for the old text, so every scheduled pipeline since 2026-12-22 19:17 UTC failed in both e2e jobs. The test now waits for the new heading. The gateway still refuses that user, and the HTTP API still answers 401.

- 2026-12-17 **1.1.23**
    - The forward-auth test of the browser's device token expected 403 for `oc-user`'s own token through the proxy on the session kill, which needs `operator.admin`. OpenClaw 2026.12.14 refuses a personal device token with 401 on every HTTP route that takes no device token, before it looks at the user or the scopes (`src/gateway/http-auth-utils.ts:649-659`), and the session kill takes none, so the 1.1.22 pipeline failed. The test now expects 401 for every token on that call, also for `oc-admin`'s own, and shows with the same call without a token that `oc-user` gets 403 and `oc-admin` 404, so the 401 is the refusal of the token.

- 2026-12-17 **1.1.22**
    - `OPENCLAW_UMASK` on the sandbox and the gateway sets the umask of the agent's SSH sessions, of everything they start, of OpenClaw and of the `openclaw` command in the gateway. With `0007`, every folder and file the agent creates is readable and writable for its group and closed to others, so services that share the workspace through its group, such as Nextcloud, Jellyfin and Immich, can change them. OpenClaw's file tools create a new file with mode 600 whatever the umask, so the sandbox runs every SSH command through `openclaw-ssh-session` (`ForceCommand`), which gives a file that the write or create command of a file tool created the mode of the umask. It reaches the file without following a link on the way and changes only a regular file of the agent with one link and mode 600; a file the tool overwrote keeps its mode, and every other command, a login shell and sftp or scp run unchanged, with their exit status or signal and the signal handling sshd gives them. Unset or empty, nothing changes. A value that is no octal umask from 0 to 0777 stops the start with a message that names the setting.
    - `OPENCLAW_WORKSPACE_GID` on the sandbox, such as `500`, gives `~/workspaces` and the folder of each scope in it the group with that id and mode 2770, also for a scope OpenClaw creates while it runs: before the command of every SSH session, `/etc/ssh/sshrc` gives back the group's write access that OpenClaw takes from these folders, which also sets the ACL mask so the default ACL of the home applies again. The files OpenClaw copies into a new scope get the group and its access. `~/.ssh` and OpenClaw's staging folders keep mode 700. A program of the group can swap a folder for a link while the entrypoint works, so the entrypoint changes everything in the home as the agent's user, and a `~/.ssh` that is no folder stops the start with a message. The entrypoint no longer gives the whole home to the agent's user on every start: root gives it only the home, `~/.ssh` and `~/workspaces` when another user owns them, so a file that another member of the group wrote keeps its owner, group and mode, also in a scope folder. The key the gateway logs in with lies in `/etc/ssh/authorized_keys/somebody`, owned by root, so the agent can neither replace it nor add a key. The README names the files of a scope, such as `.git/config`, through which a program of the group runs commands as the agent's user. Unset or empty, nothing changes. A value that is no group id, or the id of a group the image already has, stops the start with a message that names the setting.
    - OpenClaw 2026.12.12 gives a browser that signs in through the proxy a personal device token. Before, the forward-auth test required that the browser get no token. It now checks that the token grants no more than the proxy's scope header. The gateway refuses the token when the request does not come through the proxy. It gives no administration to a signed-in user who presents another user's token, also when the proxy sends no scope header for that user, and also at the gateway without an allow list.

- 2026-12-16 **1.1.21**
    - The delegation test runs the cases of the simulated servers `tests/opencode-busy-server.cjs` and `tests/opencode-slow-wait.cjs` against a real OpenCode 2 server from the sandbox image, as hermes 1.0.19 does. `tests/opencode-slow-wait.cjs` is removed. `tests/opencode-busy-server.cjs` keeps the two cases that the real server cannot stage on demand: a run that ends in the millisecond of its prompt, and a run that stores a failed step and then answers. The maintainer decided for hermes that a scripted model with template answers stands in the place of a real model, because a small model answers unreliably, and this release applies that decision to openclaw. The scripted model, its proxy that holds, slows or fails a request on a mark in the prompt, and the second client of the session are copied from hermes 1.0.19.
    - The delegation test also covers a request to the model that the server retries, a run that fails, and the server that answers the version question as OpenCode 1 does.
    - The stack security test runs a cron agent turn whose tool runs in the sandbox. The scripted model calls `exec`, the command writes a new UUID into a file in the sandbox, and the run record of the job holds that UUID, which the model gets only from the tool result.
    - The tests that used `tests/openai-stub.cjs` keep it. The maintainer's decision for hermes leaves out the real Ollama model for them.

- 2026-12-14 **1.1.20**
    - The forward-auth test reads the answer to a forged user header through Traefik by its status line. In the arm64 Firefox job of the 1.1.19 pipeline the 401 of the gateway arrived, and Playwright then stopped with «aborted» because the chunked body of that refusal broke off, so the image was not published.

- 2026-12-14 **1.1.19**
    - The agent turn of the cron test in the forward-auth test runs without tools. With the schemas of every tool in its prompt, qwen3:0.6b on the CPU took 158.6s in the amd64 job of the 1.1.18 pipeline and had not answered 335s after the job time in both arm64 jobs, so they failed. Without tools the turn took 17.8s on a workstation instead of 117s. The test prints each request to Ollama with its duration.

- 2026-12-14 **1.1.18**
    - The MCP gateway keeps its `openclaw` commands when the gateway signs users in through a reverse proxy. It signs in as a trusted proxy with its own user from a fixed address on its own network; the example compose file and the README show the settings and why no other service may join that network.
    - The README describes how administrators follow a group of the identity provider: the proxy sends the scopes of the user's groups, and the gateway requires them on every request. It names the audit finding this causes and the alternative of scopes per user name.
    - The README states that OpenClaw pairs a browser on plain HTTP through the reverse proxy as it does one on HTTPS, and a test measures it.
    - `opencode-delegate` hands tasks to a central server of OpenCode 2 again. OpenCode 2.5.1 serves its API below `/api` and answered the old request with HTTP 405; the command asks the server for its version and keeps the old API for a server of OpenCode 1. The sandbox check takes the version output `opencode v2.5.1`. OpenCode 2 always asks for a password, so the README asks for a fixed server password and a proxy that adds it, with `OPENCLAW_OPENCODE_URL` pointing at the proxy.
    - `opencode-delegate` ends at `OPENCLAW_OPENCODE_TIMEOUT` as a whole. Before, each request had the full timeout of its own, so a wait that started just before the deadline could make the command take almost twice as long.
    - A new test signs in through Authentik's own login flow and Traefik with forward authentication to an Authentik proxy outpost, in Chromium and Firefox: the Control UI opens without a token prompt, a browser on plain HTTP is paired, only a member of the administrator group gets admin, in its session and in the grant of its paired device, a browser signed in through the proxy gets no device token, an allowed user without a scope header is refused by a gateway with and by one without a list of allowed users, a user outside the application is refused by Authentik, forged sign-in and scope headers are refused, the MCP gateway runs its commands, and a refusal of the gateway reaches the agent as the error of its command.
    - The README states that mwaeckerlin/reverse-proxy sends no scope header, so on the HTTP API every allowed user and the MCP gateway get admin, and which subnets the gateway trusts in Docker Swarm. Its Traefik example shows the scope mapping of Authentik and the router of the outpost's own paths, and it says that an outpost shared by several providers needs a host per provider or the scope mapping on every provider. The forward-auth test needs the MCP gateway 1.1.11, which shows the scopes of each device token.
    - A test delegates a task to `mwaeckerlin/opencode:sandbox` as production pulls it.
    - A test follows a scheduled agent turn and a scheduled command job on the gateway behind the sign-in proxy to their results: the scheduler runs both at their time with the cron settings of the image, the agent turn records the answer of a small real model on Ollama, and the command its exit code and output.
    - `openclaw` in the gateway container, such as `openclaw devices remove <deviceId>`, signs in with the gateway password of the Docker secret `openclaw_gateway_password`. Before, `docker exec` started it without the variables the entrypoint sets from the secrets, and in trusted-proxy mode it failed with "gateway.auth.password is configured as a secret reference but is unavailable in this command path". A test removes the device of the MCP gateway this way and shows its next call refused, and another one shows that the gateway takes the password from its own loopback address only, never from a network client, also not from one that names `127.0.0.1` in `X-Forwarded-For`.
    - `opencode-delegate` answers with the answer of its own task when it continues a session of OpenCode 2 that is still busy with an earlier one. Before, the end of the earlier run ended the wait, and the command printed the earlier answer. The task now goes with an id of its own, and the command prints the answer to that message, also when another client prompts the same session just before or after it, or the run ends in the millisecond of the prompt, and without waiting for the run of a later prompt; the result of a background job that comes back while the run goes on belongs to the answer. A run that recovers from a failed step answers with exit code 0.
    - `opencode-delegate` stops with exit code 5 and a message that names the HTTP status when the server answers its version request with an error such as 502. Before, it took the server for OpenCode 1 and sent the task to the old routes. OpenCode 1 answers the request with its web page or with 404.
    - `opencode-delegate` waits for a server of OpenCode 2 that names its version late. Before, it took a server that did not answer within 10s for OpenCode 1 and failed with an HTTP 404 or 405 of the old routes.
    - `opencode-delegate` stops with a message that names `OPENCLAW_OPENCODE_TIMEOUT` when the setting is no whole number of seconds from 1 to 999999999. Before, bash stopped it with an arithmetic error.
    - The OIDC and forward-auth tests run Authentik and its outpost from the images of the newest Authentik release, which they read from GitHub before the start, and stop when GitHub does not name it.
    - `npm test` runs one test group at a time on a CI runner (`CI=true`). Before, it admitted a second group before the first one had taken its memory, and a runner of 16GB could lose both to the OOM killer.
    - The pipeline runs the test groups in ten ranges, one job each per architecture, on the pushed images, so that no job reaches the time limit of the runner. The stack ownership contract runs its sections in two parts, `test:ownership:1` and `test:ownership:2`, and `--list` and `--sections` of `tests/stack-ownership.sh` name and select them; the pipeline contract checks that the parts run every section once.
    - The test scripts read the published name of an image from the `image:` of its service in `docker-compose.yml`, and the pipeline contract compares both.

- 2026-12-10 **1.1.17**
    - The OIDC test of the gateway password on loopback asks again while the gateway answers 503 «Tool policies are starting. Please retry.». OpenClaw 2026.12.7 answers so after the password until its plugin runtime is ready, and on the GitHub runner that took 100s after `/healthz` turned healthy, so the test failed the pipeline of 1.1.16.

- 2026-12-10 **1.1.16**
    - The sandbox image carries the skill of `mwaeckerlin/mcp-gitea` beside the GitHub MCP skill, so the agent finds how to use the Gitea MCP server at `MCP_GITEA_URL`.
    - The test of a stalled OpenCode server times the wait inside the client container. Timed by the test script, a pause of the run by the machine queue counted as waiting time and failed the test after 45s, although the client had ended its wait with the 3s message and exit 4.

- 2026-12-02 **1.1.15**
    - The Firefox run of the failed-model test types its chat message key by key before it presses Enter. Playwright's `fill()` in Firefox enters text as an IME composition, and the Control UI ignores an Enter within 100 ms after a composition, so the message was never sent.

- 2026-12-02 **1.1.14**
    - Adapted to OpenClaw 2026.12.1. Operators find the tab **Subscription login** in the **Pages** menu of the sidebar, which the button **Pages** opens.
    - OpenClaw 2026.12.1 answers a webhook wake in the legacy mode `next-heartbeat` with 503 unless a scheduled automation of the session takes it. Callers of `/hooks/wake` send the mode `now`, the default; the webhook test does the same and runs after the browser tests, because the wake starts a turn of the main session.
    - The subscription test no longer counts the zero failure counters of the gateway's startup trace, such as `loadFailedCount=0.0`, as a plugin error; a counter above zero still fails it.
    - The browser tests sign in to the Control UI with the button **Connect** once the login gate asks for the token, and a failed sign-in reports the text of the gate.
    - The MCP test reads an answer of `mwaeckerlin/mcp-gitea` sent as a server-sent event once; before, it read the line of the event twice.

- 2026-12-01 **1.1.13**
    - Operators can sign in through an OIDC identity provider such as Authentik. Trusted-proxy mode supports allowed users, optional browser pairing and per-user scopes. Chat notes use the gateway password in this mode. Missing proxy or password settings and a conflicting gateway token stop startup with a diagnostic. The MCP gateway still requires token mode for its OpenClaw commands. The README example sends the path without sign-in to the alert relay, because the gateway opens its websocket on every path.
    - Model-discovery warnings omit usernames, passwords, queries and fragments from the configured LiteLLM and OpenAI addresses.
    - Subscription models have a sign-in link in the Control UI and failed-call chat notices. Invalid sign-in addresses produce a diagnostic naming the setting, reason and example without repeating the submitted address. Invalid rendered JSON identifies the affected setting or parser position without quoting configuration fragments.
    - Grafana and Alertmanager can deliver chat notes without a model call. Their separate relay forwards only the configured alert path, and the gateway checks its token. Alerts identifying a subscription model can include the sign-in link.
    - Webhooks can be configured individually alongside the existing internal hooks. A whole-section override still replaces their configuration.
    - Gitea and GitLab MCP addresses reach the agent's SSH sessions when configured, alongside the GitHub address.
    - Startup configuration omits the legacy agent heartbeat settings retired by the current OpenClaw release. A nonzero legacy interval stops startup with the setting name and migration guidance.
    - The browser test images include the library needed by the current Playwright driver.
    - A push supersedes an earlier run in the branch's shared concurrency group, including push, scheduled and bot-started runs. A workflow dispatched manually by a person uses its own group and remains active.
    - The regression journal records group results and source identities, resumes interrupted work and checks prerequisites against the identity measured before group admission.
    - Test stacks use checkout-specific project names, ownership labels and image references. OIDC tests derive their subnet and proxy address from the checkout and check for overlap before changing resources. Cleanup failures fail a previously successful run. Interrupted runners wait for their active foreground command and remove their private tags. Checks reject failed producers even when their output looks valid. Failed source observations produce no approval; an exclusive lock refuses a concurrent scheduler.
    - A green subscription test leaves four README screenshots in `build/screenshots/`: the subscription sign-in page and the failed-subscription notice, each at desktop and phone width, with a provenance record per screenshot.
    - Deployment checks retain the loopback default for the gateway port and cover every image published by the stack.
    - Deployment checks distinguish declared users from runtime measurements. The sandbox's SSH daemon retains its root startup and starts the agent's sessions as the unprivileged user.
    - The configuration reference follows the named configuration volume; it no longer lists the unsupported `OPENCLAW_CONFIG_DIR` setting.
    - The guide separates user tasks, installation, configuration and operation. It documents current model defaults, service credentials and the known OIDC integration limit.

- 2026-10-27 **1.1.12**
    - The sandbox passes `OPENCODE_SMALL_MODEL` to the agent's OpenCode, selecting a LiteLLM model for small tasks such as session titles

- 2026-10-27 **1.1.11**
    - Separate image, conversation-compaction and sub-agent models can be set with `OPENCLAW_IMAGE_MODEL`, `OPENCLAW_COMPACTION_MODEL` and `OPENCLAW_SUBAGENT_MODEL`. When unset, OpenClaw continues to use the primary model
    - The agent develops with OpenCode in its own sandbox, on its own checkout, with its tools and Docker service: OpenCode comes with `mwaeckerlin/sandbox-base` and reaches LiteLLM and Hindsight through the new service `openclaw-opencode-gateway`, which holds the keys; the sandbox takes `OPENCODE_GATEWAY_URL`, `OPENCODE_MODELS`, `HINDSIGHT_SHARED_BANK` and `HINDSIGHT_OWN_BANK`
    - The central OpenCode server remains available for work the user follows or takes over in a browser; the `opencode-delegation` skill selects the destination
    - `npm test` builds the images before it tests them, so it no longer depends on images left over from an earlier build

- 2026-10-22 **1.1.10**
    - `OPENCLAW_GATEWAY_BIND` takes effect: the image's startup command previously forced `lan` and overrode the variable; the default stays `lan`, also where `OPENCLAW_GATEWAY_JSON` replaces the gateway section without a `bind`
    - The sandbox the gateway connects to is set by `OPENCLAW_SANDBOX_SSH_HOST`, `OPENCLAW_SANDBOX_SSH_USER` and `OPENCLAW_SANDBOX_SSH_PORT` (defaults `openclaw-sandbox`, `somebody`, `22`); an invalid value of these or of `OPENCLAW_GATEWAY_BIND` stops gateway startup with the affected variable's name
    - README: every setting is an environment variable; `OVERWRITE_CONFIG=false` only keeps the file on the volume and is no way to configure the gateway

- 2026-10-19 **1.1.9**
    - `npm run test:hindsight` uses a real Hindsight requiring its tenant key. It checks that the gateway reaches both memory banks with Docker secret `openclaw_hindsight_api_key` and opens no bank session with a wrong key

- 2026-10-15 **1.1.8**
    - The device pairing from `OPENCLAW_DEVICE_PAIRING` reaches the gateway again: since OpenClaw 2026.10 the gateway reads the pairing file only through `openclaw doctor`, so the MCP gateway was refused with "device is not approved yet"; the gateway now imports a new pairing at its start, once

- 2026-10-15 **1.1.7**
    - The gateway starts again on the volume of an existing installation: OpenClaw refuses to start on the state an older release wrote, so the gateway now migrates that state once per OpenClaw release with `openclaw doctor --fix --non-interactive` before it starts, and the agents' conversations are kept
    - The sandbox starts again on a workspace volume whose `workspaces/skills` is a link to the image's skills: the skill installation deleted the image's skills through the link and stopped with "are the same file"; the link is now replaced by a real directory on the volume
    - The MCP gateway and GitHub skills reach both images again, each in a directory of its own; before, each image carried a single `SKILL.md` directly in `/app/skills` that the GitHub skill had written over the MCP gateway skill
    - README corrected: Docker mounts secrets under `/run/secrets`, the sandbox reads only the secret `openclaw_sandbox_ssh_public_key`, and `LITELLM_API_KEY` alone also enables LiteLLM; the new section "Upgrades" describes the state migration

- 2026-09-29 **1.1.6**
    - Failed OpenCode delegation now reports its cause: an unreachable server and a refused call (for example a server that requires a password) receive a specific message and exit code
    - A delegation no longer waits forever on a server that does not answer: it stops after `OPENCLAW_OPENCODE_TIMEOUT` seconds (default 7200) with a message
    - The sandbox gets its OpenCode client from the published `mwaeckerlin/opencode:sandbox` image, so it always matches the release of the central OpenCode server

- 2026-09-29 **1.1.5**
    - Development goes to OpenCode: the agent hands software development tasks to the central OpenCode server set in `OPENCLAW_OPENCODE_URL` and reports its result; the sandbox carries the OpenCode client

- 2026-09-28 **1.1.4**
    - The AI agent has no tool to ask for a credential any more (the `secrets` tool is denied), elevated mode is switched off explicitly, and the agent's skill tells it never to ask for or accept a token or a password; the README says at the top what this protects and which settings switch it off
    - A fresh installation starts again: the ownership bootstrap service gave the configuration volume to a user the gateway does not run as, so the gateway could not write its configuration; the service is gone, the image's own ownership applies
    - LiteLLM takes a scoped virtual key from `LITELLM_API_KEY`, and the Hindsight banks take their key from `OPENCLAW_HINDSIGHT_API_KEY`, both also as Docker secrets
    - The template's credential fields no longer store clear-text tokens: each keeps a `${VARIABLE}` placeholder that OpenClaw fills from the gateway's environment
    - Shared agent memory: `OPENCLAW_HINDSIGHT_SHARED_URL` and `OPENCLAW_HINDSIGHT_OWN_URL` connect the agent to a Hindsight bank shared by all agents and to one of its own
    - LiteLLM works without the master key: `LITELLM_BASE_URL` alone enables it, a proxy in front adds the real key; model discovery goes to the same address

- 2026-09-27 **1.1.3**
    - The image test also runs in the pipeline: it fetches the official OpenClaw image for its comparison where the build kept it only in its build cache

- 2026-09-26 **1.1.2**
    - The image is published for amd64 and arm64 under one tag, built and published automatically on every change and every week
    - The gateway now runs the current OpenClaw release: it builds on the official `openclaw/openclaw` image instead of a third-party copy that had stopped at the release of June 2026
    - The configuration follows the current OpenClaw schema
        - speech output settings, the inbound message delay and the audio transcription model moved to where OpenClaw expects them now; the existing variables keep working
        - the variables of settings OpenClaw retired are gone: the loop detection thresholds, `OPENCLAW_COMMANDS_OWNER_DISPLAY`, `OPENCLAW_CONTROL_UI_ALLOW_INSECURE_AUTH`, `OPENCLAW_CONTROL_UI_DISABLE_DEVICE_AUTH` and `OPENCLAW_TAILSCALE_RESET_ON_EXIT`
        - the BlueBubbles channel and its variables are gone, because OpenClaw removed it; iMessage runs through the iMessage channel (`OPENCLAW_IMESSAGE_*`)
        - WhatsApp message splitting and the Google Chat direct message policy are written where OpenClaw expects them now
        - no proxy is trusted by default any more: OpenClaw refused the MCP gateway and every other container connecting directly, because the former default trusted all docker networks as proxies; behind a reverse proxy its address is set in `OPENCLAW_TRUSTED_PROXIES_JSON`
        - a browser opening the Control UI for the first time now has to be approved once as a device (`openclaw devices approve`), because OpenClaw no longer allows switching that off
        - the section variables follow the configuration sections of OpenClaw: `OPENCLAW_CLI_JSON`, `OPENCLAW_AUDIO_JSON`, `OPENCLAW_MEDIA_JSON`, `OPENCLAW_WEB_JSON` and `OPENCLAW_CANVAS_HOST_JSON` are gone with their sections, new are among others `OPENCLAW_TTS_JSON`, `OPENCLAW_SECURITY_JSON` and `OPENCLAW_PROXY_JSON`
    - Every image build is tested against the OpenClaw release it ships: OpenClaw itself validates the configuration rendered for each group of settings, and the gateway has to start and answer its health check
    - README corrected: docker-in-docker runs rootless, the port 18790 no longer exists, test and publishing instructions added

- 2026-07-28 **1.1.1**
    - Docker-in-docker is now rootless: the sandbox's docker service runs the hardened mwaeckerlin/dockindock image instead of the foreign root-daemon docker:dind. The inner daemon runs as an unprivileged user, and its images persist on its actual data path
        - no host configuration is needed for this; neither an AppArmor profile nor a sysctl change is needed
        - inner images from the previous root daemon are not reused; they are pulled again on first use
    - The sandbox now builds on the shared base image mwaeckerlin/sandbox-base: the complete toolset, the hardened SSH configuration and the docker client are maintained and tested once for all agent sandboxes. The OpenClaw sandbox adds its skills and entrypoint
    - Feature and test registers added (FEATURES.md, TESTS.md) with an automatic guard, plus a stack wiring contract test (only mwaeckerlin images deployed, docker host/port wiring, privileges, skills, ownership bootstrap)

- 2026-07-18 **1.1.0**
    - Security hardening based on a static security review
        - Gateway port is now bound to `127.0.0.1` by default; new `OPENCLAW_GATEWAY_BIND_ADDRESS` and honored `OPENCLAW_GATEWAY_PORT` for overrides
        - Telegram now defaults to `pairing` DM policy and mention-required groups, consistent with all other channels
        - Default gateway log level changed from `debug` to `info`; configurable via `OPENCLAW_LOGGING_LEVEL`
        - Secrets and environment values are JSON-escaped when rendered into the configuration and can no longer break or inject into it, nor be evaluated as template syntax
        - Device pairing generator now enforces owner-only permissions on `.env`; setup instructions create `.env` with owner-only permissions
        - Image builds now always try to pull newer base images so upstream security patches reach every rebuild
    - Fixed duplicate LiteLLM provider block in the configuration template
    - Fixed sandbox `/etc/environment` accumulating duplicate entries across restarts
    - Added unit tests for the configuration renderer (`npm test`)
    - Documented security trade-offs (Control UI relaxations, ACPX approve-all, DinD without TLS, channel policies) and fixed the secret-mapping documentation example
