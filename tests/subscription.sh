#!/usr/bin/env bash
# End to end of the plugin litellm-subscription in the gateway image, on the
# stack tests/subscription/docker-compose.yml:
#
#   - the Control UI shows the tab "Subscription login" with the link of
#     LITELLM_SUBSCRIPTION_LOGIN_URL, in Chromium and Firefox (browser suite)
#   - an agent turn whose model mysubs/gpt-test fails at a real LiteLLM puts
#     the login link into the chat of its session, once; a failing model
#     without the prefix gets none (here and in the browser suite)
#   - the route /alerts takes an alert only with OPENCLAW_ALERT_TOKEN from its
#     Docker secret and puts it into the chat without asking a model; a real
#     Alertmanager and a real Grafana reach it over their network, through
#     the relay openclaw-alert-relay
#   - the webhooks of OpenClaw run on OPENCLAW_HOOKS_TOKEN beside the internal
#     hooks of the template
#
# A green browser suite leaves the frames of the README in build/screenshots
# (SCREENSHOT_DIR): the page «Subscription login» and the notice of a failed
# subscription model, each at 1280×800 and at 400×800, every frame with the
# record of tests/screenshot-provenance.py beside it. The images derive from the ones built from this checkout under the private
# tags of the stack. Usage: tests/subscription.sh

set -uo pipefail
cd "$(dirname "$0")/subscription"

source ../stack.sh
stack_use openclaw-subscription-e2e
export OPENCLAW_E2E_GATEWAY_TOKEN="e2e-gateway-token-of-the-subscription-stack"
export OPENCLAW_E2E_ALERT_TOKEN="e2e-alert-token-of-the-subscription-stack"
export OPENCLAW_E2E_HOOKS_TOKEN="e2e-hooks-token-of-the-subscription-stack"
export OPENCLAW_E2E_LITELLM_KEY="e2e-litellm-key-of-the-subscription-stack"
export OPENCLAW_E2E_GRAFANA_PASSWORD="e2e-grafana-password-of-the-subscription-stack"
COMPOSE=(docker compose -f docker-compose.yml)
# the images the services of the stack were built as
STACK_DOWN_ARGS=(--rmi local)
LOGIN_URL="https://litellm.example.org/mysubs"
NOTICE="You may need to sign in to its provider account again: ${LOGIN_URL}"
# where a green browser suite leaves the frames of the README and their records,
# and the frames with the browser test that takes each
SCREENSHOT_DIR="${SCREENSHOT_DIR:-${STACK_ROOT}/build/screenshots}"
FRAME_INPUTS="${SCREENSHOT_DIR}/openclaw-subscription.inputs.json"
declare -A FRAME_TESTS=(
    [openclaw-subscription-login-desktop]=tests/subscription/browser/test_login_tab.py
    [openclaw-subscription-login-phone]=tests/subscription/browser/test_login_tab.py
    [openclaw-failed-subscription-notice-desktop]=tests/subscription/browser/test_failed_model.py
    [openclaw-failed-subscription-notice-phone]=tests/subscription/browser/test_failed_model.py
)
# the viewport of a frame by the end of its name, as FRAME_VIEWPORTS of
# tests/subscription/browser/conftest.py takes it
declare -A FRAME_VIEWPORTS=([desktop]=1280x800 [phone]=400x800)
# the one-off container of the browser suite, kept after its run so the frames
# can be copied out of it; the final cleanup removes it with the stack
BROWSER_NAME="${COMPOSE_PROJECT_NAME}-browser-frames"
PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

stack_down || exit 1
stack_trap stack_cleanup

# gateway: <command…> — a command of the OpenClaw CLI in the gateway container;
# the entrypoint exported the Docker secrets for the gateway process only, so a
# command started beside it gets the values its configuration names
gateway() {
    "${COMPOSE[@]}" exec -T \
        -e OPENCLAW_GATEWAY_TOKEN="${OPENCLAW_E2E_GATEWAY_TOKEN}" \
        -e OPENCLAW_HOOKS_TOKEN="${OPENCLAW_E2E_HOOKS_TOKEN}" \
        -e LITELLM_API_KEY="${OPENCLAW_E2E_LITELLM_KEY}" \
        openclaw-gateway node openclaw.mjs "$@"
}

# history: <session key> — the chat history of that session as JSON; ends
# with the status of the call
history() {
    gateway gateway call chat.history --params "{\"sessionKey\":\"$1\"}" \
        --url ws://127.0.0.1:18789 --token "${OPENCLAW_E2E_GATEWAY_TOKEN}" --json 2>&1
}

