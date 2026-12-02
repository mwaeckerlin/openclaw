# Open tasks

Each task records its date, status and requester, newest first. Remove an entry when its implementation is complete, its feature is listed in [FEATURES.md](FEATURES.md), and its tests pass and are listed in [TESTS.md](TESTS.md).

## Maintainer orders

- 2026-12-02 · 1.1.14 pushed, 16 of 17 groups green; 1.1.15 types the chat message in Firefox key by key, pipeline pending · Marc, through mwaeckerlin: adapt to OpenClaw 2026.12.1 so the pipeline of `openclaw/openclaw:latest` is green again: wake mode of the webhook test, the tab in the Pages menu, the login gate in Firefox, the plugin diagnostic and the MCP answer as a server-sent event (F12–F15, F17); release 1.1.14 and 1.1.15.
- 2026-11-30 · open · follow-up to F18: preserve the MCP gateway's `openclaw` commands in trusted-proxy mode. OpenClaw refuses its gateway token in this mode, so the MCP gateway needs a supported authentication method (F4, F18).
- 2026-11-29 · built, npnp proof recorded, full `npm test` pending · Marc, through mwaeckerlin: provide optional sign-in through an OIDC identity provider, using `mwaeckerlin/reverse-proxy` with `OIDC_AUTH` and OpenClaw's trusted-proxy mode (F18).
- 2026-11-02 · open; image prerequisite recorded · Marc, through development/coder: package the `mcp-gitea` skill in the sandbox once `mwaeckerlin/mcp-gitea` is available on Docker Hub. Add its `FROM` and `COPY --from` beside the GitHub MCP skill in `Dockerfile.sandbox`, as in Hermes.
- 2026-11-02 · built, tests written, test execution pending · Marc, through development/coder: provide GitHub, GitLab and Gitea endpoints to the agent's SSH sessions through `MCP_GITHUB_URL`, `MCP_GITEA_URL` and `MCP_GITLAB_URL` (F17). Expose only the alert route to Grafana and Alertmanager through `openclaw-alert-relay` (F16). The mwaeckerlin session runs the tests; development/coder reviews and authorizes the commit.
- 2026-10-31 · built, tests written, test execution pending · Marc, through development/coder: show the LiteLLM subscription sign-in link in the Control UI and after a failed subscription model call; deliver Grafana and Alertmanager notes without a model call; configure webhooks individually alongside the internal hooks (F12–F15). The mwaeckerlin session runs the tests; development/coder reviews and authorizes the commit.
