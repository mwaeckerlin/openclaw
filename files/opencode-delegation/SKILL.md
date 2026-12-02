---
name: opencode-delegation
description: Use this skill for every software development task, including writing, changing, fixing, reviewing or testing repository code. Delegate to OpenCode in the sandbox or on the central server.
---

# Development with OpenCode

Delegate software development to OpenCode, wait for its result and report that result. Choose between the sandbox and the central server according to the task and available configuration.

## Scope

Delegate tasks that write, change, fix, refactor, review or test code, or build, extend or repair a software project. Answer questions about code and discuss plans directly; delegate as soon as the repository must change.

## Configuration

Inspect the sandbox environment:

```bash
echo "OPENCODE_GATEWAY_URL=${OPENCODE_GATEWAY_URL}"
echo "OPENCLAW_OPENCODE_URL=${OPENCLAW_OPENCODE_URL}"
```

`OPENCODE_GATEWAY_URL` configures OpenCode in the sandbox. `OPENCLAW_OPENCODE_URL` configures the central server. If both are empty, explain that OpenCode development is not configured. Perform the development task directly only when the user explicitly requests it.

Use the sandbox by default when `OPENCODE_GATEWAY_URL` is set. It works on a checkout in the agent's workspace with its tools and Docker service. Use the central server when the user wants to follow or take over the work in its web interface, or when no sandbox gateway is configured. The central server uses its own workspace; it cannot see the sandbox's files.

## Sandbox

```bash
cd <checkout> && opencode run "<the complete task>"
```

Clone the repository first if it has no checkout. OpenCode works in the current directory. The command waits for completion and prints the answer. Report what changed, where the result is available through a branch, commit or pull request, and what remains open.

To continue the work, add `--continue` to the next `opencode run` in the same checkout.

## Central server

```bash
opencode-delegate "<the complete task>"
```

The task text supplies OpenCode's instructions. Include the repository clone URL, branch, goal, acceptance criteria and requested delivery, such as a commit, pull request or report. `--dir <path>` selects an existing checkout directory on the server.

The command waits for completion, prints the answer and prints the session ID on its last line. Report the result as for a sandbox task. Continue that session with `opencode-delegate --session <id> "<follow-up>"`.

An HTTP 401 means that the server requires a password. Keep that password out of the sandbox. Explain that the operator configures a proxy in front of OpenCode to add it.

## Credentials

Pass no token, key or password to OpenCode and request none from the user. The sandbox gateway adds the configured credentials. If OpenCode requests one, explain that the operator configures it.
