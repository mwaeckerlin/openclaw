#!/usr/bin/env bash
# State migration contract: the gateway starts on the state volume an older
# OpenClaw release wrote, with an agent that has held a conversation, and
# keeps that conversation.
#
#   - for each former release, its gateway image writes a configuration and
#     holds one agent turn against a recording model endpoint on a fresh
#     volume; the gateway image then starts on that volume, migrates the
#     state and answers /healthz
#   - the migrated state still holds the agent's session
#   - neither the configuration nor its backups on the volume carry the token
#   - a restart on the migrated volume does not migrate again
#
# The former releases are the ones this image shipped: 2026.6.9 of
# alpine/openclaw up to 1.1.1, and 2026.9.6 of openclaw/openclaw from 1.1.2.
#
# Tests the gateway built from this checkout under the private tag of its
# stack, or the image given as the argument.
# Usage: tests/state-migration.sh [<image>]

set -uo pipefail
cd "$(dirname "$0")/.."

source tests/stack.sh
stack_use openclaw-state-migration-test
SOURCE="${1:-the gateway of this checkout}"
# the tag of this run, built from this checkout or from the argument
IMAGE="${OPENCLAW_E2E_GATEWAY_IMAGE}"
FORMER_RELEASES=(alpine/openclaw:2026.6.9 openclaw/openclaw:2026.9.6)
# OPENCLAW_E2E_MIGRATION_RELEASES names former releases by their version,
# such as 2026.9.6, for a range of the pipeline (package.json); without it
# every former release runs
if [[ -n "${OPENCLAW_E2E_MIGRATION_RELEASES:-}" ]]; then
    SELECTED_RELEASES=()
    for wanted in ${OPENCLAW_E2E_MIGRATION_RELEASES//,/ }; do
        match=""
        for former in "${FORMER_RELEASES[@]}"; do
            [[ "${former##*:}" == "${wanted}" ]] && match="${former}"
        done
        if [[ -z "${match}" ]]; then
            echo "OPENCLAW_E2E_MIGRATION_RELEASES names ${wanted}, which is none of the former releases ${FORMER_RELEASES[*]}" >&2
            exit 2
        fi
        if [[ " ${SELECTED_RELEASES[*]} " == *" ${match} "* ]]; then
            echo "OPENCLAW_E2E_MIGRATION_RELEASES names ${wanted} twice; each former release runs once" >&2
            exit 2
        fi
        SELECTED_RELEASES+=("${match}")
    done
    if [[ ${#SELECTED_RELEASES[@]} -eq 0 ]]; then
        echo "OPENCLAW_E2E_MIGRATION_RELEASES is '${OPENCLAW_E2E_MIGRATION_RELEASES}' and names no former release" >&2
        exit 2
    fi
    FORMER_RELEASES=("${SELECTED_RELEASES[@]}")
fi
PREFIX="${COMPOSE_PROJECT_NAME}"
NETWORK="${PREFIX}-network"
STUB="${PREFIX}-stub"
PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

stack_down || exit 1
stack_trap stack_cleanup

# the gateway of this runner has no network, so the doctor cannot install
# DuckDuckGo from npm and would wait for three attempts on each start
BASE_ENV=(
    -e OPENCLAW_GATEWAY_TOKEN=test-token
    -e "OPENCLAW_SANDBOX_SSH_PRIVATE_KEY=-----BEGIN OPENSSH PRIVATE KEY-----\ntest\n-----END OPENSSH PRIVATE KEY-----"
    -e OPENCLAW_DUCKDUCKGO_ENABLED=false
)

# wait_healthy: <container> — until the gateway answers /healthz or stops;
# the migration of an old state takes minutes
wait_healthy() {
    for _ in $(seq 1 200); do
        if docker exec "$1" node -e "fetch('http://127.0.0.1:18789/healthz').then((r)=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" 2>/dev/null; then
            return 0
        fi
        if [[ "$(docker inspect --format '{{.State.Running}}' "$1" 2>/dev/null)" != "true" ]]; then
            return 1
        fi
        sleep 3
    done
    return 1
}

echo "==> State migration contract: ${SOURCE}, from ${FORMER_RELEASES[*]}"

if [[ $# -gt 0 ]] && ! docker image inspect "$1" >/dev/null 2>&1; then
    _fail "image_present" "$1 is not built — run npm run build first"
else
    stack_product openclaw-gateway "$@" || exit 1
    stack_network "${NETWORK}" || exit 1
    stack_container run -d "${STACK_LABELS[@]}" --name "${STUB}" --network "${NETWORK}" --entrypoint node "${IMAGE}" -e "$(cat tests/openai-stub.cjs)" || exit 1

    # the configuration the former release runs with: its agent answers with
    # the model of the recording endpoint
    FORMER_CONFIG="{\"models\":{\"providers\":{\"litellm\":{\"baseUrl\":\"http://${STUB}:4000/v1\",\"api\":\"openai-completions\",\"apiKey\":\"stub-key\",\"models\":[{\"id\":\"stub-model\",\"name\":\"stub-model\"}]}}},\"agents\":{\"defaults\":{\"model\":{\"primary\":\"litellm/stub-model\"}}}}"

    for FORMER in "${FORMER_RELEASES[@]}"; do
        RELEASE="${FORMER##*:}"
        NAME="${PREFIX}-${RELEASE}"
        VOLUME="${PREFIX}-${RELEASE}"
        docker image inspect "${FORMER}" >/dev/null 2>&1 || docker pull --quiet "${FORMER}" >/dev/null

        # the former release writes its state: configuration, then one agent turn
        if ! stack_volume "${VOLUME}"; then
            _fail "state_of_${RELEASE}_written" "the volume ${VOLUME} could not be created as this run's"
            continue
        fi
        if ! WRITTEN=$(docker run --rm "${STACK_LABELS[@]}" -v "${VOLUME}:/home/node/.openclaw" --entrypoint node "${FORMER}" \
            -e "require('fs').writeFileSync(require('os').homedir() + '/.openclaw/openclaw.json', process.argv[1])" "${FORMER_CONFIG}" 2>&1); then
            _fail "state_of_${RELEASE}_written" "the former release could not write its configuration: $(echo "${WRITTEN}" | tail -n 5)"
            continue
        fi
        TURN=$(docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" -v "${VOLUME}:/home/node/.openclaw" --entrypoint node "${FORMER}" \
            openclaw.mjs agent --local --agent main --message "Reply with exactly: pong" --json 2>&1)
        TURN_STATUS=$?
        SESSIONS_BEFORE=$(docker run --rm "${STACK_LABELS[@]}" --network none -v "${VOLUME}:/home/node/.openclaw" --entrypoint node "${FORMER}" \
            openclaw.mjs sessions --json 2>&1)
        SESSIONS_BEFORE_STATUS=$?
        if [[ ${TURN_STATUS} -ne 0 || ${SESSIONS_BEFORE_STATUS} -ne 0 || "${TURN}" != *pong* || "${SESSIONS_BEFORE}" != *agent:main* ]]; then
            _fail "state_of_${RELEASE}_written" "the former release held no agent turn (exit ${TURN_STATUS}): $(echo "${TURN}" | tail -n 10) — sessions (exit ${SESSIONS_BEFORE_STATUS}): $(echo "${SESSIONS_BEFORE}" | tail -n 5)"
            continue
        fi

        # the gateway image starts on the state of the former release
        NAME_ID=""
        if stack_container run -d "${STACK_LABELS[@]}" --name "${NAME}" --network none -v "${VOLUME}:/home/node/.openclaw" "${BASE_ENV[@]}" "${IMAGE}" \
            && NAME_ID="${STACK_CONTAINER}" && wait_healthy "${NAME_ID}"; then
            _pass "state_of_${RELEASE}_migrated"
        else
            _fail "state_of_${RELEASE}_migrated" "$(stack_logs "${NAME_ID}" 30)"
            continue
        fi

        SESSIONS_AFTER=$(docker exec "${NAME_ID}" node openclaw.mjs sessions --json 2>&1)
        SESSIONS_AFTER_STATUS=$?
        if [[ ${SESSIONS_AFTER_STATUS} -eq 0 && "${SESSIONS_AFTER}" == *agent:main* ]]; then
            _pass "session_of_${RELEASE}_kept"
        else
            _fail "session_of_${RELEASE}_kept" "exit ${SESSIONS_AFTER_STATUS}: $(echo "${SESSIONS_AFTER}" | tail -n 10)"
        fi

        # the migration rewrites openclaw.json and keeps a backup of it
        STORED=$(docker exec "${NAME_ID}" sh -c 'cat "$HOME"/.openclaw/openclaw.json*' 2>&1)
        STORED_STATUS=$?
        if [[ ${STORED_STATUS} -eq 0 && "${STORED}" != *test-token* && "${STORED}" == *'${OPENCLAW_GATEWAY_TOKEN}'* ]]; then
            _pass "no_token_after_migration_of_${RELEASE}"
        elif [[ ${STORED_STATUS} -ne 0 ]]; then
            _fail "no_token_after_migration_of_${RELEASE}" "openclaw.json or its backup could not be read (exit ${STORED_STATUS}): $(tail -n 3 <<< "${STORED}")"
        else
            _fail "no_token_after_migration_of_${RELEASE}" "openclaw.json or its backup holds the token or lacks its placeholder"
        fi

        # the log is read whole before it is searched: under pipefail, a grep
        # that stops at its first hit fails the docker logs that still writes
        HEALTHY=""
        LOG=""
        LOG_STATUS=1
        if docker restart "${NAME_ID}" >/dev/null; then
            wait_healthy "${NAME_ID}" && HEALTHY=yes
            LOG=$(docker logs "${NAME_ID}" 2>&1)
            LOG_STATUS=$?
        fi
        if [[ -n "${HEALTHY}" && ${LOG_STATUS} -eq 0 && "${LOG}" == *"state already migrated"* ]]; then
            _pass "restart_after_${RELEASE}_without_migration"
        else
            _fail "restart_after_${RELEASE}_without_migration" "log read with exit ${LOG_STATUS}: $(grep -A6 -E 'Migrating OpenClaw State|state (already )?migrated|WARN: openclaw doctor' <<<"${LOG}")"
        fi
        stack_rm "${NAME_ID}" || _fail "container_removed_in_the_run" "the gateway ${NAME_ID} stays"
    done
fi

echo ""
echo "==> State migration contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
