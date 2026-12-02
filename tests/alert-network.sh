#!/usr/bin/env bash
# Alert network contract: Grafana and Alertmanager, which join the network
# gateway-grafana of docker-compose.yml, reach the alert route and nothing
# else of the gateway.
#
#   - the relay openclaw-alert-relay stands in that network alone
#   - from a container in that network alone (tests/alert-network-probe.mjs),
#     every TCP port of every container there is tried: only port 8080 of the
#     relay takes a connection, and the name openclaw-gateway resolves to
#     nothing
#   - through the relay, without a token, the root, the Control UI, the page
#     of the plugin, the webhooks, the OpenAI API, the tool API and the canvas
#     of the gateway answer 404, and no websocket opens
#   - POST /alerts reaches the gateway: 401 without the token, the note in the
#     chat with it, 413 for a body above 1 MiB
#
# Starts gateway and relay of docker-compose.yml with tests/stack-override.yml
# under the compose project of the checkout with test values, and removes
# everything again. The images derive from the ones built from this checkout
# under the private tags of the stack.
# Usage: tests/alert-network.sh

set -uo pipefail
cd "$(dirname "$0")/.."

source tests/stack.sh
stack_use openclaw-alert-network-test
PROJECT="${COMPOSE_PROJECT_NAME}"
WORK="$(mktemp -d)"
ENV_FILE="${WORK}/stack.env"
export ALERT_TOKEN="alert-network-test-alert-token"
COMPOSE=(docker compose --profile probe --env-file "${ENV_FILE}" -f docker-compose.yml -f tests/stack-override.yml)
# the images the services of the stack were built as
STACK_DOWN_ARGS=(--rmi local)
PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

compose() { "${COMPOSE[@]}" "$@"; }

cleanup() {
    stack_cleanup
    local status=$?
    rm -rf "${WORK}"
    return "${status}"
}

{
    echo "OPENCLAW_GATEWAY_TOKEN=alert-network-test-gateway-token"
    echo "OPENCLAW_ALERT_TOKEN=${ALERT_TOKEN}"
    echo 'OPENCLAW_SANDBOX_SSH_PRIVATE_KEY=-----BEGIN OPENSSH PRIVATE KEY-----\ntest\n-----END OPENSSH PRIVATE KEY-----'
    # no sandbox in this stack: the gateway alone, as the alerts reach it
    echo "OPENCLAW_AGENT_SANDBOX_MODE=off"
} > "${ENV_FILE}"

# every compose call reads the env file, so the stack is removed once it exists
stack_down || { rm -rf "${WORK}"; exit 1; }
stack_trap cleanup

echo "==> Alert network contract: only the alert route on gateway-grafana"

stack_private_build openclaw-gateway openclaw-alert-relay || exit 1
compose build --quiet openclaw-gateway openclaw-alert-relay alert-network-probe || exit 1
compose up -d --no-build --no-deps openclaw-gateway openclaw-alert-relay >/dev/null || exit 1
GATEWAY="$(compose ps -q openclaw-gateway)"
HEALTHY=""
for _ in $(seq 1 150); do
    case "$(docker inspect --format '{{.State.Health.Status}}' "${GATEWAY}" 2>/dev/null)" in
        healthy) HEALTHY=yes; break ;;
        unhealthy) break ;;
    esac
    sleep 2
done
if [[ -n "${HEALTHY}" && -n "$(compose ps -q --status running openclaw-alert-relay)" ]]; then
    _pass "stack_starts"
else
    _fail "stack_starts" "$(compose logs --tail 30 2>&1)"
fi

NETWORK="${PROJECT}_gateway-grafana"
MEMBERS=$(docker network inspect --format '{{range .Containers}}{{.Name}} {{end}}' "${NETWORK}" 2>&1)
MEMBERS_STATUS=$?
if [[ ${MEMBERS_STATUS} -eq 0 && "${MEMBERS}" == "${PROJECT}-openclaw-alert-relay-1 " ]]; then
    _pass "relay_alone_in_the_network"
else
    _fail "relay_alone_in_the_network" "in ${NETWORK} (exit ${MEMBERS_STATUS}): ${MEMBERS}"
fi

# the contracts of tests/alert-network-probe.mjs, each of which it prints once
PROBE_CONTRACTS=(only_the_relay_answers gateway_name_unknown other_addresses_answer_404 no_websocket
    alert_without_token_refused_by_the_gateway alert_with_token_reaches_the_chat body_above_the_limit_refused)
# name=address of every container in the network, for the probe
read -r -a HOSTS <<< "$(docker network inspect --format '{{range .Containers}}{{.Name}}={{.IPv4Address}} {{end}}' "${NETWORK}" 2>/dev/null)"
HOSTS=("${HOSTS[@]/#"${PROJECT}-"/}")
HOSTS=("${HOSTS[@]/-1=/=}")
PROBE=$(compose run --rm -T --no-deps -e ALERT_TOKEN alert-network-probe "${HOSTS[@]}" < tests/alert-network-probe.mjs 2>&1)
PROBE_STATUS=$?
echo "  measured from ${NETWORK}: $(grep '^MEASURED ' <<< "${PROBE}" | cut -c 10-)"
# a contract counts only from a probe that ended with 0 and printed every
# contract exactly once; a PASS before an error of the probe is no result
if [[ ${PROBE_STATUS} -ne 0 ]]; then
    _fail "probe_runs" "the probe ended with ${PROBE_STATUS}: $(grep -v '^MEASURED ' <<< "${PROBE}" | tail -n 10)"
fi
for contract in "${PROBE_CONTRACTS[@]}"; do
    RESULTS=$(grep -E "^(PASS|FAIL) ${contract}(:| |$)" <<< "${PROBE}")
    COUNT=$(grep -c . <<< "${RESULTS}")
    if [[ ${COUNT} -ne 1 ]]; then
        _fail "${contract}" "the probe printed ${COUNT} results for it"
    elif [[ ${PROBE_STATUS} -ne 0 ]]; then
        _fail "${contract}" "the probe ended with ${PROBE_STATUS} after: ${RESULTS}"
    elif [[ "${RESULTS}" == PASS* ]]; then
        _pass "${contract}"
    else
        _fail "${contract}" "${RESULTS#FAIL "${contract}": }"
    fi
done
UNKNOWN=$(grep -E '^(PASS|FAIL) ' <<< "${PROBE}" | grep -v -E "^(PASS|FAIL) ($(IFS='|'; echo "${PROBE_CONTRACTS[*]}"))(:| |$)")
if [[ -n "${UNKNOWN}" ]]; then
    _fail "probe_runs" "the probe printed contracts this runner does not know: ${UNKNOWN}"
fi

# the alert of the probe stands in the chat of the main session
HISTORY=$(docker exec -e OPENCLAW_GATEWAY_TOKEN=alert-network-test-gateway-token "${GATEWAY}" node openclaw.mjs gateway call chat.history \
    --params '{"sessionKey":"agent:main:main"}' --url ws://127.0.0.1:18789 --token alert-network-test-gateway-token --json 2>&1)
HISTORY_STATUS=$?
if [[ ${HISTORY_STATUS} -eq 0 ]] && grep -qF "probe from the network gateway-grafana" <<< "${HISTORY}"; then
    _pass "alert_note_in_the_chat"
else
    _fail "alert_note_in_the_chat" "exit ${HISTORY_STATUS}: $(tail -n 20 <<< "${HISTORY}")"
fi

echo ""
echo "==> Alert network contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    compose logs --tail 40 2>&1
    exit 1
fi