# wait_in_history: <session key> <text> — until a history of the session that
# was read with exit 0 carries the text; the plugin posts after the turn, and
# no event of the CLI says when, so the history is read again every two
# seconds, two minutes long
wait_in_history() {
    local seen
    for _ in $(seq 1 60); do
        if seen=$(history "$1") && grep -qF "$2" <<< "${seen}"; then
            return 0
        fi
        sleep 2
    done
    return 1
}

# simulated_requests: [<model>] — how many requests the simulated OpenAI has
# answered, for that upstream model or for all; fails when its log could not
# be read
simulated_requests() {
    local log
    log=$("${COMPOSE[@]}" logs openai-unauthorized 2>&1) || return 1
    grep -c "REQUEST POST .*model=${1:-}" <<< "${log}"
    [[ $? -le 1 ]]
}

# compose_container <filter>…: the one 64-digit id of the container of this
# stack and checkout that the filters find; a listing that fails or finds
# anything else fails and prints the reason
compose_container() {
    local listing
    if ! listing=$(docker ps -a --no-trunc --quiet --filter "label=openclaw.e2e-owner=${E2E_OWNER}" \
            --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" "$@"); then
        echo "the listing of the container ($*) failed"
        return 1
    fi
    if [[ ! "${listing}" =~ ^[0-9a-f]{64}$ ]]; then
        echo "the listing of the container ($*) printed «${listing}», not one container id"
        return 1
    fi
    echo "${listing}"
}

# copy_frames: copies the frames of a green browser suite out of its container,
# by its checked id, and writes the record of each beside it with the gateway
# container the browser talked to and its image; a frame that cannot be copied
# or whose record is not current is red
copy_frames() {
    local browser app frame reason
    local observed=()
    mkdir -p "${SCREENSHOT_DIR}"
    if ! browser=$(compose_container --filter "name=^/${BROWSER_NAME}$"); then
        for frame in "${!FRAME_TESTS[@]}"; do _fail "frame_${frame}_copied" "${browser}"; done
        return
    fi
    app=$(compose_container --filter "label=com.docker.compose.service=openclaw-gateway") || { observed+=("${app}"); app=none; }
    for frame in "${!FRAME_TESTS[@]}"; do
        if ! docker cp "${browser}:/tmp/screenshots/${frame}.png" "${SCREENSHOT_DIR}/${frame}.png" > /dev/null; then
            rm -f "${SCREENSHOT_DIR}/${frame}.png"
            _fail "frame_${frame}_copied" "the frame could not be copied out of the browser container ${browser}"
        elif reason=$(cd "${STACK_ROOT}" && python3 tests/screenshot-provenance.py record "${SCREENSHOT_DIR}/${frame}.png" \
                "${FRAME_INPUTS}" "${COMPOSE_PROJECT_NAME}-openclaw-gateway" "${app}" "${FRAME_TESTS[${frame}]}" \
                --viewport "${FRAME_VIEWPORTS[${frame##*-}]}" --browser chromium ${observed[@]+"${observed[@]}"} 2>&1); then
            _pass "frame_${frame}_copied"
        else
            _fail "frame_${frame}_copied" "${reason}"
        fi
    done
}

echo "==> LiteLLM subscription end to end"
# the frames of an earlier run go first; the inputs of the frames are hashed
# before the build, and the record of each frame compares them with the end
mkdir -p "${SCREENSHOT_DIR}"
for frame in "${!FRAME_TESTS[@]}"; do
    rm -f "${SCREENSHOT_DIR}/${frame}.png" "${SCREENSHOT_DIR}/${frame}.json"
done
rm -f "${FRAME_INPUTS}"
(cd "${STACK_ROOT}" && python3 tests/screenshot-provenance.py inputs "${FRAME_INPUTS}") \
    || echo "FAIL  the inputs of the frames could not be hashed"
stack_private_build openclaw-gateway openclaw-alert-relay || exit 1
"${COMPOSE[@]}" build --quiet || exit 1
"${COMPOSE[@]}" up -d openclaw-gateway openclaw-alert-relay litellm openai-unauthorized alertmanager grafana || exit 1

GATEWAY_UP=""
for _ in $(seq 1 150); do
    case "$(docker inspect --format '{{.State.Health.Status}}' "$("${COMPOSE[@]}" ps -q openclaw-gateway)" 2>/dev/null)" in
        healthy) GATEWAY_UP=yes; break ;;
        unhealthy) break ;;
    esac
    sleep 2
