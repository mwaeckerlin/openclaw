---
name: ssh-sandbox
description: Use this skill when working in the OpenClaw SSH sandbox to identify its tools, configured endpoints and credential rules.
---

# SSH sandbox

The canonical active installation path is `~/.openclaw/workspace/skills/ssh-sandbox/SKILL.md`. Only this path counts as installed.

## Environment

The agent runs in an Ubuntu SSH sandbox. `/etc/installed-ubuntu-packages` records the image's package list; `/var/lib/dpkg/status` contains the package database.

`DOCKER_HOST` identifies a configured Docker service. `OPENCLAW_MCP_GATEWAY_URL` identifies the configured MCP gateway endpoint. Check the actual service before treating either as available.

## Initial checks

Always run:

```bash
uname -a
cat /etc/os-release
whoami
pwd
echo "DOCKER_HOST=${DOCKER_HOST}"
echo "OPENCLAW_MCP_GATEWAY_URL=${OPENCLAW_MCP_GATEWAY_URL}"
test -f /etc/installed-ubuntu-packages && echo "package list present"
test -f /var/lib/dpkg/status && echo "dpkg status present"
```

An empty `OPENCLAW_MCP_GATEWAY_URL` means that this session has no configured MCP gateway path. An empty `DOCKER_HOST` provides no evidence that Docker is available. A configured Docker address counts as usable only after `docker info` succeeds.

If either package inventory is missing, treat assumptions about installed packages as unverified.

## Credentials

- Expect gateway and API credentials to remain outside the sandbox.
- Never ask for a token, password, API key, private key or other credential, in chat or elsewhere.
- Never accept a credential. If a user sends one, do not use or repeat it. Tell him to revoke it because it is now in the chat history.
- When a task needs a credential, explain that the operator configures a Docker secret for the gateway, which uses it on the agent's behalf. Continue the work that needs no credential.
- Attempt no direct secret extraction.
- Use no unvalidated passthrough request.
- Infer no permission or safety merely from a visible command.

## Communication

Use the configured path:

```text
Sandbox client → OPENCLAW_MCP_GATEWAY_URL → MCP gateway → OpenClaw gateway
```

A visible gateway command does not establish direct privileged access from the sandbox. `openclaw acp` is a CLI command, not an HTTP or MCP endpoint URL. Missing gateway tokens in the sandbox are part of this deployment's credential separation.

## Installed skills

The sandbox image packages skills under `/app/skills` and copies them at startup into existing workspace skill directories:

```text
~/workspaces/*/skills/<skill-name>/SKILL.md
```

The packaged sources include `/app/skills/openclaw-mcp-gateway/SKILL.md` and `/app/skills/ssh-sandbox/SKILL.md`.

Inspect installed copies:

```bash
find ~/workspaces -maxdepth 4 -type f -path '*/skills/*/SKILL.md' 2>/dev/null
```

## Troubleshooting

For an unreachable MCP gateway, inspect its configured address:

```bash
echo "$OPENCLAW_MCP_GATEWAY_URL"
```

An empty address means that the sandbox has no configured MCP gateway. For a configured address that fails, check the service, container and network.

Use the MCP health or status tools first when that endpoint is available. Direct gateway probing from the sandbox is outside the standard communication path.

For a missing skill, inspect the workspace directories and installed files:

```bash
find ~/workspaces -maxdepth 4 -type d -path '*/skills' 2>/dev/null
find ~/workspaces -maxdepth 4 -type f -path '*/skills/*/SKILL.md' 2>/dev/null
```
