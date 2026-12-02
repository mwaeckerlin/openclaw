#!/usr/bin/env bash
# MCP server contract: the agent reaches a real Gitea from its SSH session in
# the sandbox through the MCP server at MCP_GITEA_URL, and the token stays in
# that server.
#
#   - an SSH session of the agent's user, logged in as the gateway logs in,
#     carries MCP_GITEA_URL
#   - in that session, an MCP call of the tool gitea_users_rest to
#     $MCP_GITEA_URL answers the Gitea user the token belongs to
#   - the token of Gitea stands nowhere in the sandbox: not in its
#     environment, not in the session, not in a file
#
# The stack tests/mcp-servers.yml runs a real Gitea, mwaeckerlin/mcp-gitea
# (built in its own project) and the sandbox built from this checkout under
# the private tag of the stack.
# Usage: tests/mcp-servers.sh

set -uo pipefail
cd "$(dirname "$0")"

source ./stack.sh
stack_use openclaw-mcp-servers-test
COMPOSE=(docker compose -f mcp-servers.yml)
# the images the services of the stack were built as
STACK_DOWN_ARGS=(--rmi local)
PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

stack_down || exit 1
WORK="$(mktemp -d)"
cleanup() {
    rm -rf "${WORK}"
    stack_cleanup
}
stack_trap cleanup

ssh-keygen -q -t ed25519 -N "" -C mcp-servers-test -f "${WORK}/key"
OPENCLAW_MCP_TEST_PUBLIC_KEY="$(cat "${WORK}/key.pub")"
export OPENCLAW_MCP_TEST_PUBLIC_KEY

echo "==> MCP server contract: Gitea from the sandbox"
stack_private_build openclaw-sandbox || exit 1
"${COMPOSE[@]}" build --quiet || exit 1
if ! "${COMPOSE[@]}" up -d --wait --wait-timeout 300 mcp-gitea openclaw-sandbox > "${WORK}/up.log" 2>&1; then
    _fail "stack_starts" "$(cat "${WORK}/up.log") $("${COMPOSE[@]}" logs --tail 30 2>&1)"
    exit 1
fi
SANDBOX=$("${COMPOSE[@]}" ps -q openclaw-sandbox)
if [[ -n "${SANDBOX}" && -n "$("${COMPOSE[@]}" ps -q --status running mcp-gitea)" ]]; then
    _pass "stack_starts"
else
    _fail "stack_starts" "$(cat "${WORK}/up.log") $("${COMPOSE[@]}" logs --tail 30 2>&1)"
fi

# as_agent: <command> — the command in an SSH session of the agent's user,
# logged in with the key of this test as the gateway logs in; sshd logs no
# line when it listens, so the login is tried again for at most thirty
# seconds, enough for a loaded machine
docker exec -i "${SANDBOX}" sh -c 'cat > /root/agent-key && chmod 600 /root/agent-key' < "${WORK}/key"
as_agent() {
    for _ in $(seq 1 30); do
        docker exec "${SANDBOX}" ssh -i /root/agent-key -o BatchMode=yes -o StrictHostKeyChecking=no \
            -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR somebody@127.0.0.1 "$1" && return 0
        [[ $? -ne 255 ]] && return 1
        sleep 1
    done
    return 1
}

SESSION=$(as_agent 'echo "MCP_GITEA_URL=${MCP_GITEA_URL}"' 2>&1)
if grep -qx 'MCP_GITEA_URL=http://mcp-gitea:4000' <<< "${SESSION}"; then
    _pass "session_has_the_gitea_server"
else
    _fail "session_has_the_gitea_server" "${SESSION}"
fi

# the MCP request a client of the agent sends: JSON-RPC over HTTP, the answer
# as JSON or as a server-sent event; the line of an event is taken once
CALL='{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"gitea_users_rest","arguments":{"operationId":"userGetCurrent","parameters":{}}}}'
LOGIN=$(as_agent "curl -sS --max-time 60 -X POST \"\${MCP_GITEA_URL}/\" -H 'content-type: application/json' \
    -H 'accept: application/json, text/event-stream' -d '${CALL}' | sed -n -e 's/^data: //p' -e t -e '/^{/p' \
    | jq -r '.result.content[0].text' | jq -r '.data.login'" 2>&1)
if [[ "${LOGIN}" == "agent" ]]; then
    _pass "gitea_reached_through_mcp_gitea_url"
else
    _fail "gitea_reached_through_mcp_gitea_url" "answer: ${LOGIN}; mcp-gitea: $("${COMPOSE[@]}" logs --tail 20 mcp-gitea 2>&1)"
fi

# the token is absent only where the sandbox was read: its environment, the
# session and its files, judged by stack_search_verdict, where a file that
# vanished during the search is no failure and every other error is
TOKEN=$("${COMPOSE[@]}" run --rm --no-deps --entrypoint cat gitea-setup /etc/gitea/gitea_token 2> /dev/null)
TOKEN_STATUS=$?
TOKEN="${TOKEN//$'\n'/}"
SANDBOX_ENV=$(docker exec "${SANDBOX}" env 2>&1)
SANDBOX_ENV_STATUS=$?
SESSION_ENV=$(as_agent env 2>&1)
SESSION_ENV_STATUS=$?
TOKEN_FILES=""
TOKEN_FILES_STATUS=2
if [[ -n "${TOKEN}" ]]; then
    TOKEN_FILES=$(docker exec "${SANDBOX}" grep -rlF "${TOKEN}" /run /etc /home /tmp /root 2>&1)
    TOKEN_FILES_STATUS=$?
fi
TOKEN_SEARCH=$(stack_search_verdict "${TOKEN_FILES_STATUS}" "${TOKEN_FILES}")
if [[ ${TOKEN_STATUS} -ne 0 || -z "${TOKEN}" ]]; then
    _fail "no_gitea_token_in_sandbox" "the token of the stack could not be read (exit ${TOKEN_STATUS})"
elif [[ ${SANDBOX_ENV_STATUS} -ne 0 || ${SESSION_ENV_STATUS} -ne 0 ]]; then
    _fail "no_gitea_token_in_sandbox" "the environment (exit ${SANDBOX_ENV_STATUS}) or the session (exit ${SESSION_ENV_STATUS}) of the sandbox could not be read"
elif grep -qF "${TOKEN}" <<< "${SANDBOX_ENV}${SESSION_ENV}"; then
    _fail "no_gitea_token_in_sandbox" "the token stands in the environment or the session of the sandbox"
elif [[ "${TOKEN_SEARCH}" == found ]]; then
    _fail "no_gitea_token_in_sandbox" "the token stands in a file of the sandbox: $(grep '^/' <<< "${TOKEN_FILES}" | tr '\n' ' ')"
elif [[ "${TOKEN_SEARCH}" != absent ]]; then
    _fail "no_gitea_token_in_sandbox" "the files of the sandbox could not be searched (exit ${TOKEN_FILES_STATUS}): $(tail -n 3 <<< "${TOKEN_FILES}")"
else
    _pass "no_gitea_token_in_sandbox"
fi

echo ""
echo "==> MCP server contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    "${COMPOSE[@]}" logs --tail 30 2>&1
    exit 1
fi
