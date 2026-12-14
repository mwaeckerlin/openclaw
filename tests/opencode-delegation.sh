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
#   - the real server keeps the id a client gives its prompt and lists the
#     messages in the order it stored them, which the command builds on
#   - the command answers with the answer to its own prompt: in a continued
#     session that still runs an earlier prompt, when another client prompts
#     right before or right after it, when the run gets the result of a child
#     session as a synthetic message and goes on, when a step of the run fails
#     and a later step answers, when the run ends in the millisecond of the
#     prompt, and when the run fills more
#     than one page of the message list; it does not wait for the run of a
#     later prompt; a server that names its version late still gets the API
#     of OpenCode 2, and an error answer to the version question ends the
#     command with its status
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
# OpenCode 2 always asks for a password; the sandbox reaches SERVER through
# FRONT, which adds it (tests/opencode-front.cjs)
FRONT="${COMPOSE_PROJECT_NAME}-front"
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
stack_container run -d "${STACK_LABELS[@]}" --name "${STUB}" --network "${NETWORK}" --entrypoint node "${IMAGE}" -e "$(cat tests/openai-stub.cjs)" || exit 1
STUB_ID="${STACK_CONTAINER}"

FRONT_ID=""
if serve "${SERVER}" -e "OPENCODE_PASSWORD=${PASSWORD}" \
    && stack_container run -d "${STACK_LABELS[@]}" --name "${FRONT}" --network "${NETWORK}" --entrypoint node \
        -e "OPENCODE_FRONT_UPSTREAM=http://${SERVER}:4096" -e "OPENCODE_FRONT_PASSWORD=${PASSWORD}" \
        "${IMAGE}" -e "$(cat tests/opencode-front.cjs)" \
    && FRONT_ID="${STACK_CONTAINER}" \
    && reachable "${FRONT}"; then
    ANSWER=$(delegate "${FRONT}" --dir /tmp "Reply with exactly: pong")
    ANSWER_STATUS=$?
    SESSION=$(echo "${ANSWER}" | sed -n 's/^OpenCode session: //p')
    FOLLOW_UP=""
    FOLLOW_UP_STATUS=1
    if [[ -n "${SESSION}" ]]; then
        FOLLOW_UP=$(delegate "${FRONT}" --session "${SESSION}" "Reply again with exactly: pong")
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
    # what the command builds on, on the real server (tests/opencode-id-order.cjs):
    # the prompt keeps the id of its client, the message list keeps the order
    # of storage, and it pages newest first by its cursor
    ORDER=$(timeout 300 docker run --rm "${STACK_LABELS[@]}" --name "${COMPOSE_PROJECT_NAME}-order" --network "${NETWORK}" \
        -e "OPENCODE_URL=http://${FRONT}:4096" --entrypoint node "${IMAGE}" -e "$(cat tests/opencode-id-order.cjs)" 2>&1)
    ORDER_STATUS=$?
    if [[ ${ORDER_STATUS} -eq 0 ]]; then
        _pass "server_keeps_the_prompt_id_and_the_storage_order"
    else
        _fail "server_keeps_the_prompt_id_and_the_storage_order" "exit ${ORDER_STATUS}: ${ORDER}"
    fi
else
    _fail "task_delegated_and_answered" "OpenCode server or its front did not start: server log: $(stack_logs "${SERVER_ID}" 15); front log: $(stack_logs "${FRONT_ID}" 15)"
    _fail "server_keeps_the_prompt_id_and_the_storage_order" "OpenCode server or its front did not start"
fi

# the central server as production pulls it, mwaeckerlin/opencode:sandbox
# without a pin: its front process serves OpenCode on port 4096, open to whoever
# reaches it, and the stub is its model. As long as that image carries OpenCode
# 1, this case runs the OpenCode 1 path of opencode-delegate
PRODUCTION="${COMPOSE_PROJECT_NAME}-production"
PRODUCTION_IMAGE="mwaeckerlin/opencode:sandbox"
PRODUCTION_ID=""
if docker pull --quiet "${PRODUCTION_IMAGE}" >/dev/null \
    && PRODUCTION_VERSION=$(docker run --rm "${STACK_LABELS[@]}" --network none --entrypoint opencode "${PRODUCTION_IMAGE}" --version 2>&1) \
    && stack_container run -d "${STACK_LABELS[@]}" --name "${PRODUCTION}" --network "${NETWORK}" \
        -e "OPENCODE_CONFIG_CONTENT=${OPENCODE_CONFIG}" "${PRODUCTION_IMAGE}" \
    && PRODUCTION_ID="${STACK_CONTAINER}" \
    && reachable "${PRODUCTION}"; then
    echo "        OpenCode of ${PRODUCTION_IMAGE}: ${PRODUCTION_VERSION}"
    if [[ ! "${PRODUCTION_VERSION}" =~ ^(opencode\ )?v?1\. ]]; then
        echo "        NOTE  ${PRODUCTION_IMAGE} carries no OpenCode 1 any more, so no case runs the OpenCode 1 path of opencode-delegate"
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
    _fail "production_server_answers_the_delegation" "${PRODUCTION_IMAGE} could not be pulled or did not start: $(stack_logs "${PRODUCTION_ID}" 15)"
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

