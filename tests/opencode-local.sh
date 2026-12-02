#!/usr/bin/env bash
# Local OpenCode contract: OpenCode works in the agent's own sandbox, on its
# checkout, and reaches the model through the gateway that holds the key.
#
#   - the entrypoint hands OPENCODE_GATEWAY_URL, OPENCODE_MODELS, OPENCODE_SMALL_MODEL and the two
#     memory banks to the SSH sessions of the agent (/etc/environment), and
#     nothing that is a key
#   - in such a session, `opencode run` in a checkout gets the answer of the
#     model, and the model endpoint sees the key the gateway added, while the
#     sandbox sent only the placeholder
#   - the configuration names both memory banks through the gateway
#   - the sandbox holds the key nowhere: not in its environment, not in its
#     configuration, not in a file
#
# The model is the recording OpenAI-compatible endpoint of tests/openai-stub.cjs,
# which answers "pong". The stack derives from the sandbox built from this
# checkout under the private tag of the stack.
# Usage: tests/opencode-local.sh

set -uo pipefail
cd "$(dirname "$0")"

source ./stack.sh
stack_use openclaw-opencode-local
export OPENCLAW_OPENCODE_LOCAL_KEY="openclaw-opencode-local-key-of-the-test-stack"
COMPOSE=(docker compose -f opencode-local.yml)
# the images the services of the stack were built as
STACK_DOWN_ARGS=(--rmi local)
PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

stack_down || exit 1
stack_trap stack_cleanup

# as_agent <command>: a shell of the agent's user with the variables an SSH
# session gets from /etc/environment
as_agent() {
    docker exec -u somebody "${SANDBOX}" bash -c "set -a; . /etc/environment; set +a; cd; $1"
}

echo "==> Local OpenCode contract"
stack_private_build openclaw-sandbox || exit 1
"${COMPOSE[@]}" build --quiet || exit 1
"${COMPOSE[@]}" up -d || exit 1
SANDBOX=$("${COMPOSE[@]}" ps -q openclaw-sandbox)

SESSION_ENV=""
SESSION_ENV_STATUS=1
for _ in $(seq 1 30); do
    SESSION_ENV=$(docker exec "${SANDBOX}" cat /etc/environment 2> /dev/null)
    SESSION_ENV_STATUS=$?
    grep -q '^HINDSIGHT_OWN_BANK=' <<< "${SESSION_ENV}" && break
    sleep 1
done
if [[ ${SESSION_ENV_STATUS} -eq 0 ]] && grep -qx 'OPENCODE_GATEWAY_URL=http://openclaw-opencode-gateway:8080' <<< "${SESSION_ENV}" \
    && grep -qx 'OPENCODE_MODELS=stub-model' <<< "${SESSION_ENV}" \
    && grep -qx 'OPENCODE_SMALL_MODEL=stub-small' <<< "${SESSION_ENV}" \
    && grep -qx 'HINDSIGHT_SHARED_BANK=shared' <<< "${SESSION_ENV}" \
    && grep -qx 'HINDSIGHT_OWN_BANK=openclaw' <<< "${SESSION_ENV}"; then
    _pass "gateway_and_models_reach_the_agent"
else
    _fail "gateway_and_models_reach_the_agent" "${SESSION_ENV}; sandbox log: $(docker logs --tail 15 "${SANDBOX}" 2>&1)"
fi

CONFIG=$(as_agent 'opencode --print-config' 2>&1)
CONFIG_STATUS=$?
if [[ ${CONFIG_STATUS} -eq 0 && "$(jq -r '.mcp["hindsight-shared"].url, .mcp["hindsight-own"].url' <<< "${CONFIG}" 2> /dev/null | paste -sd ' ')" \
    == "http://openclaw-opencode-gateway:8080/mcp/shared/ http://openclaw-opencode-gateway:8080/mcp/openclaw/" ]]; then
    _pass "memory_banks_through_the_gateway"
else
    _fail "memory_banks_through_the_gateway" "exit ${CONFIG_STATUS}: ${CONFIG}"
fi

# the session works on a checkout of its own, as the agent does
ANSWER=$(as_agent 'mkdir -p checkout && cd checkout && git init -q && opencode run "Reply with exactly: pong"' 2>&1)
ANSWER_STATUS=$?
STUB_LOG=$("${COMPOSE[@]}" logs --no-log-prefix stub 2>&1)
STUB_LOG_STATUS=$?
if [[ ${ANSWER_STATUS} -eq 0 && ${STUB_LOG_STATUS} -eq 0 ]] && grep -q 'pong' <<< "${ANSWER}" \
    && grep -q "authorization=Bearer ${OPENCLAW_OPENCODE_LOCAL_KEY}" <<< "${STUB_LOG}" \
    && ! grep -q 'the-gateway-replaces-this' <<< "${STUB_LOG}"; then
    _pass "local_task_answered_through_the_gateway"
else
    _fail "local_task_answered_through_the_gateway" "answer (exit ${ANSWER_STATUS}): $(tail -n 10 <<< "${ANSWER}"); model log (exit ${STUB_LOG_STATUS}) saw: $(grep REQUEST <<< "${STUB_LOG}" | tail -n 3)"
fi

# the key is absent only where the sandbox was read: its environment, the
# configuration and the session environment above, and its files, judged by
# stack_search_verdict, where a file that vanished during the search is no
# failure and every other error is
SANDBOX_ENV=$(docker exec "${SANDBOX}" env 2>&1)
SANDBOX_ENV_STATUS=$?
KEY_FILES=$(docker exec "${SANDBOX}" grep -rlF "${OPENCLAW_OPENCODE_LOCAL_KEY}" /run /etc /home /tmp 2>&1)
KEY_FILES_STATUS=$?
KEY_SEARCH=$(stack_search_verdict "${KEY_FILES_STATUS}" "${KEY_FILES}")
if [[ ${SANDBOX_ENV_STATUS} -ne 0 ]]; then
    _fail "no_key_in_sandbox" "the environment of the sandbox could not be read (exit ${SANDBOX_ENV_STATUS}): $(tail -n 3 <<< "${SANDBOX_ENV}")"
elif [[ ${CONFIG_STATUS} -ne 0 || ${SESSION_ENV_STATUS} -ne 0 ]]; then
    _fail "no_key_in_sandbox" "the configuration (exit ${CONFIG_STATUS}) or the session environment (exit ${SESSION_ENV_STATUS}) could not be read"
elif grep -qF "${OPENCLAW_OPENCODE_LOCAL_KEY}" <<< "${SANDBOX_ENV}"; then
    _fail "no_key_in_sandbox" "the key stands in the environment"
elif grep -qF "${OPENCLAW_OPENCODE_LOCAL_KEY}" <<< "${CONFIG}${SESSION_ENV}"; then
    _fail "no_key_in_sandbox" "the key stands in the configuration or the session environment"
elif [[ "${KEY_SEARCH}" == found ]]; then
    _fail "no_key_in_sandbox" "the key stands in a file: $(grep '^/' <<< "${KEY_FILES}" | tr '\n' ' ')"
elif [[ "${KEY_SEARCH}" != absent ]]; then
    _fail "no_key_in_sandbox" "the files of the sandbox could not be searched (exit ${KEY_FILES_STATUS}): $(tail -n 3 <<< "${KEY_FILES}")"
else
    _pass "no_key_in_sandbox"
fi

echo ""
echo "==> Local OpenCode contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    "${COMPOSE[@]}" logs --tail 30
    exit 1
fi
