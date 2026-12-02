#!/usr/bin/env bash
# Hindsight bank contract: the gateway reaches both Hindsight banks with the
# key of the Docker secret openclaw_hindsight_api_key, as in the swarm.
#
#   - a real Hindsight that demands its tenant key serves the banks of
#     OPENCLAW_HINDSIGHT_SHARED_URL and OPENCLAW_HINDSIGHT_OWN_URL; the key
#     reaches the gateway only as the secret file, never in the environment
#     the container was started with
#   - Hindsight answers an MCP request without the key and with a wrong key
#     with 401, so a session it opens is one that carried the key
#   - in an agent turn through the gateway, Hindsight opens an MCP session for
#     each of the two banks and answers their tool list; OpenClaw offers the
#     model these tools behind its tool_search, so the model stub sees none
#     of their names
#   - with a wrong key in the secret, the agent turn still answers, and
#     Hindsight opens no session for the gateway
#
# The sessions run without the sandbox, which this test does not start; the
# MCP connect runs in the gateway process, the only one that holds the key.
#
# Tests the gateway built from this checkout under the private tag of its
# stack, or the image given as the argument.
# Usage: tests/hindsight-banks.sh [<image>]

set -uo pipefail
cd "$(dirname "$0")/.."

source tests/stack.sh
stack_use openclaw-hindsight-banks-test
SOURCE="${1:-the gateway of this checkout}"
# the tag of this run, built from this checkout or from the argument
IMAGE="${OPENCLAW_E2E_GATEWAY_IMAGE}"
HINDSIGHT_IMAGE="ghcr.io/vectorize-io/hindsight:latest"
PREFIX="${COMPOSE_PROJECT_NAME}"
NETWORK="${PREFIX}-network"
STUB="${PREFIX}-stub"
HINDSIGHT="${PREFIX}-hindsight"
TENANT_KEY="openclaw-hindsight-test-key"
PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

stack_down || exit 1
SECRETS_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "${SECRETS_DIR}"
    stack_cleanup
}
stack_trap cleanup

# wait_healthy: <container> — until the gateway answers /healthz or stops
wait_healthy() {
    for _ in $(seq 1 150); do
        if docker exec "$1" node -e "fetch('http://127.0.0.1:18789/healthz').then((r)=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" 2>/dev/null; then
            return 0
        fi
        if [[ "$(docker inspect --format '{{.State.Running}}' "$1" 2>/dev/null)" != "true" ]]; then
            return 1
        fi
        sleep 2
    done
    return 1
}

# start_gateway: <name> <key> — the gateway with the key as the secret file
# openclaw_hindsight_api_key and both banks; GATEWAY_ID is the container this
# run created, empty when it created none; prints nothing, fails when the
# container was not created or the gateway does not answer /healthz
start_gateway() {
    local name="$1" key="$2"
    GATEWAY_ID=""
    rm -rf "${SECRETS_DIR}/secrets"
    mkdir -p "${SECRETS_DIR}/secrets"
    printf '%s' "${key}" > "${SECRETS_DIR}/secrets/openclaw_hindsight_api_key"
    stack_container create "${STACK_LABELS[@]}" --name "${name}" --network "${NETWORK}" \
        -e OPENCLAW_GATEWAY_TOKEN=test-token \
        -e "OPENCLAW_SANDBOX_SSH_PRIVATE_KEY=-----BEGIN OPENSSH PRIVATE KEY-----\ntest\n-----END OPENSSH PRIVATE KEY-----" \
        -e OPENCLAW_AGENT_SANDBOX_MODE=off \
        -e "LITELLM_BASE_URL=http://${STUB}:4000" \
        -e OPENCLAW_PRIMARY_MODEL=litellm/stub-model \
        -e 'OPENCLAW_LITELLM_MODELS_JSON=[{"id":"stub-model","name":"stub-model"}]' \
        -e "OPENCLAW_HINDSIGHT_SHARED_URL=http://${HINDSIGHT}:8888/mcp/shared/" \
        -e "OPENCLAW_HINDSIGHT_OWN_URL=http://${HINDSIGHT}:8888/mcp/openclaw/" \
        "${IMAGE}" || return 1
    GATEWAY_ID="${STACK_CONTAINER}"
    docker cp "${SECRETS_DIR}/secrets" "${GATEWAY_ID}:/run/secrets" >/dev/null || return 1
    docker start "${GATEWAY_ID}" >/dev/null || return 1
    wait_healthy "${GATEWAY_ID}"
}