# an OpenCode 2 server whose run never ends and whose wait route answers at
# once for SLOW_AFTER seconds after the prompt and holds every later wait for
# 60s (tests/opencode-slow-wait.cjs): with OPENCLAW_OPENCODE_TIMEOUT=SLOW_TIMEOUT
# the held wait starts about SLOW_AFTER seconds before the deadline, and the
# command still ends at the deadline instead of waiting the full SLOW_TIMEOUT
# of its own for that answer, which would end it after SLOW_AFTER +
# SLOW_TIMEOUT seconds or more
SLOW="${COMPOSE_PROJECT_NAME}-slow"
SLOW_AFTER=10
SLOW_TIMEOUT=20
if ! stack_container run -d "${STACK_LABELS[@]}" --name "${SLOW}" --network "${NETWORK}" --entrypoint node \
    -e "OPENCODE_SLOW_WAIT_AFTER_MS=$(( SLOW_AFTER * 1000 ))" "${IMAGE}" -e "$(cat tests/opencode-slow-wait.cjs)"; then
    _fail "whole_command_ends_at_its_timeout" "the server with the slow wait route was not created"
else
    SLOW_ID="${STACK_CONTAINER}"
    if reachable "${SLOW}"; then
        # timed inside the container, as above
        SLOW_RUN=$(timeout 60 docker run --rm "${STACK_LABELS[@]}" --name "${SLOW}-client" --network "${NETWORK}" -e "OPENCLAW_OPENCODE_URL=http://${SLOW}:4096" \
            -e "OPENCLAW_OPENCODE_TIMEOUT=${SLOW_TIMEOUT}" --entrypoint sh "${IMAGE}" \
            -c 'start=$(date +%s); opencode-delegate "Reply with exactly: pong"; status=$?; echo "waited $(( $(date +%s) - start ))s"; exit ${status}' 2>&1)
        SLOW_STATUS=$?
        SLOW_SECONDS=$(sed -n 's/^waited \([0-9][0-9]*\)s$/\1/p' <<< "${SLOW_RUN}")
        # the server logs HOLD for each wait it held, so the run did start a
        # wait before the deadline; read whole, as the stub log above
        SLOW_LOG=$(docker logs "${SLOW_ID}" 2>&1)
        SLOW_LOG_STATUS=$?
        # the deadline, plus less than SLOW_AFTER seconds for the start of the
        # command's own node processes on a loaded machine. The message names
        # the session, whose run goes on on the server
        if [[ ${SLOW_STATUS} -eq 4 && "${SLOW_RUN}" == *"did not answer within ${SLOW_TIMEOUT}s"* && "${SLOW_RUN}" == *"OpenCode session: slow"* \
            && -n "${SLOW_SECONDS}" && ${SLOW_SECONDS} -ge ${SLOW_TIMEOUT} && ${SLOW_SECONDS} -lt $(( SLOW_TIMEOUT + SLOW_AFTER )) \
            && ${SLOW_LOG_STATUS} -eq 0 && "${SLOW_LOG}" == *HOLD* ]]; then
            _pass "whole_command_ends_at_its_timeout"
        else
            _fail "whole_command_ends_at_its_timeout" "exit ${SLOW_STATUS} after ${SLOW_SECONDS}s: ${SLOW_RUN}; server log read with exit ${SLOW_LOG_STATUS}: ${SLOW_LOG: -500}"
        fi
    else
        _fail "whole_command_ends_at_its_timeout" "the server with the slow wait route did not answer: $(stack_logs "${SLOW_ID}" 15)"
    fi
    stack_rm "${SLOW_ID}" || _fail "container_removed_in_the_run" "the server ${SLOW_ID} stays"
fi

