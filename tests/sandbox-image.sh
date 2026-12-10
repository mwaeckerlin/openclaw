#!/usr/bin/env bash
# Sandbox image contract: the sandbox starts on its workspace volume, every
# time, and installs the skills it ships into the workspaces.
#
#   - every skill the image ships lies in a directory of its own under
#     /app/skills with its SKILL.md, the MCP gateway, GitHub and Gitea skills included
#   - the sandbox starts on a fresh volume, mounted as in the stack (the
#     workspace volume on the home directory, the media volume below it),
#     installs the skills into the workspaces and starts sshd; a second start
#     on the same, now filled, volumes does the same
#   - on a volume whose workspaces/skills is a link to the image's /app/skills,
#     the sandbox starts, writes the skills into a real directory on the
#     volume and leaves the image's skills untouched
#   - an SSH session of the agent's user, as the gateway opens one, gets the
#     address of every MCP server that is set (MCP_GITHUB_URL, MCP_GITEA_URL,
#     MCP_GITLAB_URL) and no variable for one that is unset or empty
#
# Tests the sandbox built from this checkout under the private tag of its
# stack, or the image given as the argument.
# Usage: tests/sandbox-image.sh [<image>]

set -uo pipefail
cd "$(dirname "$0")/.."

source tests/stack.sh
stack_use openclaw-sandbox-image-test
SOURCE="${1:-the sandbox of this checkout}"
# the tag of this run, built from this checkout or from the argument
IMAGE="${OPENCLAW_E2E_SANDBOX_IMAGE}"
PREFIX="${COMPOSE_PROJECT_NAME}"
HOME_DIR="/home/somebody"
MCP_SKILLS=(openclaw-mcp-gateway mcp-github mcp-gitea)
SANDBOX_ID=""
PASS=0
FAIL=0
declare -a FAILED_NAMES
declare -a VOLUMES=("${PREFIX}-workspace" "${PREFIX}-media" "${PREFIX}-linked" "${PREFIX}-mcp" "${PREFIX}-mcp-unset")

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

stack_down || exit 1
WORK="$(mktemp -d)"
cleanup() {
    rm -rf "${WORK}"
    stack_cleanup
}
stack_trap cleanup

# the key pair the test logs in with, as the gateway logs in with its own
ssh-keygen -q -t ed25519 -N "" -C sandbox-test -f "${WORK}/key"
KEY_ENV=(-e "OPENCLAW_SANDBOX_SSH_PUBLIC_KEY=$(cat "${WORK}/key.pub")")

# in_image: <command…> — run a command in a throwaway container of the image
in_image() { docker run --rm "${STACK_LABELS[@]}" --network none --entrypoint sh "${IMAGE}" -c "$*"; }

