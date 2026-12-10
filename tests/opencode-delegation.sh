#!/usr/bin/env bash
# OpenCode delegation contract: the agent's sandbox hands a development task to
# a central OpenCode server and gets the result back, headless.
#
#   - the sandbox image carries the OpenCode client and opencode-delegate
#   - `opencode-delegate` from a sandbox reaches an OpenCode server, the task
#     reaches OpenCode's model, and the answer comes back on stdout together
#     with the session id; a follow-up in the same session is answered too
#   - a server with the optional password refuses the sandbox, which holds no
#     password, with a clear message, while it answers a client that has it
#
# The OpenCode server runs from the sandbox image (the same OpenCode release);
# its model is the recording OpenAI-compatible endpoint of tests/openai-stub.cjs,
# which answers "pong". Tests the sandbox built from this checkout under the
# private tag of its stack, or the image given as the argument.
# Usage: tests/opencode-delegation.sh [<sandbox image>]

set -uo pipefail
cd "$(dirname "$0")/.."

source tests/stack.sh
stack_use openclaw-opencode-delegation
SOURCE="${1:-the sandbox of this checkout}"
# the tag of this run, built from this checkout or from the argument
IMAGE="${OPENCLAW_E2E_SANDBOX_IMAGE}"
NETWORK="${COMPOSE_PROJECT_NAME}-network"
STUB="${COMPOSE_PROJECT_NAME}-stub"
SERVER="${COMPOSE_PROJECT_NAME}-server"
LOCKED="${COMPOSE_PROJECT_NAME}-locked"
PASSWORD="opencode-test-password"
PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

stack_down || exit 1
stack_trap stack_cleanup

# OpenCode's model: the recording endpoint as an OpenAI-compatible provider
OPENCODE_CONFIG=$(printf '{"$schema":"https://opencode.ai/config.json","model":"stub/stub-model","small_model":"stub/stub-model","provider":{"stub":{"npm":"@ai-sdk/openai-compatible","name":"stub","options":{"baseURL":"http://%s:4000/v1","apiKey":"stub"},"models":{"stub-model":{"name":"stub-model"}}}}}' "${STUB}")

# serve: <name> <env…> — an OpenCode server on the test network; SERVER_ID is
# the container this run created, empty when it created none
serve() {
    local name="$1"
    shift
    SERVER_ID=""
    stack_container run -d "${STACK_LABELS[@]}" --name "${name}" --network "${NETWORK}" --entrypoint opencode \
        -e "OPENCODE_CONFIG_CONTENT=${OPENCODE_CONFIG}" "$@" \
        "${IMAGE}" serve --hostname 0.0.0.0 --port 4096 || return 1
    SERVER_ID="${STACK_CONTAINER}"
    for _ in $(seq 1 90); do
        docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" --entrypoint curl "${IMAGE}" -s -o /dev/null "http://${name}:4096/" && return 0
        sleep 2
    done
    return 1
}

# delegate: <server> <opencode-delegate arguments…> — one task from a sandbox
delegate() {
    local server="$1"
    shift
    docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" -e "OPENCLAW_OPENCODE_URL=http://${server}:4096" \
        --entrypoint opencode-delegate "${IMAGE}" "$@" 2>&1
}

echo "==> OpenCode delegation contract: ${SOURCE}"
stack_product openclaw-sandbox "$@" || exit 1

VERSION=$(docker run --rm "${STACK_LABELS[@]}" --network none --entrypoint opencode "${IMAGE}" --version 2>&1)
VERSION_STATUS=$?
if [[ ${VERSION_STATUS} -eq 0 && "${VERSION}" =~ ^[0-9]+\.[0-9]+ ]] \
    && docker run --rm "${STACK_LABELS[@]}" --network none --entrypoint sh "${IMAGE}" -c 'test -x /usr/local/bin/opencode-delegate' >/dev/null 2>&1; then
    _pass "sandbox_has_opencode_client"
    echo "        OpenCode in the sandbox: ${VERSION}"
else
    _fail "sandbox_has_opencode_client" "exit ${VERSION_STATUS}: ${VERSION}"
fi

stack_network "${NETWORK}" || exit 1
stack_container run -d "${STACK_LABELS[@]}" --name "${STUB}" --network "${NETWORK}" --entrypoint node "${IMAGE}" -e "$(cat tests/openai-stub.cjs)" || exit 1
STUB_ID="${STACK_CONTAINER}"