# busy_run <name> <seconds> <server settings…>: the OpenCode 2 server of
# tests/opencode-busy-server.cjs with the settings, and one delegation from a
# sandbox to its session «busy», continued with --session, with
# OPENCLAW_OPENCODE_TIMEOUT=<seconds>; leaves the output in BUSY_ANSWER, its
# exit code in BUSY_STATUS and the server log in BUSY_LOG, and fails the case
# when the server does not start. The delegation is timed inside the
# container, as above, and its seconds stand in BUSY_SECONDS
BUSY="${COMPOSE_PROJECT_NAME}-busy"
busy_run() {
    local name="$1" seconds="$2" busy_id
    shift 2
    BUSY_ANSWER=""
    BUSY_STATUS=""
    BUSY_LOG=""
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
    BUSY_ANSWER=$(timeout 600 docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" \
        -e "OPENCLAW_OPENCODE_URL=http://${BUSY}:4096" -e "OPENCLAW_OPENCODE_TIMEOUT=${seconds}" --entrypoint sh "${IMAGE}" \
        -c 'start=$(date +%s); opencode-delegate --session busy "Reply with exactly: pong"; status=$?; echo "waited $(( $(date +%s) - start ))s"; exit ${status}' 2>&1)
    BUSY_STATUS=$?
    BUSY_SECONDS=$(sed -n 's/^waited \([0-9][0-9]*\)s$/\1/p' <<< "${BUSY_ANSWER}")
    # read whole, as the stub log above
    BUSY_LOG=$(docker logs "${busy_id}" 2>&1)
    stack_rm "${busy_id}" || _fail "container_removed_in_the_run" "the server ${busy_id} stays"
    return 0
}

# busy_case <name> <seconds> <server settings…>: busy_run, which passes when
# the answer is «pong» with the session line
busy_case() {
    busy_run "$@" || return 1
    if [[ ${BUSY_STATUS} -eq 0 && "$(head -n 1 <<< "${BUSY_ANSWER}")" == "pong" && "${BUSY_ANSWER}" == *"OpenCode session: busy"* ]]; then
        return 0
    fi
    _fail "$1" "exit ${BUSY_STATUS} after ${BUSY_SECONDS}s: ${BUSY_ANSWER}; server log: ${BUSY_LOG: -600}"
    return 1
}

# the session «busy» still runs an earlier prompt for 4s, which ends with
# «earlier answer»; the continued session answers with the answer to its own
# prompt, with the wait route and, polling the message list, without it
for variant in "continued_busy_session_answers_its_own_prompt|false" "continued_busy_session_without_the_wait_route|true"; do
    if busy_case "${variant%|*}" 600 -e OPENCODE_BUSY_MS=4000 -e "OPENCODE_BUSY_NO_WAIT=${variant#*|}"; then
        # the server logs NO WAIT ROUTE for each wait it answered with 404, and
        # the command asks for its prompt each second while the prompt waits
        # in the inbox for 4s
        if [[ "${variant#*|}" == false && "${BUSY_LOG}" != *"NO WAIT ROUTE"* ]] \
            || [[ "${variant#*|}" == true && "${BUSY_LOG}" == *"NO WAIT ROUTE"* \
                && $(grep -c "REQUEST GET /api/session/busy/message/msg_openclaw" <<< "${BUSY_LOG}") -ge 2 ]]; then
            _pass "${variant%|*}"
        else
            _fail "${variant%|*}" "the wait route or the polling did not match the variant: ${BUSY_LOG: -600}"
        fi
    fi
done

# the run of the prompt ends at once: its answer and its idle message carry
# the millisecond of the prompt, and the command ends with the answer instead
# of waiting for its timeout; half the timeout is left for the start of the
# command's node processes on a loaded machine
QUICK_TIMEOUT=120
if busy_case idle_message_in_the_prompts_millisecond_ends_the_run "${QUICK_TIMEOUT}" -e OPENCODE_BUSY_RUN_MS=0; then
    if [[ -n "${BUSY_SECONDS}" && ${BUSY_SECONDS} -lt $(( QUICK_TIMEOUT / 2 )) ]]; then
        _pass "idle_message_in_the_prompts_millisecond_ends_the_run"
    else
        _fail "idle_message_in_the_prompts_millisecond_ends_the_run" "the answer took ${BUSY_SECONDS}s"
    fi
fi