# start_sandbox: <name> <workspace volume> [<media volume> [<docker run
# option>…]] — start the sandbox and wait until sshd runs; SANDBOX_ID is the
# container this run created, empty when it created none; fails when the
# container was not created or the entrypoint ends first
start_sandbox() {
    local name="$1" workspace="$2" media="${3:-}"
    shift $(($# < 3 ? $# : 3))
    SANDBOX_ID=""
    stack_container run -d "${STACK_LABELS[@]}" --name "${name}" --network none "${KEY_ENV[@]}" "$@" \
        -v "${workspace}:${HOME_DIR}" ${media:+-v "${media}:${HOME_DIR}/workspaces/media"} \
        "${IMAGE}" || return 1
    SANDBOX_ID="${STACK_CONTAINER}"
    local running log
    for _ in $(seq 1 60); do
        # an inspect or a log read that fails observes nothing, so the start is
        # not accepted on what it printed
        running=$(docker inspect --format '{{.State.Running}}' "${SANDBOX_ID}" 2>/dev/null) || return 1
        [[ "${running}" == "true" ]] || return 1
        # the log is read whole before it is searched: under pipefail, a grep
        # that stops at its first hit fails the docker logs that still writes
        log=$(docker logs "${SANDBOX_ID}" 2>&1) || return 1
        if [[ "${log}" == *"Starting SSH Daemon"* ]]; then
            sleep 2
            running=$(docker inspect --format '{{.State.Running}}' "${SANDBOX_ID}" 2>/dev/null) || return 1
            [[ "${running}" == "true" ]]
            return
        fi
        sleep 1
    done
    return 1
}

# remove_sandbox: removes the sandbox start_sandbox created, when it created one
remove_sandbox() {
    [[ -z "${SANDBOX_ID}" ]] || stack_rm "${SANDBOX_ID}" || _fail "container_removed_in_the_run" "the sandbox ${SANDBOX_ID} stays"
}

# session_env: <container> — the environment of an SSH session of the agent's
# user, logged in with the key of this test as the gateway logs in
session_env() {
    docker exec -i "$1" sh -c 'cat > /root/agent-key && chmod 600 /root/agent-key' < "${WORK}/key" || return 1
    # sshd logs no line when it listens: the login is tried again for at most
    # thirty seconds, enough for a loaded machine
    for _ in $(seq 1 30); do
        docker exec "$1" ssh -i /root/agent-key -o BatchMode=yes -o StrictHostKeyChecking=no \
            -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR somebody@127.0.0.1 env && return 0
        sleep 1
    done
    return 1
}

# skills_installed: <container> — every skill of the image has its SKILL.md in
# the volume's workspaces/skills, which is a real directory
skills_installed() {
    docker exec "$1" bash -c '
        dir='"${HOME_DIR}"'/workspaces/skills
        [ -d "$dir" ] && [ ! -L "$dir" ] || { echo "$dir is no directory"; exit 1; }
        for skill in /app/skills/*/; do
            name=$(basename "$skill")
            [ -f "$dir/$name/SKILL.md" ] || { echo "$name missing in $dir"; exit 1; }
        done'
}

echo "==> Sandbox image contract: ${SOURCE}"

if [[ $# -gt 0 ]] && ! docker image inspect "$1" >/dev/null 2>&1; then
    _fail "image_present" "$1 is not built — run npm run build first"
else
    stack_product openclaw-sandbox "$@" || exit 1
    for volume in "${VOLUMES[@]}"; do
        stack_volume "${volume}" || exit 1
    done
    # every skill in a directory of its own; a SKILL.md directly in /app/skills
    # is one copied over the other; the listing ends with 0
    SHIPPED=$(in_image 'for skill in /app/skills/*/; do [ -f "$skill/SKILL.md" ] && basename "$skill"; done; [ -e /app/skills/SKILL.md ] && echo STRAY; exit 0')
    SHIPPED_STATUS=$?
    MISSING=""
    for skill in "${MCP_SKILLS[@]}"; do
        echo "${SHIPPED}" | grep -qx "${skill}" || MISSING="${MISSING} ${skill}"
    done
    if [[ ${SHIPPED_STATUS} -eq 0 && -z "${MISSING}" && "${SHIPPED}" != *STRAY* ]]; then
        _pass "skills_in_image"
    else
        _fail "skills_in_image" "exit ${SHIPPED_STATUS}; missing:${MISSING:- none}; shipped: $(echo "${SHIPPED}" | tr '\n' ' ')"
    fi

    # first and second start on the volumes as the stack mounts them
    if start_sandbox "${PREFIX}-first" "${PREFIX}-workspace" "${PREFIX}-media" \
        && OUT=$(skills_installed "${SANDBOX_ID}"); then
        _pass "first_start_installs_skills"
    else
        _fail "first_start_installs_skills" "${OUT:-} $(stack_logs "${SANDBOX_ID}")"
    fi
    remove_sandbox
    if start_sandbox "${PREFIX}-second" "${PREFIX}-workspace" "${PREFIX}-media" \
        && OUT=$(skills_installed "${SANDBOX_ID}"); then
        _pass "second_start_on_filled_volume"
    else
        _fail "second_start_on_filled_volume" "${OUT:-} $(stack_logs "${SANDBOX_ID}")"
    fi
    remove_sandbox

    # a volume whose skills directory is a link to the image's skills
    OUT=""
    if ! OUT=$(docker run --rm "${STACK_LABELS[@]}" --network none -v "${PREFIX}-linked:${HOME_DIR}" --entrypoint sh "${IMAGE}" \
        -c "mkdir -p ${HOME_DIR}/workspaces && ln -s /app/skills ${HOME_DIR}/workspaces/skills" 2>&1); then
        _fail "linked_skills_directory" "the link could not be written: ${OUT}"
    elif start_sandbox "${PREFIX}-linked" "${PREFIX}-linked" \
        && OUT=$(skills_installed "${SANDBOX_ID}") \
        && OUT=$(docker exec "${SANDBOX_ID}" bash -c 'for skill in /app/skills/*/; do [ -f "$skill/SKILL.md" ] || { echo "image skill $skill emptied"; exit 1; }; done'); then
        _pass "linked_skills_directory"
    else
        _fail "linked_skills_directory" "${OUT:-} $(stack_logs "${SANDBOX_ID}")"
    fi

    # every MCP address that is set reaches the agent's SSH session
    OUT=""
    if start_sandbox "${PREFIX}-mcp" "${PREFIX}-mcp" "" -e MCP_GITHUB_URL=http://mcp-github:4000 \
            -e MCP_GITEA_URL=http://mcp-gitea:4000 -e MCP_GITLAB_URL=http://mcp-gitlab:4000 \
        && OUT=$(session_env "${SANDBOX_ID}") \
        && grep -qx 'MCP_GITHUB_URL=http://mcp-github:4000' <<< "${OUT}" \
        && grep -qx 'MCP_GITEA_URL=http://mcp-gitea:4000' <<< "${OUT}" \
        && grep -qx 'MCP_GITLAB_URL=http://mcp-gitlab:4000' <<< "${OUT}"; then
        _pass "mcp_urls_reach_the_ssh_session"
    else
        _fail "mcp_urls_reach_the_ssh_session" "session: $(grep '^MCP_' <<< "${OUT}" | tr '\n' ' ') $(stack_logs "${SANDBOX_ID}")"
    fi
    remove_sandbox

    # an empty and an unset address register no server; the GitHub address
    # shows that the session carries what is set
    OUT=""
    if start_sandbox "${PREFIX}-mcp-unset" "${PREFIX}-mcp-unset" "" -e MCP_GITHUB_URL=http://mcp-github:4000 -e MCP_GITEA_URL= \
        && OUT=$(session_env "${SANDBOX_ID}") \
        && grep -qx 'MCP_GITHUB_URL=http://mcp-github:4000' <<< "${OUT}" \
        && ! grep -q '^MCP_GITEA_URL=' <<< "${OUT}" \
        && ! grep -q '^MCP_GITLAB_URL=' <<< "${OUT}"; then
        _pass "unset_mcp_urls_stay_out_of_the_ssh_session"
    else
        _fail "unset_mcp_urls_stay_out_of_the_ssh_session" "session: $(grep '^MCP_' <<< "${OUT}" | tr '\n' ' ') $(stack_logs "${SANDBOX_ID}")"
    fi
fi

echo ""
echo "==> Sandbox image contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