done
if [[ -n "${GATEWAY_UP}" ]]; then
    _pass "gateway_healthy"
else
    _fail "gateway_healthy" "$("${COMPOSE[@]}" logs --tail 40 openclaw-gateway 2>&1)"
    exit 1
fi

# LiteLLM has no health check of its own; its readiness endpoint answers once
# the configuration is loaded
LITELLM_UP=""
for _ in $(seq 1 60); do
    if "${COMPOSE[@]}" exec -T openclaw-gateway node -e \
        "fetch('http://litellm:4000/health/readiness').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" 2>/dev/null; then
        LITELLM_UP=yes
        break
    fi
    sleep 3
done
[[ -n "${LITELLM_UP}" ]] && _pass "litellm_ready" || { _fail "litellm_ready" "$("${COMPOSE[@]}" logs --tail 40 litellm 2>&1)"; exit 1; }

# the plugin loads from the image without a diagnostic of its own, in a log
# that was read; a counter of failures at zero in the startup trace of the
# gateway, such as loadFailedCount=0.0, is none
LOG=$("${COMPOSE[@]}" logs openclaw-gateway 2>&1)
LOG_STATUS=$?
PROBLEMS=$(grep -i "litellm-subscription" <<< "${LOG}" \
    | sed -E 's/[[:alpha:]]*(fail|error)[[:alpha:]]*=0+(\.0+)?([^[:alnum:]._]|$)/\3/gI' \
    | grep -iE "error|fail|blocked|invalid|refused")
if [[ ${LOG_STATUS} -ne 0 ]]; then
    _fail "plugin_loads_without_diagnostic" "the log of the gateway could not be read (exit ${LOG_STATUS}): $(tail -n 3 <<< "${LOG}")"
elif [[ -z "${PROBLEMS}" ]]; then
    _pass "plugin_loads_without_diagnostic"
else
    _fail "plugin_loads_without_diagnostic" "${PROBLEMS}"
fi

# the internal hooks stay switched on beside the webhooks
INTERNAL=$(gateway config get hooks.internal.enabled 2>&1 | tail -n 1)
INTERNAL_STATUS=$?
ENABLED=$(gateway config get hooks.enabled 2>&1 | tail -n 1)
ENABLED_STATUS=$?
if [[ ${INTERNAL_STATUS} -eq 0 && ${ENABLED_STATUS} -eq 0 && "${INTERNAL}" == *true* && "${ENABLED}" == *true* ]]; then
    _pass "internal_hooks_kept"
else
    _fail "internal_hooks_kept" "hooks.internal.enabled (exit ${INTERNAL_STATUS}): ${INTERNAL}; hooks.enabled (exit ${ENABLED_STATUS}): ${ENABLED}"
fi

# once_in_history: <contract> <session key> <model> <upstream model> — the
# model was asked, and the history of the session carries the notice of that
# model exactly once
once_in_history() {
    local notice="The model $3 failed. ${NOTICE}" count requests seen
    if ! requests=$(simulated_requests "$4"); then
        _fail "$1" "the log of the simulated OpenAI could not be read"
    elif [[ "${requests}" -lt 1 ]]; then
        _fail "$1" "the simulated OpenAI got no request for $4: OpenClaw did not ask the model"
    elif ! wait_in_history "$2" "${notice}"; then
        _fail "$1" "no notice in $2; history: $(history "$2" | tail -n 20)"
    elif ! seen=$(history "$2"); then
        _fail "$1" "the history of $2 could not be read again: $(tail -n 5 <<< "${seen}")"
    else
        count=$(grep -oF "${notice}" <<< "${seen}" | wc -l)
        [[ "${count}" -eq 1 ]] && _pass "$1" || _fail "$1" "${count} notices in $2"
    fi
}

# a failing model without the prefix first, then the subscription model: once
# the notice of the second stands in its chat, the first would carry one too;
# both refuse the request, which puts no hold on the LiteLLM key (see
# tests/subscription/docker-compose.yml)
PLAIN_TURN=$(gateway agent --session-key agent:main:plain-check --model litellm/plain/gpt-test --message "Hello" --json 2>&1)
gateway agent --session-key agent:main:subscription-check --model litellm/mysubs/gpt-test --message "Hello" --json > /dev/null 2>&1
once_in_history failed_subscription_model_posts_the_link_once agent:main:subscription-check mysubs/gpt-test gpt-test
PLAIN_HISTORY=""
if ! PLAIN_REQUESTS=$(simulated_requests gpt-plain); then
    _fail "failed_model_without_prefix_gets_no_link" "the log of the simulated OpenAI could not be read"
