#!/usr/bin/env bash
# OpenCode delegation contract: the agent's sandbox hands a development task to
# a central OpenCode server and gets the result back, headless.
#
#   - the sandbox image carries the OpenCode client and opencode-delegate
#   - `opencode-delegate` from a sandbox reaches an OpenCode server through the
#     front that adds the server's password, the task reaches OpenCode's model,
#     and the answer comes back on stdout together with the session id; a
#     follow-up in the same session is answered too
#   - the central server as production pulls it, mwaeckerlin/opencode:sandbox,
#     answers the delegation as well, with the OpenCode release that image
#     carries
#   - a server with a password refuses the sandbox, which holds no password,
#     with a clear message, while it answers a client that has it
#   - an unreachable or stalled server ends the command with its message, and
#     the whole command ends at OPENCLAW_OPENCODE_TIMEOUT, also when a wait
#     starts just before it; a timeout that is no whole number of seconds, or
#     one with more digits than the arithmetic of bash holds, is named
#   - the real server keeps the id a client gives its prompt, lists the
#     messages in the order it stored them, and keeps a run with tool steps or
#     a subagent between its prompt and its idle message, which the command
#     builds on
#   - on the real server, the command answers with the answer to its own
#     prompt: in a continued session that still runs an earlier prompt, with
#     the wait route and without it, when another client prompts right before
#     or right after it, when the run gets the result of a child session as a
#     synthetic message and goes on, when the server retries a failed request
#     to the model, and when the answer lies beyond the first page of the
#     message list; it answers within one wait of the end of the run and does
#     not wait for the run of a later prompt; a run that fails ends the command
#     with what OpenCode reported; a server that names its version late still
#     gets the API of OpenCode 2, an error answer to the version question ends
#     the command with its status, and a server that answers it as OpenCode 1
#     does gets the API of OpenCode 1
#   - on the simulated server of tests/opencode-busy-server.cjs, for what the
#     real server cannot stage on demand, the command answers when the run
#     ends in the millisecond of the prompt, and when the run stores a failed
#     step and a later step answers
#
# The OpenCode server runs from the sandbox image (the same OpenCode release).
# Its model is the scripted model of tests/scripted-model, which answers from
# templates, so no real model is tested; it stands behind the proxy of
# tests/model-proxy.cjs, which forwards every request and sets by the marks of
# a prompt only when, and whether, its first request reaches the model. The
# front of tests/opencode-front.cjs adds the password and, in a front of its
# own per case, stages what a proxy or an older server does on the way. Tests
# the sandbox built from this checkout under the private tag of its stack, or
# the image given as the argument.
# Usage: tests/opencode-delegation.sh [<sandbox image>]

set -uo pipefail
cd "$(dirname "$0")/.."

source tests/stack.sh
stack_use openclaw-opencode-delegation
SOURCE="${1:-the sandbox of this checkout}"
# the tag of this run, built from this checkout or from the argument
IMAGE="${OPENCLAW_E2E_SANDBOX_IMAGE}"
NETWORK="${COMPOSE_PROJECT_NAME}-network"
# the scripted model of tests/scripted-model, and the proxy of
# tests/model-proxy.cjs before it, which sets when a request reaches the model
SCRIPTED="${COMPOSE_PROJECT_NAME}-scripted"
MODEL="${COMPOSE_PROJECT_NAME}-model"
SERVER="${COMPOSE_PROJECT_NAME}-server"
# OpenCode 2 always asks for a password; the sandbox reaches SERVER through
# FRONT, which adds it (tests/opencode-front.cjs)
FRONT="${COMPOSE_PROJECT_NAME}-front"
LOCKED="${COMPOSE_PROJECT_NAME}-locked"
# the front of one case before SERVER, with the settings of the case
CASE_FRONT="${COMPOSE_PROJECT_NAME}-case"
PASSWORD="opencode-test-password"
PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

stack_down || exit 1
stack_trap stack_cleanup

# OpenCode's model: delegation-model of the scripted model through the proxy,
# as an OpenAI-compatible provider
OPENCODE_CONFIG=$(printf '{"$schema":"https://opencode.ai/config.json","model":"scripted/delegation-model","small_model":"scripted/delegation-model","provider":{"scripted":{"npm":"@ai-sdk/openai-compatible","name":"scripted","options":{"baseURL":"http://%s:4000/v1","apiKey":"scripted"},"models":{"delegation-model":{"name":"delegation-model","limit":{"context":32768,"output":4096}}}}}}' "${MODEL}")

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
    reachable "${name}"
}

# reachable: <name> — port 4096 of the container answers within 180s
reachable() {
    for _ in $(seq 1 90); do
        docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" --entrypoint curl "${IMAGE}" -s -o /dev/null "http://$1:4096/" && return 0
        sleep 2
    done
    return 1
}

# stalls: <name> — the server takes a connection and leaves it without an
# answer for 1s (curl exit 28), within 30 attempts
stalls() {
    local code
    for _ in $(seq 1 30); do
        docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" --entrypoint curl "${IMAGE}" -s -m 1 -o /dev/null "http://$1:4096/"
        code=$?
        [[ ${code} -eq 28 ]] && return 0
        sleep 1
    done
    return 1
}

# delegate: <server> <opencode-delegate arguments…> — one task from a sandbox;
# the outer limit keeps a hanging server from blocking the suite, and the
# cleanup removes a client it cut off by its label
delegate() {
    local server="$1"
    shift
    timeout 600 docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" -e "OPENCLAW_OPENCODE_URL=http://${server}:4096" \
        --entrypoint opencode-delegate "${IMAGE}" "$@" 2>&1
}