if serve "${SERVER}"; then
    ANSWER=$(delegate "${SERVER}" "Reply with exactly: pong")
    ANSWER_STATUS=$?
    SESSION=$(echo "${ANSWER}" | sed -n 's/^OpenCode session: //p')
    FOLLOW_UP=""
    FOLLOW_UP_STATUS=1
    if [[ -n "${SESSION}" ]]; then
        FOLLOW_UP=$(delegate "${SERVER}" --session "${SESSION}" "Reply again with exactly: pong")
        FOLLOW_UP_STATUS=$?
    fi
    # the log is read whole before it is searched: under pipefail, a grep
    # that stops at its first hit fails the docker logs that still writes
    STUB_LOG=$(docker logs "${STUB_ID}" 2>&1)
    STUB_LOG_STATUS=$?
    if [[ ${ANSWER_STATUS} -eq 0 && ${FOLLOW_UP_STATUS} -eq 0 ]] \
        && [[ "$(echo "${ANSWER}" | head -n 1)" == "pong" && -n "${SESSION}" && "${FOLLOW_UP}" == pong* \
        && ${STUB_LOG_STATUS} -eq 0 && "${STUB_LOG}" == *"Reply again with exactly: pong"* ]]; then
        _pass "task_delegated_and_answered"
    else
        _fail "task_delegated_and_answered" "answer (exit ${ANSWER_STATUS}): ${ANSWER}; follow-up (exit ${FOLLOW_UP_STATUS}): ${FOLLOW_UP}; stub log read with exit ${STUB_LOG_STATUS}; server log: $(stack_logs "${SERVER_ID}" 10)"
    fi
else
    _fail "task_delegated_and_answered" "OpenCode server did not start: $(stack_logs "${SERVER_ID}" 15)"
fi

if serve "${LOCKED}" -e "OPENCODE_SERVER_PASSWORD=${PASSWORD}"; then
    REFUSED=$(delegate "${LOCKED}" "Reply with exactly: pong")
    REFUSED_STATUS=$?
    OPEN_STATUS=$(docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" --entrypoint curl "${IMAGE}" -s -o /dev/null -w '%{http_code}' -u "opencode:${PASSWORD}" "http://${LOCKED}:4096/session")
    OPEN_EXIT=$?
    if [[ ${REFUSED_STATUS} -eq 5 && "${REFUSED}" == *"HTTP 401"* && "${REFUSED}" != *SyntaxError* && ${OPEN_EXIT} -eq 0 && "${OPEN_STATUS}" == "200" ]]; then
        _pass "password_server_refuses_sandbox"
    else
        _fail "password_server_refuses_sandbox" "sandbox without password: exit ${REFUSED_STATUS}, ${REFUSED}; client with password: HTTP ${OPEN_STATUS}, curl ended with ${OPEN_EXIT}"
    fi
else
    _fail "password_server_refuses_sandbox" "OpenCode server with password did not start: $(stack_logs "${SERVER_ID}" 15)"
fi

# an address nobody answers on: the command ends at once with its message
UNREACHABLE=$(docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" -e "OPENCLAW_OPENCODE_URL=http://nobody-here-$$:4096" \
    --entrypoint opencode-delegate "${IMAGE}" "Reply with exactly: pong" 2>&1)
UNREACHABLE_STATUS=$?
if [[ ${UNREACHABLE_STATUS} -eq 4 && "${UNREACHABLE}" == *"is not reachable"* && "${UNREACHABLE}" != *SyntaxError* ]]; then
    _pass "unreachable_server_reported"
else
    _fail "unreachable_server_reported" "exit ${UNREACHABLE_STATUS}: ${UNREACHABLE}"
fi

# a server that takes the connection and never answers: the wait ends after
# OPENCLAW_OPENCODE_TIMEOUT seconds with the message, and the agent goes on
STALLED="${COMPOSE_PROJECT_NAME}-stalled"
if ! stack_container run -d "${STACK_LABELS[@]}" --name "${STALLED}" --network "${NETWORK}" --entrypoint node "${IMAGE}" \
    -e 'require("http").createServer(() => {}).listen(4096)'; then
    _fail "stalled_server_ends_the_wait" "the server that never answers was not created"
else
    STALLED_ID="${STACK_CONTAINER}"
    sleep 2
    # the outer limit keeps a command without its own limit from blocking the
    # suite; a client it cut off stays for the final cleanup, by its stack label.
    # The wait is timed inside the container: the machine queue can pause this
    # script, never the container, so a clock here would count the pause
    STALL=$(timeout 60 docker run --rm "${STACK_LABELS[@]}" --name "${STALLED}-client" --network "${NETWORK}" -e "OPENCLAW_OPENCODE_URL=http://${STALLED}:4096" \
        -e OPENCLAW_OPENCODE_TIMEOUT=3 --entrypoint sh "${IMAGE}" \
        -c 'start=$(date +%s); opencode-delegate "Reply with exactly: pong"; status=$?; echo "waited $(( $(date +%s) - start ))s"; exit ${status}' 2>&1)
    STALL_STATUS=$?
    STALL_SECONDS=$(sed -n 's/^waited \([0-9][0-9]*\)s$/\1/p' <<< "${STALL}")
    stack_rm "${STALLED_ID}" || _fail "container_removed_in_the_run" "the server ${STALLED_ID} stays"
    if [[ ${STALL_STATUS} -eq 4 && "${STALL}" == *"did not answer within 3s"* && -n "${STALL_SECONDS}" && ${STALL_SECONDS} -lt 30 ]]; then
        _pass "stalled_server_ends_the_wait"
    else
        _fail "stalled_server_ends_the_wait" "exit ${STALL_STATUS} after ${STALL_SECONDS}s: ${STALL}"
    fi
fi

echo ""
echo "==> OpenCode delegation contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