# another client prompts the session right before this command does, and its
# run ends with «foreign answer» before this prompt is delivered: the command
# prints the answer to its own prompt
if busy_case foreign_prompt_before_ours_gets_its_own_answer 600 -e OPENCODE_BUSY_FOREIGN=true; then
    if [[ "${BUSY_ANSWER}" != *"foreign answer"* ]]; then
        _pass "foreign_prompt_before_ours_gets_its_own_answer"
    else
        _fail "foreign_prompt_before_ours_gets_its_own_answer" "${BUSY_ANSWER}"
    fi
fi

# another client's prompt follows the answer at once, with no idle message
# between, and its run ends with «foreign answer»: the command prints the
# answer to its own prompt
if busy_case prompt_after_ours_does_not_answer_for_it 600 -e OPENCODE_BUSY_FOLLOWER=true; then
    if [[ "${BUSY_ANSWER}" != *"foreign answer"* ]]; then
        _pass "prompt_after_ours_does_not_answer_for_it"
    else
        _fail "prompt_after_ours_does_not_answer_for_it" "${BUSY_ANSWER}"
    fi
fi

# the run answers «interim answer», then gets the result of a child session as
# a synthetic message and goes on to «pong», as OpenCode 2.5.1 stores it: the
# synthetic message belongs to the run, and the command prints «pong»
if busy_case background_result_inside_the_run_is_part_of_it 600 -e OPENCODE_BUSY_BACKGROUND=true; then
    if [[ "${BUSY_ANSWER}" != *"interim answer"* ]]; then
        _pass "background_result_inside_the_run_is_part_of_it"
    else
        _fail "background_result_inside_the_run_is_part_of_it" "${BUSY_ANSWER}"
    fi
fi

# a step of the run fails with an error, the next step answers «pong», and the
# idle message names the outcome succeeded: the command prints «pong» with
# exit 0
if busy_case failed_step_that_recovered_answers 600 -e OPENCODE_BUSY_RECOVERED=true; then
    _pass "failed_step_that_recovered_answers"
fi

# the run of the other client's prompt goes on for twice the timeout, and the
# wait route holds until the session is idle: the command prints the answer to
# its own prompt within half the timeout, as above
if busy_case answer_does_not_wait_for_a_later_prompt "${QUICK_TIMEOUT}" -e OPENCODE_BUSY_FOLLOWER=true -e "OPENCODE_BUSY_FOLLOWER_MS=$(( QUICK_TIMEOUT * 2000 ))"; then
    if [[ "${BUSY_ANSWER}" != *"foreign answer"* && -n "${BUSY_SECONDS}" && ${BUSY_SECONDS} -lt $(( QUICK_TIMEOUT / 2 )) ]]; then
        _pass "answer_does_not_wait_for_a_later_prompt"
    else
        _fail "answer_does_not_wait_for_a_later_prompt" "after ${BUSY_SECONDS}s: ${BUSY_ANSWER}"
    fi
fi

# the run of the prompt stores 150 assistant messages, more than one page of
# the message list holds: the command follows the cursor back to its prompt
if busy_case long_run_answer_is_found_across_pages 600 -e OPENCODE_BUSY_STEPS=150; then
    if [[ "${BUSY_LOG}" == *"cursor="* ]]; then
        _pass "long_run_answer_is_found_across_pages"
    else
        _fail "long_run_answer_is_found_across_pages" "no page was asked for by its cursor: ${BUSY_LOG: -600}"
    fi
fi

# the same server answering GET /api/info only after 12s: the command waits
# for the answer within its timeout and takes the API of OpenCode 2
if busy_case late_version_answer_is_waited_for 60 -e OPENCODE_BUSY_INFO_DELAY_MS=12000; then
    _pass "late_version_answer_is_waited_for"
fi

# the same server answering GET /api/info with 502, as a proxy does while the
# server restarts: the API generation stays unknown, so the command ends with
# exit 5 and the status named and sends no request to the routes of OpenCode 1
if busy_run failed_version_answer_is_named 60 -e OPENCODE_BUSY_INFO_STATUS=502; then
    if [[ ${BUSY_STATUS} -eq 5 && "${BUSY_ANSWER}" == *"OpenCode answered HTTP 502 on GET /api/info"* ]] \
        && grep -q "REQUEST GET /api/info" <<< "${BUSY_LOG}" && ! grep -q -E "REQUEST [A-Z]+ /session" <<< "${BUSY_LOG}"; then
        _pass "failed_version_answer_is_named"
    else
        _fail "failed_version_answer_is_named" "exit ${BUSY_STATUS}: ${BUSY_ANSWER}; server log: ${BUSY_LOG: -600}"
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

echo ""
echo "==> OpenCode delegation contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