echo "==> OpenCode delegation contract: ${SOURCE}"
stack_product openclaw-sandbox "$@" || exit 1

VERSION=$(docker run --rm "${STACK_LABELS[@]}" --network none --entrypoint opencode "${IMAGE}" --version 2>&1)
VERSION_STATUS=$?
# OpenCode 1 prints the bare version, OpenCode 2 `opencode v2.5.1`
if [[ ${VERSION_STATUS} -eq 0 && "${VERSION}" =~ ^(opencode\ )?v?[0-9]+\.[0-9]+ ]] \
    && docker run --rm "${STACK_LABELS[@]}" --network none --entrypoint sh "${IMAGE}" -c 'test -x /usr/local/bin/opencode-delegate' >/dev/null 2>&1; then
    _pass "sandbox_has_opencode_client"
    echo "        OpenCode in the sandbox: ${VERSION}"
else
    _fail "sandbox_has_opencode_client" "exit ${VERSION_STATUS}: ${VERSION}"
fi

stack_network "${NETWORK}" || exit 1

# the scripted model, whose directory docker cp copies into its container
# before it starts, and the proxy before it
stack_container create "${STACK_LABELS[@]}" --name "${SCRIPTED}" --network "${NETWORK}" --user 65534:65534 --entrypoint node \
    "${IMAGE}" /tmp/scripted-model/scripted-model.cjs || exit 1
SCRIPTED_ID="${STACK_CONTAINER}"
docker cp tests/scripted-model "${SCRIPTED_ID}:/tmp/" >/dev/null || exit 1
docker start "${SCRIPTED_ID}" >/dev/null || exit 1
stack_container run -d "${STACK_LABELS[@]}" --name "${MODEL}" --network "${NETWORK}" --entrypoint node \
    -e "MODEL_PROXY_UPSTREAM=http://${SCRIPTED}:8000" "${IMAGE}" -e "$(cat tests/model-proxy.cjs)" || exit 1
MODEL_ID="${STACK_CONTAINER}"
MODEL_UP=false
for _ in $(seq 1 90); do
    # through the proxy, so the check covers both
    if docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" --entrypoint curl "${IMAGE}" -sf -m 10 -o /dev/null "http://${MODEL}:4000/v1/models"; then
        MODEL_UP=true
        break
    fi
    sleep 2
done
[[ "${MODEL_UP}" == true ]] || echo "        the model did not start: $(stack_logs "${SCRIPTED_ID}" 15)"

SERVER_ID=""
FRONT_ID=""
SERVER_UP=false
if [[ "${MODEL_UP}" == true ]] && serve "${SERVER}" -e "OPENCODE_PASSWORD=${PASSWORD}" \
    && stack_container run -d "${STACK_LABELS[@]}" --name "${FRONT}" --network "${NETWORK}" --entrypoint node \
        -e "OPENCODE_FRONT_UPSTREAM=http://${SERVER}:4096" -e "OPENCODE_FRONT_PASSWORD=${PASSWORD}" \
        "${IMAGE}" -e "$(cat tests/opencode-front.cjs)" \
    && FRONT_ID="${STACK_CONTAINER}" \
    && reachable "${FRONT}"; then
    SERVER_UP=true
    # --dir names the directory of the new session on the server. The scripted
    # model answers the task with «pong» and the follow-up with «pong again», a
    # text only the follow-up asks for, so its answer shows that the follow-up
    # reached the model
    ANSWER=$(delegate "${FRONT}" --dir /tmp "Reply with exactly: pong")
    ANSWER_STATUS=$?
    SESSION=$(echo "${ANSWER}" | sed -n 's/^OpenCode session: //p')
    FOLLOW_UP=""
    FOLLOW_UP_STATUS=1
    if [[ -n "${SESSION}" ]]; then
        FOLLOW_UP=$(delegate "${FRONT}" --session "${SESSION}" "Reply again with exactly: pong again")
        FOLLOW_UP_STATUS=$?
    fi
    # the logs are read whole before they are searched: under pipefail, a grep
    # that stops at its first hit fails the docker logs that still writes
    MODEL_LOG=$(docker logs "${MODEL_ID}" 2>&1)
    MODEL_LOG_STATUS=$?
    SCRIPTED_LOG=$(docker logs "${SCRIPTED_ID}" 2>&1)
    SCRIPTED_LOG_STATUS=$?
    if [[ ${ANSWER_STATUS} -eq 0 && ${FOLLOW_UP_STATUS} -eq 0 ]] \
        && [[ "$(echo "${ANSWER}" | head -n 1)" == "pong" && -n "${SESSION}" && "$(echo "${FOLLOW_UP}" | head -n 1)" == "pong again" \
        && ${MODEL_LOG_STATUS} -eq 0 && ${SCRIPTED_LOG_STATUS} -eq 0 && "${MODEL_LOG}" == *"ANSWER 200 /v1/chat/completions"* ]] \
        && grep -q -x -F 'ANSWER 200 POST /v1/chat/completions text "pong again"' <<< "${SCRIPTED_LOG}"; then
        _pass "task_delegated_and_answered"
    else
        _fail "task_delegated_and_answered" "answer (exit ${ANSWER_STATUS}): ${ANSWER}; follow-up (exit ${FOLLOW_UP_STATUS}): ${FOLLOW_UP}; model proxy log (exit ${MODEL_LOG_STATUS}): ${MODEL_LOG: -400}; scripted model log (exit ${SCRIPTED_LOG_STATUS}): ${SCRIPTED_LOG: -400}; server log: $(stack_logs "${SERVER_ID}" 10)"
    fi
    # what the command builds on, on the real server with the scripted model
    # (tests/opencode-id-order.cjs): the prompt keeps the id of its client, the
    # message list keeps the order of storage, and a run with tool steps or a
    # subagent stays between its prompt and its idle message
    ORDER=$(timeout 1800 docker run --rm "${STACK_LABELS[@]}" --name "${COMPOSE_PROJECT_NAME}-order" --network "${NETWORK}" \
        -e "OPENCODE_URL=http://${FRONT}:4096" -e "OPENCODE_MODEL_URL=http://${MODEL}:4000" \
        --entrypoint node "${IMAGE}" -e "$(cat tests/opencode-id-order.cjs)" 2>&1)
    ORDER_STATUS=$?
    if [[ ${ORDER_STATUS} -eq 0 ]]; then
        _pass "server_keeps_the_prompt_id_and_the_storage_order"
    else
        _fail "server_keeps_the_prompt_id_and_the_storage_order" "exit ${ORDER_STATUS}: ${ORDER}"
    fi