# agent_turn: <gateway> — one agent turn through the gateway; prints its output
# and ends with its status
agent_turn() {
    docker exec "$1" node openclaw.mjs agent --agent main --message "Reply with exactly: pong" --json 2>&1
}

# count_in_hindsight_log: <text> — how many lines of the Hindsight log carry
# it; fails when the log could not be read
count_in_hindsight_log() {
    local log
    log=$(docker logs "${HINDSIGHT_ID}" 2>&1) || return 1
    grep -cF "$1" <<< "${log}"
    [[ $? -le 1 ]]
}

# mcp_status: <key or empty> — the HTTP status Hindsight answers an MCP
# initialize on the shared bank with; fails when the probe did not run
mcp_status() {
    docker exec "${STUB_ID}" node -e '
        const headers = { "content-type": "application/json", accept: "application/json, text/event-stream" }
        if (process.argv[2]) headers.authorization = "Bearer " + process.argv[2]
        fetch(process.argv[1], { method: "POST", headers, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize",
            params: { protocolVersion: "2025-03-26", capabilities: {}, clientInfo: { name: "probe", version: "1" } } }) })
            .then((response) => console.log(response.status)).catch((error) => console.log(error.message))
    ' "http://${HINDSIGHT}:8888/mcp/shared/" "$1" 2>&1
}

SESSION_LINE="Created new transport with session ID"
TOOLS_LINE="Processing request of type ListToolsRequest"

echo "==> Hindsight bank contract: ${SOURCE}"