elif [[ "${PLAIN_REQUESTS}" -lt 1 ]]; then
    _fail "failed_model_without_prefix_gets_no_link" "the simulated OpenAI got no request for gpt-plain: $(tail -n 5 <<< "${PLAIN_TURN}")"
elif ! PLAIN_HISTORY=$(history agent:main:plain-check); then
    _fail "failed_model_without_prefix_gets_no_link" "the history of plain/gpt-test could not be read: $(tail -n 5 <<< "${PLAIN_HISTORY}")"
elif grep -qF "${LOGIN_URL}" <<< "${PLAIN_HISTORY}"; then
    _fail "failed_model_without_prefix_gets_no_link" "the session of plain/gpt-test carries the login link"
else
    _pass "failed_model_without_prefix_gets_no_link"
fi

# an alert asks no model: the simulated OpenAI answers no further request,
# counted in two logs that were read
BEFORE=$(simulated_requests)
BEFORE_STATUS=$?
ALERT="Alert without an agent run $$"
STATUS=$("${COMPOSE[@]}" exec -T openclaw-gateway node -e '
    fetch("http://openclaw-gateway:18789/alerts", { method: "POST",
        headers: { authorization: "Bearer " + process.argv[1], "content-type": "application/json" },
        body: JSON.stringify({ text: process.argv[2] }) })
        .then((response) => console.log(response.status)).catch((error) => console.log(error.message))
' "${OPENCLAW_E2E_ALERT_TOKEN}" "${ALERT}" 2>&1)
STATUS_EXIT=$?
AFTER=""
AFTER_STATUS=1
if [[ ${STATUS_EXIT} -eq 0 && "${STATUS}" == 200 ]] && wait_in_history agent:main:main "${ALERT}"; then
    AFTER=$(simulated_requests)
    AFTER_STATUS=$?
fi
if [[ ${BEFORE_STATUS} -eq 0 && ${AFTER_STATUS} -eq 0 && "${AFTER}" -eq "${BEFORE}" ]]; then
    _pass "alert_runs_no_agent"
else
    _fail "alert_runs_no_agent" "status ${STATUS} (exit ${STATUS_EXIT}), simulated requests ${BEFORE} before (exit ${BEFORE_STATUS}) and ${AFTER} after (exit ${AFTER_STATUS})"
fi

# the Control UI, the route, Alertmanager, Grafana and the webhooks, in
# Chromium and Firefox
if "${COMPOSE[@]}" run --name "${BROWSER_NAME}" browser; then
    _pass "browser_suite"
    copy_frames
else
    _fail "browser_suite" "see the pytest output above"
fi
# the container of the browser suite goes once its frames are out, by its
# checked id; a run that created none leaves nothing to remove
if ! BROWSER_LISTING=$(docker ps -a --no-trunc --quiet --filter "label=openclaw.e2e-owner=${E2E_OWNER}" \
        --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" --filter "name=^/${BROWSER_NAME}$"); then
    _fail "browser_container_removed" "the container of the browser suite could not be listed"
elif [[ -n "${BROWSER_LISTING}" ]]; then
    if [[ ! "${BROWSER_LISTING}" =~ ^[0-9a-f]{64}$ ]]; then
        _fail "browser_container_removed" "the listing of the container of the browser suite printed «${BROWSER_LISTING}»"
    elif ! docker rm -f -v "${BROWSER_LISTING}" > /dev/null; then
        _fail "browser_container_removed" "the container ${BROWSER_LISTING} of the browser suite could not be removed"
    fi
fi

# the subscription whose login expired: LiteLLM answers 401, as for an
# expired login of litellm-mysubs; the last model call of this stack, since
# OpenClaw then holds the LiteLLM key back for every further call
gateway agent --session-key agent:main:expired-check --model litellm/mysubs/gpt-expired --message "Hello" --json > /dev/null 2>&1
once_in_history expired_subscription_login_posts_the_link_once agent:main:expired-check mysubs/gpt-expired gpt-expired

echo ""
echo "==> LiteLLM subscription end to end: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    # every post of the plugin and every chat message the gateway took, over
    # the whole run, so each failing test can be matched to what the gateway did
    echo "==> Posts of the plugin and chat messages of the gateway"
    "${COMPOSE[@]}" logs openclaw-gateway 2>&1 | grep -E "litellm-subscription|message processed|chat.inject|webchat (connected|disconnected)"
    "${COMPOSE[@]}" logs --tail 60 openclaw-gateway litellm 2>&1
    exit 1
fi