else
    _fail "task_delegated_and_answered" "the model, the OpenCode server or its front did not start: server log: $(stack_logs "${SERVER_ID}" 15); front log: $(stack_logs "${FRONT_ID}" 15)"
    _fail "server_keeps_the_prompt_id_and_the_storage_order" "the model, the OpenCode server or its front did not start"
fi

# the central server as production pulls it, mwaeckerlin/opencode:sandbox
# without a pin: its front process serves OpenCode on port 4096, open to whoever
# reaches it, and the scripted model is its model. As long as that image carries
# OpenCode 1, this case runs the OpenCode 1 path of opencode-delegate
PRODUCTION="${COMPOSE_PROJECT_NAME}-production"
PRODUCTION_IMAGE="mwaeckerlin/opencode:sandbox"
PRODUCTION_ID=""
if [[ "${MODEL_UP}" == true ]] && docker pull --quiet "${PRODUCTION_IMAGE}" >/dev/null \
    && PRODUCTION_VERSION=$(docker run --rm "${STACK_LABELS[@]}" --network none --entrypoint opencode "${PRODUCTION_IMAGE}" --version 2>&1) \
    && stack_container run -d "${STACK_LABELS[@]}" --name "${PRODUCTION}" --network "${NETWORK}" \
        -e "OPENCODE_CONFIG_CONTENT=${OPENCODE_CONFIG}" "${PRODUCTION_IMAGE}" \
    && PRODUCTION_ID="${STACK_CONTAINER}" \
    && reachable "${PRODUCTION}"; then
    echo "        OpenCode of ${PRODUCTION_IMAGE}: ${PRODUCTION_VERSION}"
    if [[ ! "${PRODUCTION_VERSION}" =~ ^(opencode\ )?v?1\. ]]; then
        echo "        NOTE  ${PRODUCTION_IMAGE} carries no OpenCode 1 any more, so no case runs the OpenCode 1 path of opencode-delegate against a real OpenCode 1"
    fi
    PRODUCTION_ANSWER=$(delegate "${PRODUCTION}" "Reply with exactly: pong")
    PRODUCTION_STATUS=$?
    PRODUCTION_SESSION=$(echo "${PRODUCTION_ANSWER}" | sed -n 's/^OpenCode session: //p')
    if [[ ${PRODUCTION_STATUS} -eq 0 && "$(echo "${PRODUCTION_ANSWER}" | head -n 1)" == "pong" && -n "${PRODUCTION_SESSION}" ]]; then
        _pass "production_server_answers_the_delegation"
    else
        _fail "production_server_answers_the_delegation" "OpenCode ${PRODUCTION_VERSION}: answer (exit ${PRODUCTION_STATUS}): ${PRODUCTION_ANSWER}; server log: $(stack_logs "${PRODUCTION_ID}" 15)"
    fi
else
    _fail "production_server_answers_the_delegation" "the model did not start, or ${PRODUCTION_IMAGE} could not be pulled or did not start: $(stack_logs "${PRODUCTION_ID}" 15)"
fi