if [[ $# -gt 0 ]] && ! docker image inspect "$1" >/dev/null 2>&1; then
    _fail "image_present" "$1 is not built — run npm run build first"
else
    stack_product openclaw-gateway "$@" || exit 1
    stack_network "${NETWORK}" || exit 1
    stack_container run -d "${STACK_LABELS[@]}" --name "${STUB}" --network "${NETWORK}" --entrypoint node "${IMAGE}" -e "$(cat tests/openai-stub.cjs)" || exit 1
    STUB_ID="${STACK_CONTAINER}"
    # the mock LLM of Hindsight derives facts from the stored text, no LLM key
    # needed; the tenant extension refuses every request without the key
    stack_container run -d "${STACK_LABELS[@]}" --name "${HINDSIGHT}" --network "${NETWORK}" \
        -e HINDSIGHT_API_HOST=0.0.0.0 -e HINDSIGHT_API_PORT=8888 \
        -e HINDSIGHT_API_LLM_PROVIDER=mock -e HINDSIGHT_API_LLM_MODEL=mock-model \
        -e HINDSIGHT_API_TENANT_EXTENSION=hindsight_api.extensions.builtin.tenant:ApiKeyTenantExtension \
        -e "HINDSIGHT_API_TENANT_API_KEY=${TENANT_KEY}" \
        -e HINDSIGHT_API_WORKER_ID=hindsight \
        "${HINDSIGHT_IMAGE}" || exit 1
    HINDSIGHT_ID="${STACK_CONTAINER}"
    HINDSIGHT_UP=""
    for _ in $(seq 1 120); do
        if docker exec "${HINDSIGHT_ID}" python3 -c "import urllib.request; urllib.request.urlopen('http://localhost:8888/health', timeout=5)" >/dev/null 2>&1; then
            HINDSIGHT_UP=yes
            break
        fi
        sleep 3
    done
    if [[ -z "${HINDSIGHT_UP}" ]]; then
        _fail "hindsight_starts" "$(stack_logs "${HINDSIGHT_ID}" 30)"
    else
        # the tenant check of Hindsight is on: no key and a wrong key are refused
        WITHOUT_KEY=$(mcp_status "")
        WITHOUT_KEY_STATUS=$?
        WRONG_KEY=$(mcp_status "not-the-tenant-key")
        WRONG_KEY_STATUS=$?
        if [[ ${WITHOUT_KEY_STATUS} -eq 0 && ${WRONG_KEY_STATUS} -eq 0 && "${WITHOUT_KEY}" == 401 && "${WRONG_KEY}" == 401 ]]; then
            _pass "hindsight_refuses_without_the_key"
        else
            _fail "hindsight_refuses_without_the_key" "without key: ${WITHOUT_KEY} (exit ${WITHOUT_KEY_STATUS}), wrong key: ${WRONG_KEY} (exit ${WRONG_KEY_STATUS})"
        fi

        # the key of the secret: Hindsight opens a session for each bank and
        # answers its tool list
        GATEWAY="${PREFIX}-gateway"
        if ! SESSIONS_BEFORE=$(count_in_hindsight_log "${SESSION_LINE}") || ! TOOL_LISTS_BEFORE=$(count_in_hindsight_log "${TOOLS_LINE}"); then
            _fail "banks_connect_with_the_secret_key" "the log of Hindsight could not be read before the turn"
        elif start_gateway "${GATEWAY}" "${TENANT_KEY}"; then
            TURN=$(agent_turn "${GATEWAY_ID}")
            TURN_STATUS=$?
            if ! SESSIONS_AFTER=$(count_in_hindsight_log "${SESSION_LINE}") || ! TOOL_LISTS_AFTER=$(count_in_hindsight_log "${TOOLS_LINE}"); then
                _fail "banks_connect_with_the_secret_key" "the log of Hindsight could not be read after the turn; turn (exit ${TURN_STATUS}): $(tail -n 5 <<<"${TURN}")"
            else
                SESSIONS=$((SESSIONS_AFTER - SESSIONS_BEFORE))
                TOOL_LISTS=$((TOOL_LISTS_AFTER - TOOL_LISTS_BEFORE))
                if [[ ${TURN_STATUS} -eq 0 && "${TURN}" == *pong* && ${SESSIONS} -ge 2 && ${TOOL_LISTS} -ge 2 ]]; then
                    _pass "banks_connect_with_the_secret_key"
                else
                    _fail "banks_connect_with_the_secret_key" "${SESSIONS} sessions, ${TOOL_LISTS} tool lists; turn (exit ${TURN_STATUS}): $(tail -n 5 <<<"${TURN}"); hindsight log: $(stack_logs "${HINDSIGHT_ID}" 15)"
                fi
            fi
            # the key stays out of the configuration on the volume
            STORED=$(docker exec "${GATEWAY_ID}" cat /home/node/.openclaw/openclaw.json 2>&1)
            STORED_STATUS=$?
            if [[ ${STORED_STATUS} -eq 0 && "${STORED}" != *"${TENANT_KEY}"* && "${STORED}" == *'Bearer ${OPENCLAW_HINDSIGHT_API_KEY}'* ]]; then
                _pass "no_hindsight_key_in_stored_config"
            elif [[ ${STORED_STATUS} -ne 0 ]]; then
                _fail "no_hindsight_key_in_stored_config" "openclaw.json could not be read (exit ${STORED_STATUS}): $(tail -n 3 <<< "${STORED}")"
            else
                _fail "no_hindsight_key_in_stored_config" "openclaw.json holds the key or lacks its placeholder"
            fi
            stack_rm "${GATEWAY_ID}" || _fail "container_removed_in_the_run" "the gateway ${GATEWAY_ID} stays"
        else
            _fail "banks_connect_with_the_secret_key" "the gateway did not start: $(stack_logs "${GATEWAY_ID}" 30)"
        fi

        # a wrong key: the agent turn still answers, and Hindsight opens no
        # session for the gateway
        WRONG="${PREFIX}-wrong-key"
        if ! SESSIONS_BEFORE=$(count_in_hindsight_log "${SESSION_LINE}"); then
            _fail "wrong_key_refused" "the log of Hindsight could not be read before the turn"
        elif start_gateway "${WRONG}" "not-the-tenant-key"; then
            TURN=$(agent_turn "${GATEWAY_ID}")
            TURN_STATUS=$?
            if ! SESSIONS_AFTER=$(count_in_hindsight_log "${SESSION_LINE}"); then
                _fail "wrong_key_refused" "the log of Hindsight could not be read after the turn; turn (exit ${TURN_STATUS}): $(tail -n 5 <<<"${TURN}")"
            elif [[ ${TURN_STATUS} -eq 0 && "${TURN}" == *pong* && $((SESSIONS_AFTER - SESSIONS_BEFORE)) -eq 0 ]]; then
                _pass "wrong_key_refused"
            else
                _fail "wrong_key_refused" "$((SESSIONS_AFTER - SESSIONS_BEFORE)) sessions; turn (exit ${TURN_STATUS}): $(tail -n 5 <<<"${TURN}"); hindsight log: $(stack_logs "${HINDSIGHT_ID}" 15)"
            fi
        else
            _fail "wrong_key_refused" "the gateway did not start: $(stack_logs "${GATEWAY_ID}" 30)"
        fi
    fi
fi

echo ""
echo "==> Hindsight bank contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