# OPENCODE_PASSWORD, the name OpenCode 2 reads, as for SERVER above
if serve "${LOCKED}" -e "OPENCODE_PASSWORD=${PASSWORD}"; then
    REFUSED=$(delegate "${LOCKED}" "Reply with exactly: pong")
    REFUSED_STATUS=$?
    # the session list of OpenCode 2, which the password guards
    OPEN_STATUS=$(docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" --entrypoint curl "${IMAGE}" -s -o /dev/null -w '%{http_code}' -u "opencode:${PASSWORD}" "http://${LOCKED}:4096/api/session")
    OPEN_EXIT=$?
    if [[ ${REFUSED_STATUS} -eq 5 && "${REFUSED}" == *"HTTP 401"* && "${REFUSED}" == *"must name a proxy that adds it"* \
        && "${REFUSED}" != *SyntaxError* && ${OPEN_EXIT} -eq 0 && "${OPEN_STATUS}" == "200" ]]; then
        _pass "password_server_refuses_sandbox"
    else
        _fail "password_server_refuses_sandbox" "sandbox without password: exit ${REFUSED_STATUS}, ${REFUSED}; client with password: HTTP ${OPEN_STATUS}, curl ended with ${OPEN_EXIT}"
    fi
else
    _fail "password_server_refuses_sandbox" "OpenCode server with password did not start: $(stack_logs "${SERVER_ID}" 15)"
fi

# an address nobody answers on: the command ends at once with its message
UNREACHABLE=$(timeout 600 docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" -e "OPENCLAW_OPENCODE_URL=http://nobody-here-$$:4096" \
    --entrypoint opencode-delegate "${IMAGE}" "Reply with exactly: pong" 2>&1)
UNREACHABLE_STATUS=$?
if [[ ${UNREACHABLE_STATUS} -eq 4 && "${UNREACHABLE}" == *"is not reachable"* && "${UNREACHABLE}" != *SyntaxError* ]]; then
    _pass "unreachable_server_reported"
else
    _fail "unreachable_server_reported" "exit ${UNREACHABLE_STATUS}: ${UNREACHABLE}"
fi

# a server that takes the connection and never answers: the wait ends after
# OPENCLAW_OPENCODE_TIMEOUT seconds with the message, and not before it, as a
# refused connection would end it, and the agent goes on
STALLED="${COMPOSE_PROJECT_NAME}-stalled"
if ! stack_container run -d "${STACK_LABELS[@]}" --name "${STALLED}" --network "${NETWORK}" --entrypoint node "${IMAGE}" \
    -e 'require("http").createServer(() => {}).listen(4096)'; then
    _fail "stalled_server_ends_the_wait" "the server that never answers was not created"
elif STALLED_ID="${STACK_CONTAINER}" && ! stalls "${STALLED}"; then
    _fail "stalled_server_ends_the_wait" "the server took no connection within 60s: $(stack_logs "${STALLED_ID}" 15)"
    stack_rm "${STALLED_ID}" || _fail "container_removed_in_the_run" "the server ${STALLED_ID} stays"
else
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
    if [[ ${STALL_STATUS} -eq 4 && "${STALL}" == *"did not answer within 3s"* && -n "${STALL_SECONDS}" \
        && ${STALL_SECONDS} -ge 3 && ${STALL_SECONDS} -lt 30 ]]; then
        _pass "stalled_server_ends_the_wait"
    else
        _fail "stalled_server_ends_the_wait" "exit ${STALL_STATUS} after ${STALL_SECONDS}s: ${STALL}"
    fi
fi

# a timeout that is no whole number of seconds from 1 to 999999999 stops the
# command before any request, with the setting named
for value in abc 0 1.5 1234567890 99999999999999999999; do
    INVALID=$(docker run --rm "${STACK_LABELS[@]}" --network none -e "OPENCLAW_OPENCODE_URL=http://nobody-here-$$:4096" \
        -e "OPENCLAW_OPENCODE_TIMEOUT=${value}" --entrypoint opencode-delegate "${IMAGE}" "Reply with exactly: pong" 2>&1)
    INVALID_STATUS=$?
    if [[ ${INVALID_STATUS} -eq 3 && "${INVALID}" == *"OPENCLAW_OPENCODE_TIMEOUT is '${value}'"* && "${INVALID}" != *"not reachable"* ]]; then
        _pass "invalid_timeout_${value}_is_named"
    else
        _fail "invalid_timeout_${value}_is_named" "exit ${INVALID_STATUS}: ${INVALID}"
    fi
done

# The cases below run against the real server SERVER and its scripted model,
# each through a front of its own (CASE_FRONT), so the log of the front holds
# the requests of that case alone. The answer of each run comes from the
# model; the marks of a prompt, such as [hold], set when its first request
# reaches the model (tests/model-proxy.cjs). The scripted model answers «Reply
# with exactly: pong» with «pong».

# case_front <settings…>: CASE_FRONT before SERVER, with the settings of
# tests/opencode-front.cjs, in place of the front of the case before; its
# container is CASE_FRONT_ID
CASE_FRONT_ID=""
case_front() {
    if [[ -n "${CASE_FRONT_ID}" ]]; then
        stack_rm "${CASE_FRONT_ID}" || _fail "container_removed_in_the_run" "the front ${CASE_FRONT_ID} stays"
        CASE_FRONT_ID=""
    fi
    stack_container run -d "${STACK_LABELS[@]}" --name "${CASE_FRONT}" --network "${NETWORK}" --entrypoint node \
        -e "OPENCODE_FRONT_UPSTREAM=http://${SERVER}:4096" -e "OPENCODE_FRONT_PASSWORD=${PASSWORD}" "$@" \
        "${IMAGE}" -e "$(cat tests/opencode-front.cjs)" || return 1
    CASE_FRONT_ID="${STACK_CONTAINER}"
    reachable "${CASE_FRONT}"
}

# client <command> [<session>] [<text>]: one command of tests/opencode-client.cjs
# through CASE_FRONT, the second client of the session beside opencode-delegate;
# the outer limit keeps a hanging step from blocking the suite, and the cleanup
# removes a client it cut off by its label
client() {
    timeout 900 docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" -e "OPENCODE_URL=http://${CASE_FRONT}:4096" \
        --entrypoint node "${IMAGE}" -e "$(cat tests/opencode-client.cjs)" "$@"
}

# release_model: the proxy forwards the requests it holds; asked every second
# until it held one, for at most 120s
release_model() {
    local released
    for _ in $(seq 1 120); do
        released=$(docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" --entrypoint curl "${IMAGE}" -s -m 10 -X POST "http://${MODEL}:4000/release")
        [[ "${released}" =~ \"released\":[1-9] ]] && return 0
        sleep 1
    done
    STAGE_FAILURE="the model proxy held no request to release within 120s"
    return 1
}

# front_saw <count> <pattern>: the log of CASE_FRONT holds at least <count>
# lines that match the extended pattern, asked every second for at most 120s
front_saw() {
    local log
    for _ in $(seq 1 120); do
        log=$(docker logs "${CASE_FRONT_ID}" 2>&1)
        [[ $(grep -c -E "$2" <<< "${log}") -ge $1 ]] && return 0
        sleep 1
    done
    STAGE_FAILURE="the front logged fewer than $1 lines matching «$2» within 120s"
    return 1
}

# new_session: SESSION, a new session of SERVER created by the second client
new_session() {
    SESSION=$(client session) && [[ -n "${SESSION}" ]] && return 0
    STAGE_FAILURE="the second client created no session: «${SESSION}»"
    return 1
}

# stage_failed <name>: a case whose situation could not be built ends at once
# with the step that failed, and the command it started is removed, so the case
# never waits for the timeout of opencode-delegate
stage_failed() {
    if [[ -n "${CLIENT_ID}" ]]; then
        stack_rm "${CLIENT_ID}" || _fail "container_removed_in_the_run" "the client ${CLIENT_ID} stays"
        CLIENT_ID=""
    fi
    _fail "$1" "the case could not build its situation: ${STAGE_FAILURE:-the test client or the start of the command failed}; front log: $(stack_logs "${CASE_FRONT_ID}" 15); model proxy log: $(stack_logs "${MODEL_ID}" 30)"
}

# start_delegation <seconds> <opencode-delegate arguments…>: the command from a
# sandbox through CASE_FRONT, in the background, with
# OPENCLAW_OPENCODE_TIMEOUT=<seconds>, timed inside its container: the machine
# queue can pause this script, never the container; its container is CLIENT_ID
CLIENT_ID=""
start_delegation() {
    local seconds="$1"
    shift
    CLIENT_ID=""
    stack_container run -d "${STACK_LABELS[@]}" --network "${NETWORK}" \
        -e "OPENCLAW_OPENCODE_URL=http://${CASE_FRONT}:4096" -e "OPENCLAW_OPENCODE_TIMEOUT=${seconds}" --entrypoint sh "${IMAGE}" \
        -c 'start=$(date +%s); opencode-delegate "$@"; status=$?; echo "waited $(( $(date +%s) - start ))s"; echo "ended $(date +%s)"; exit ${status}' sh "$@" || return 1
    CLIENT_ID="${STACK_CONTAINER}"
}

# finish_delegation: waits for the command, at most 900s, removes its
# container and leaves its output, exit code, seconds, end and session in
# CASE_ANSWER, CASE_STATUS, CASE_SECONDS, CASE_ENDED and CASE_SESSION, the
# answer it printed in CASE_TEXT, and the log of CASE_FRONT in CASE_LOG, read
# whole, as the logs above
finish_delegation() {
    CASE_STATUS=""
    CASE_ANSWER="the command did not start"
    if [[ -n "${CLIENT_ID}" ]]; then
        CASE_STATUS=$(timeout 900 docker wait "${CLIENT_ID}") || CASE_STATUS=124
        CASE_ANSWER=$(docker logs "${CLIENT_ID}" 2>&1)
        stack_rm "${CLIENT_ID}" || _fail "container_removed_in_the_run" "the client ${CLIENT_ID} stays"
        CLIENT_ID=""
    fi
    CASE_SECONDS=$(sed -n 's/^waited \([0-9][0-9]*\)s$/\1/p' <<< "${CASE_ANSWER}")
    CASE_ENDED=$(sed -n 's/^ended \([0-9][0-9]*\)$/\1/p' <<< "${CASE_ANSWER}")
    CASE_SESSION=$(sed -n 's/^OpenCode session: //p' <<< "${CASE_ANSWER}")
    # the answer stands before the blank line and the line of the session
    CASE_TEXT=$(sed '/^OpenCode session: /,$d' <<< "${CASE_ANSWER}")
    CASE_LOG=$(docker logs "${CASE_FRONT_ID}" 2>&1)
}

# answered: the command printed «pong» first and the line of its session
answered() {
    [[ "${CASE_STATUS}" == 0 && "$(head -n 1 <<< "${CASE_ANSWER}")" == "pong" && -n "${CASE_SESSION}" ]]
}

# real_case <name> <settings…>: CASE_FRONT with the settings has started, and
# the proxy dropped what an earlier case left held, or the case fails with the
# reason
real_case() {
    local name="$1"
    shift
    STAGE_FAILURE=""
    if [[ "${SERVER_UP}" != true ]]; then
        _fail "${name}" "the model, the OpenCode server or its front did not start"
        return 1
    fi
    if ! case_front "$@"; then
        _fail "${name}" "the front of the case did not start: $(stack_logs "${CASE_FRONT_ID}" 15)"
        return 1
    fi
    # a request an earlier case left held at the proxy must not be the one the
    # release of this case forwards
    if ! docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" --entrypoint curl "${IMAGE}" -sf -m 10 -o /dev/null -X POST "http://${MODEL}:4000/reset"; then
        _fail "${name}" "the model proxy did not reset: $(stack_logs "${MODEL_ID}" 8)"
        return 1
    fi
}

# outcome <name> <condition result>: pass, or fail with what the case saw
outcome() {
    if [[ "$2" == 0 ]]; then
        _pass "$1"
    else
        # a run that ended well with another text than «pong» is a property of the
        # model, which the message names apart from a failure of the command
        local model=""
        [[ "${CASE_STATUS}" == 0 && -n "${CASE_SESSION}" && "$(head -n 1 <<< "${CASE_ANSWER}")" != "pong" ]] \
            && model="the model answered «$(head -n 1 <<< "${CASE_ANSWER}")» in place of «pong»; "
        _fail "$1" "${model}exit ${CASE_STATUS} after ${CASE_SECONDS}s: ${CASE_ANSWER}; front log: ${CASE_LOG: -600}; model proxy log: $(stack_logs "${MODEL_ID}" 8)"
    fi
}

# a continued session still runs an earlier prompt of another client, whose
# request to the model waits until the command has asked twice for its own
# prompt, which waits in the inbox meanwhile; the earlier run ends with
# «earlier answer»: the command answers with the answer to its own prompt, with
# the wait route and, polling the message list, without it, when the front
# answers the wait route with 404
for variant in "continued_busy_session_answers_its_own_prompt|false" "continued_busy_session_without_the_wait_route|true"; do
    name="${variant%|*}"
    real_case "${name}" -e "OPENCODE_FRONT_NO_WAIT=${variant#*|}" || continue
    if ! { new_session && client prompt "${SESSION}" "[hold] Reply with exactly: earlier answer" >/dev/null \
        && start_delegation 600 --session "${SESSION}" "Reply with exactly: pong" \
        && front_saw 2 "REQUEST GET /api/session/${SESSION}/message/msg_openclaw" && release_model; }; then
        stage_failed "${name}"
        continue
    fi
    finish_delegation
    answered && [[ "${CASE_TEXT}" != *"earlier answer"* ]] \
        && { [[ "${variant#*|}" == false && "${CASE_LOG}" != *"NO WAIT ROUTE"* ]] \
            || [[ "${variant#*|}" == true && "${CASE_LOG}" == *"NO WAIT ROUTE"* ]]; }
    outcome "${name}" $?
done

# the command answers within one wait of the end of the run: its end follows
# the idle message of the run by at most 8s, and with
# OPENCLAW_OPENCODE_TIMEOUT=QUICK_TIMEOUT it ends within half of it. The bound
# of 8s is built from the code of opencode-delegate and not from a clock: one
# wait lasts at most 5s (curl -m 5 of its wait), the pause after a wait at most
# 1s, and the 2s left cover reading the answer with node; a second wait after
# the idle message would add 5s and cross the bound. The case prints the
# distance it measured
QUICK_TIMEOUT=120
if real_case answer_follows_the_end_of_the_run_within_one_wait; then
    start_delegation "${QUICK_TIMEOUT}" "Reply with exactly: pong"
    finish_delegation
    IDLE_AT=""
    [[ -n "${CASE_SESSION}" ]] && IDLE_AT=$(client ended "${CASE_SESSION}")
    answered && [[ -n "${CASE_ENDED}" && "${IDLE_AT}" =~ ^[0-9]+$ && $(( CASE_ENDED - IDLE_AT )) -le 8 \
        && -n "${CASE_SECONDS}" && ${CASE_SECONDS} -lt $(( QUICK_TIMEOUT / 2 )) ]]
    outcome answer_follows_the_end_of_the_run_within_one_wait $?
    # the distance this run measured, beside the bound of 8s
    if [[ -n "${CASE_ENDED}" && "${IDLE_AT}" =~ ^[0-9]+$ ]]; then
        echo "        the command ended $(( CASE_ENDED - IDLE_AT ))s after the idle message of the run"
    else
        echo "        no distance measured: the command ended at «${CASE_ENDED}», the idle message at «${IDLE_AT}»"
    fi
fi

# another client prompts the session right before this command does, and the
# request of that run waits for the model until the command's prompt waits in
# the inbox; that run ends with «foreign answer»: the command prints the
# answer to its own prompt
if real_case foreign_prompt_before_ours_gets_its_own_answer; then
    if new_session && client prompt "${SESSION}" "[hold] Reply with exactly: foreign answer" >/dev/null \
        && start_delegation 600 --session "${SESSION}" "Reply with exactly: pong" \
        && front_saw 1 "REQUEST GET /api/session/${SESSION}/message/msg_openclaw" && release_model; then
        finish_delegation
        answered && [[ "${CASE_TEXT}" != *"foreign answer"* ]]
        outcome foreign_prompt_before_ours_gets_its_own_answer $?
    else
        stage_failed foreign_prompt_before_ours_gets_its_own_answer
    fi
fi

# another client prompts the session while the request of this command's run
# waits for the model; the server stores that prompt right after the answer,
# with no idle message between. Its run ends with «foreign answer», or, in the
# second case, its request to the model waits until the command has ended: the
# command prints the answer to its own prompt and does not wait for the later
# run, which would hold it up to its timeout of QUICK_TIMEOUT, and ends within
# half of it
for variant in "prompt_after_ours_does_not_answer_for_it||600" "answer_does_not_wait_for_a_later_prompt|[hold] |${QUICK_TIMEOUT}"; do
    IFS='|' read -r name mark seconds <<< "${variant}"
    real_case "${name}" || continue
    if ! { new_session && start_delegation "${seconds}" --session "${SESSION}" "[hold] Reply with exactly: pong" \
        && client after-ours "${SESSION}" "${mark}Reply with exactly: foreign answer" >/dev/null && release_model; }; then
        stage_failed "${name}"
        continue
    fi
    finish_delegation
    # the held request of the later run goes on to the model
    [[ -z "${mark}" ]] || release_model
    answered && [[ "${CASE_TEXT}" != *"foreign answer"* ]] \
        && { [[ -z "${mark}" ]] || [[ -n "${CASE_SECONDS}" && ${CASE_SECONDS} -lt $(( QUICK_TIMEOUT / 2 )) ]]; }
    outcome "${name}" $?
done

# the request of the run waits for the model while a child session of the
# session answers; the server hands the child's result to the run as a
# synthetic message after the run's first answer, and the run goes on to a
# second answer: the synthetic message belongs to the run, and the command
# prints the answer of the model after it. The prompt asks for «pong» first and
# «done» for every later message, so the two answers differ: a command that
# ended the run at the synthetic message would print the first one
if real_case background_result_inside_the_run_is_part_of_it; then
    if ! { new_session && start_delegation 600 --session "${SESSION}" \
        "[hold] Reply with exactly: pong. Reply to every later message with exactly: done" \
        && client child "${SESSION}" "Reply with exactly: child answer" >/dev/null && release_model; }; then
        stage_failed background_result_inside_the_run_is_part_of_it
    else
        finish_delegation
        MESSAGES=$(client messages "${SESSION}")
        AROUND=$(client around "${SESSION}")
        BEFORE=$(sed -n 1p <<< "${AROUND}")
        AFTER=$(sed -n 2p <<< "${AROUND}")
        PRINTED=$(tr -s '[:space:]' ' ' <<< "${CASE_TEXT}" | sed 's/^ //; s/ $//')
        if [[ "${CASE_STATUS}" == 0 && -n "${CASE_SESSION}" && "${MESSAGES}" == *"assistant synthetic:subagent assistant"* \
            && -n "${AFTER}" && "${PRINTED}" == "${AFTER}" && "${AFTER}" != "${BEFORE}" ]]; then
            _pass background_result_inside_the_run_is_part_of_it
        elif [[ "${CASE_STATUS}" == 0 && -n "${AFTER}" && "${AFTER}" == "${BEFORE}" ]]; then
            _fail background_result_inside_the_run_is_part_of_it "the model answered «${BEFORE}» before and after the result of the subagent, so the case cannot tell which answer the command printed; printed «${PRINTED}»; the session stored: ${MESSAGES}"
        else
            outcome background_result_inside_the_run_is_part_of_it 1
        fi
        echo "        the session stored: ${MESSAGES}; answer before the result of the subagent «${BEFORE}», after it «${AFTER}»"
    fi
fi

# the first request of the run to the model fails with HTTP 500, which the
# server retries without storing the failure, and the model answers the
# retried request: the command prints «pong» with exit code 0
if real_case failed_model_request_that_the_server_retried_answers; then
    start_delegation 600 "[fail-once 500] Reply with exactly: pong"
    finish_delegation
    MODEL_LOG=$(docker logs "${MODEL_ID}" 2>&1)
    answered && [[ "${MODEL_LOG}" == *"ANSWER 500 (fail-once)"* ]]
    outcome failed_model_request_that_the_server_retried_answers $?
fi

# the first request of the run to the model fails with HTTP 400, which the
# server stores as the error of the run: the command ends with exit code 6 and
# names what OpenCode reported
if real_case failed_run_is_reported; then
    start_delegation 600 "[fail-once 400] Reply with exactly: pong"
    finish_delegation
    # the text of the proxy's failure, which no number elsewhere in the output can match
    [[ "${CASE_STATUS}" == 6 && "${CASE_ANSWER}" == *"opencode-delegate: OpenCode reported: "* \
        && "${CASE_ANSWER}" == *"the model proxy fails the first request of this prompt"* ]]
    outcome failed_run_is_reported $?
fi

# the front asks the server for pages of one message, as a server does that
# caps the size of a page: the command follows the cursor back to its prompt
if real_case answer_is_found_across_pages -e OPENCODE_FRONT_PAGE_LIMIT=1; then
    start_delegation 600 "Reply with exactly: pong"
    finish_delegation
    answered && [[ "${CASE_LOG}" == *"cursor="* ]]
    outcome answer_is_found_across_pages $?
fi

# the front forwards GET /api/info only after 12s: with
# OPENCLAW_OPENCODE_TIMEOUT=60 the command waits for the answer and takes the
# API of OpenCode 2
if real_case late_version_answer_is_waited_for -e OPENCODE_FRONT_INFO_DELAY_MS=12000; then
    start_delegation 60 "Reply with exactly: pong"
    finish_delegation
    answered
    outcome late_version_answer_is_waited_for $?
fi

# the front answers GET /api/info with 502, as a proxy does while its server
# is away: the command ends with exit code 5 naming the status, and sends the
# task to no route of either generation
if real_case failed_version_answer_is_named -e OPENCODE_FRONT_INFO_STATUS=502; then
    start_delegation 60 "Reply with exactly: pong"
    finish_delegation
    [[ "${CASE_STATUS}" == 5 && "${CASE_ANSWER}" == *"OpenCode answered HTTP 502 on GET /api/info"* \
        && "${CASE_LOG}" == *"REQUEST GET /api/info"* ]] && ! grep -q -E "REQUEST [A-Z]+ (/api)?/session" <<< "${CASE_LOG}"
    outcome failed_version_answer_is_named $?
fi

# the front answers GET /api/info as OpenCode 1 does, which has no such route:
# with 404, or with 200 and the HTML page of its web app. The command takes the
# API of OpenCode 1 and creates its session with POST /session, never with the
# route of OpenCode 2; the server behind the front is OpenCode 2, so the case
# measures the choice of the routes and not the answer
for variant in "missing_version_route_takes_opencode_1|OPENCODE_FRONT_INFO_STATUS=404" "html_version_answer_takes_opencode_1|OPENCODE_FRONT_INFO_HTML=true"; do
    name="${variant%|*}"
    real_case "${name}" -e "${variant#*|}" || continue
    start_delegation 60 "Reply with exactly: pong"
    finish_delegation
    grep -q -E "^REQUEST GET /api/info$" <<< "${CASE_LOG}" && grep -q -E "^REQUEST POST /session$" <<< "${CASE_LOG}" \
        && ! grep -q -E "^REQUEST [A-Z]+ /api/session" <<< "${CASE_LOG}"
    outcome "${name}" $?
done

# busy_case <name> <seconds> <server settings…>: the OpenCode 2 server of
# tests/opencode-busy-server.cjs with the settings, for the two situations the
# real server cannot stage on demand, and one delegation from a sandbox to its
# session «busy», continued with --session, with
# OPENCLAW_OPENCODE_TIMEOUT=<seconds>, timed inside the container as above.
# Succeeds when the answer is «pong» with the session line, and leaves the
# seconds in BUSY_SECONDS; fails the case otherwise
BUSY="${COMPOSE_PROJECT_NAME}-busy"
busy_case() {
    local name="$1" seconds="$2" busy_id answer status log
    shift 2
    BUSY_SECONDS=""
    if ! stack_container run -d "${STACK_LABELS[@]}" --name "${BUSY}" --network "${NETWORK}" --entrypoint node \
        "$@" "${IMAGE}" -e "$(cat tests/opencode-busy-server.cjs)"; then
        _fail "${name}" "the busy server was not created"
        return 1
    fi
    busy_id="${STACK_CONTAINER}"
    if ! reachable "${BUSY}"; then
        _fail "${name}" "the busy server did not answer: $(stack_logs "${busy_id}" 15)"
        stack_rm "${busy_id}" || _fail "container_removed_in_the_run" "the server ${busy_id} stays"
        return 1
    fi
    answer=$(timeout 600 docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" \
        -e "OPENCLAW_OPENCODE_URL=http://${BUSY}:4096" -e "OPENCLAW_OPENCODE_TIMEOUT=${seconds}" --entrypoint sh "${IMAGE}" \
        -c 'start=$(date +%s); opencode-delegate --session busy "Reply with exactly: pong"; status=$?; echo "waited $(( $(date +%s) - start ))s"; exit ${status}' 2>&1)
    status=$?
    BUSY_SECONDS=$(sed -n 's/^waited \([0-9][0-9]*\)s$/\1/p' <<< "${answer}")
    # read whole, as the logs above
    log=$(docker logs "${busy_id}" 2>&1)
    stack_rm "${busy_id}" || _fail "container_removed_in_the_run" "the server ${busy_id} stays"
    if [[ ${status} -eq 0 && "$(head -n 1 <<< "${answer}")" == "pong" && "${answer}" == *"OpenCode session: busy"* ]]; then
        return 0
    fi
    _fail "${name}" "exit ${status} after ${BUSY_SECONDS}s: ${answer}; server log: ${log: -600}"
    return 1
}

# the run of the prompt ends at once: its answer and its idle message carry
# the millisecond of the prompt, and the command ends with the answer instead
# of waiting for its timeout; half the timeout is left for the start of the
# command's node processes on a loaded machine
if busy_case idle_message_in_the_prompts_millisecond_ends_the_run "${QUICK_TIMEOUT}" -e OPENCODE_BUSY_RUN_MS=0; then
    if [[ -n "${BUSY_SECONDS}" && ${BUSY_SECONDS} -lt $(( QUICK_TIMEOUT / 2 )) ]]; then
        _pass "idle_message_in_the_prompts_millisecond_ends_the_run"
    else
        _fail "idle_message_in_the_prompts_millisecond_ends_the_run" "the answer took ${BUSY_SECONDS}s"
    fi
fi

# a step of the run fails with an error and is stored, the next step answers
# «pong», and the idle message names the outcome succeeded: the command prints
# «pong» with exit 0
if busy_case failed_step_that_recovered_answers 600 -e OPENCODE_BUSY_RECOVERED=true; then
    _pass "failed_step_that_recovered_answers"
fi

# the request of the run reaches the model only after 600s, so the run does not
# end within the test; the front answers each wait at once for SLOW_AFTER
# seconds after the prompt and holds every later wait for 60s: with
# OPENCLAW_OPENCODE_TIMEOUT=SLOW_TIMEOUT the held wait starts about SLOW_AFTER
# seconds before the deadline, and the command still ends at the deadline
# instead of waiting the full SLOW_TIMEOUT of its own for that answer, which
# would end it after SLOW_AFTER + SLOW_TIMEOUT seconds or more. The bound leaves
# less than SLOW_AFTER seconds for the start of the command's own node
# processes on a loaded machine; the message names the session, whose run goes
# on on the server. Last, since the run it starts holds a request to the model
SLOW_AFTER=10
SLOW_TIMEOUT=20
if real_case whole_command_ends_at_its_timeout -e "OPENCODE_FRONT_HOLD_WAIT_AFTER_MS=$(( SLOW_AFTER * 1000 ))"; then
    start_delegation "${SLOW_TIMEOUT}" "[slow 600] Reply with exactly: pong"
    finish_delegation
    [[ "${CASE_STATUS}" == 4 && "${CASE_ANSWER}" == *"did not answer within ${SLOW_TIMEOUT}s"* && -n "${CASE_SESSION}" \
        && -n "${CASE_SECONDS}" && ${CASE_SECONDS} -ge ${SLOW_TIMEOUT} && ${CASE_SECONDS} -lt $(( SLOW_TIMEOUT + SLOW_AFTER )) \
        && "${CASE_LOG}" == *HOLD* ]]
    outcome whole_command_ends_at_its_timeout $?
fi

echo ""
echo "==> OpenCode delegation contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
