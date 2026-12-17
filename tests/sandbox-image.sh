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
#   - on a volume whose ~/.ssh is a link to /root, the sandbox stops with a
#     message before sshd starts and changes nothing in /root
#   - with OPENCLAW_WORKSPACE_GID=500, on a volume whose ~/workspaces, created
#     by root, holds a file of uid 33 and a scope folder that lost the group's
#     access with a file of uid 1001 in it, the sandbox starts, installs the
#     skills, shares the scope folder, and both files keep owner, group and mode
#   - an SSH session of the agent's user, as the gateway opens one, gets the
#     address of every MCP server that is set (MCP_GITHUB_URL, MCP_GITEA_URL,
#     MCP_GITLAB_URL) and no variable for one that is unset or empty
#   - an SSH session of the agent's user runs with the umask of OPENCLAW_UMASK,
#     0007, and with the umask of the image without it; a value that is no
#     octal umask stops the sandbox before sshd starts
#   - through openclaw-ssh-session, with and without OPENCLAW_UMASK, a command
#     with quotes gets its binary input unchanged and ends with its own exit
#     status, sftp and scp transfer a file unchanged, and the session has no
#     SSH_ORIGINAL_COMMAND; a file the write or create command of OpenClaw's
#     file tools creates gets mode 660 under 0007 and keeps 600 without it, a
#     file they overwrite keeps its mode, create on an existing file ends with
#     17, and a folder on the way that became a link leaves every file as it is
#   - with OPENCLAW_WORKSPACE_GID=500 the agent's user is in group 500, and
#     before every command of an SSH session ~/workspaces and the folder of
#     each scope in it have group 500 and mode 2770, also after the group lost
#     its write access, and the files in a scope folder are open to the group;
#     staging folders and ~/.ssh keep mode 700 and the agent's group; without
#     the setting nothing changes, and a value that is no group id, or the id
#     of a group of the image, stops the sandbox before sshd starts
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
declare -a VOLUMES=("${PREFIX}-workspace" "${PREFIX}-media" "${PREFIX}-linked" "${PREFIX}-mcp" "${PREFIX}-mcp-unset" "${PREFIX}-umask" "${PREFIX}-umask-default" "${PREFIX}-workspace-gid" "${PREFIX}-workspace-gid-default" "${PREFIX}-planted" "${PREFIX}-foreign")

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

# session: <container> <command> — runs the command in an SSH session of the
# agent's user, logged in with the key of this test as the gateway logs in
session() {
    docker exec -i "$1" sh -c 'cat > /root/agent-key && chmod 600 /root/agent-key' < "${WORK}/key" || return 1
    # sshd logs no line when it listens: the login is tried again for at most
    # thirty seconds, enough for a loaded machine
    for _ in $(seq 1 30); do
        docker exec "$1" ssh -i /root/agent-key -o BatchMode=yes -o StrictHostKeyChecking=no \
            -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR somebody@127.0.0.1 "$2" && return 0
        sleep 1
    done
    return 1
}

# session_env: <container> — the environment of an SSH session of the agent's user
session_env() { session "$1" env; }

# UMASK_PROBE: in the home of the agent's user, the umask of the session, then
# mode and owner of a folder and of a file in it that the session creates
UMASK_PROBE='umask && mkdir -p umask-probe/folder && echo probe > umask-probe/folder/file && stat -c "%a %U:%G" umask-probe/folder umask-probe/folder/file'

# SCOPE_SETUP: in the home of the agent's user, the folders as OpenClaw leaves
# them: ~/workspaces and the folder of a scope with mode 700, a copied file
# with mode 600, and a staging folder of a new scope with mode 700
SCOPE_SETUP='mkdir -m 700 workspaces workspaces/openclaw-ssh-probe workspaces/openclaw-ssh-probe.bootstrap-probe && mkdir workspaces/openclaw-ssh-probe/workspace && echo copied > workspaces/openclaw-ssh-probe/workspace/copied.txt && chmod 600 workspaces/openclaw-ssh-probe/workspace/copied.txt'
# SCOPE_PROBE: the groups of the session, then mode and group id of each folder
# and file of SCOPE_SETUP and of ~/.ssh
SCOPE_PROBE='id -G && cd workspaces && stat -c "%a %g %n" . openclaw-ssh-probe openclaw-ssh-probe/workspace openclaw-ssh-probe/workspace/copied.txt openclaw-ssh-probe.bootstrap-probe ../.ssh'
# SCOPE_STRIP: takes the write access of the group from ~/workspaces and from
# the folder of the scope, as OpenClaw does when it starts using a scope
SCOPE_STRIP='chmod g-w workspaces workspaces/openclaw-ssh-probe'

# every byte value once, the data the probes below send through SSH
for byte in $(seq 0 255); do printf "\\$(printf '%03o' "${byte}")"; done > "${WORK}/bytes"
# QUOTED_COMMAND: a command with quotes that prints its words, then its
# standard input, and ends with 7; EXPECTED is what it writes for WORK/bytes
QUOTED_COMMAND=$'printf \'%s|\' "a b" \'c"d\'; cat; exit 7'
printf '%s' 'a b|c"d|' > "${WORK}/expected"
cat "${WORK}/bytes" >> "${WORK}/expected"
SSH_OPTS=(-i /root/agent-key -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

# ssh_raw: <container> <command> — one SSH session of the agent's user, after a
# session that copied the key, with the standard input and output of this call
# and the exit status of the command
ssh_raw() { docker exec -i "$1" ssh "${SSH_OPTS[@]}" somebody@127.0.0.1 "$2"; }

# quote: <word> — the word in single quotes, as OpenClaw quotes the words of a
# remote command
quote() {
    local single="'" escaped="'\"'\"'"
    printf "'%s'" "${1//"${single}"/"${escaped}"}"
}

# fs_command: <container> <write|create> <folder below the home> <name> <mkdir>
# — a command of the form OpenClaw's file tools send, whose script writes its
# standard input to the file as they do: a new file with mode 600, an existing
# one with its mode, create ends with 17 on an existing file, mkdir 1 creates
# the folder; after it writes swapped.txt, the script moves the folder away
# and puts a link to the folder outside in its place, after status.txt it ends
# with 5, and after sigign.txt it prints the signals it ignores
FS_SCRIPT=$'set -eu\numask 077\nif [ "$5" = 1 ]; then mkdir -p "$2/$3"; fi\nif [ "$1" = create ]; then set -C; fi\ncat > "$2/$3/$4" || exit 17\nif [ "$4" = swapped.txt ]; then mv "$2/$3" "$2/$3-moved"; ln -s outside "$2/$3"; fi\nif [ "$4" = status.txt ]; then exit 5; fi\nif [ "$4" = sigign.txt ]; then grep \'^SigIgn\' /proc/self/status; fi'
fs_command() {
    ssh_raw "$1" "$(quote /bin/sh) $(quote -c) $(quote "${FS_SCRIPT}") $(quote openclaw-sandbox-fs) $(quote "$2") $(quote "${HOME_DIR}") $(quote "$3") $(quote "$4") $(quote "$5")"
}

# session_probes: <container> <tag> — a command with quotes, binary input and
# its exit status, an sftp and an scp transfer, each through SSH as the
# agent's user; then the file tool commands write new.txt, overwrite old.txt
# (mode 600), create created.txt, try to create old.txt again, and write
# swapped.txt into the folder swap, which they replace with a link to the
# folder outside, where a swapped.txt with mode 600 lies; a write of a new
# status.txt ends with 5, a write of a new bytes.bin gets every byte value,
# and a write over the existing sigign.txt reports the ignored signals, which
# must be those of a plain session; prints one line per step, then the modes
# and the contents
session_probes() {
    local out="${WORK}/out-$2" status plain tool
    ssh_raw "$1" "${QUOTED_COMMAND}" < "${WORK}/bytes" > "${out}"
    status=$?
    echo "exec exit ${status} $(cmp -s "${out}" "${WORK}/expected" && echo same || echo differs)"
    docker exec -i "$1" sh -c 'cat > /root/bytes' < "${WORK}/bytes" || echo "copy into the container failed"
    docker exec -i "$1" sftp "${SSH_OPTS[@]}" -b - somebody@127.0.0.1 > /dev/null <<< $'put /root/bytes sftp-probe\nget sftp-probe /root/sftp-back'
    status=$?
    echo "sftp exit ${status} $(docker exec "$1" cmp /root/bytes /root/sftp-back > /dev/null 2>&1 && echo same || echo differs)"
    docker exec "$1" scp "${SSH_OPTS[@]}" /root/bytes somebody@127.0.0.1:scp-probe > /dev/null
    status=$?
    echo "scp exit ${status} $(docker exec "$1" cmp /root/bytes "${HOME_DIR}/scp-probe" > /dev/null 2>&1 && echo same || echo differs)"
    echo "SSH_ORIGINAL_COMMAND in the session: $(ssh_raw "$1" env < /dev/null | grep -c '^SSH_ORIGINAL_COMMAND=')"
    session "$1" 'mkdir -p filetool-probe/outside && echo old > filetool-probe/old.txt && chmod 600 filetool-probe/old.txt && echo outside > filetool-probe/outside/swapped.txt && chmod 600 filetool-probe/outside/swapped.txt && echo sig > filetool-probe/sigign.txt && chmod 600 filetool-probe/sigign.txt' > /dev/null \
        || echo "setup of filetool-probe failed"
    fs_command "$1" write filetool-probe new.txt 0 <<< new
    echo "write new.txt exit $?"
    fs_command "$1" write filetool-probe old.txt 0 <<< changed
    echo "write old.txt exit $?"
    fs_command "$1" create filetool-probe created.txt 0 <<< created
    echo "create created.txt exit $?"
    fs_command "$1" create filetool-probe old.txt 0 <<< again 2> /dev/null
    echo "create old.txt exit $?"
    fs_command "$1" write filetool-probe/swap swapped.txt 1 <<< swapped
    echo "write swap/swapped.txt exit $?"
    fs_command "$1" write filetool-probe status.txt 0 <<< status
    echo "write status.txt exit $?"
    fs_command "$1" write filetool-probe bytes.bin 0 < "${WORK}/bytes"
    status=$?
    echo "write bytes.bin exit ${status} $(docker exec "$1" cmp /root/bytes "${HOME_DIR}/filetool-probe/bytes.bin" > /dev/null 2>&1 && echo same || echo differs)"
    plain=$(ssh_raw "$1" "grep '^SigIgn' /proc/self/status" < /dev/null)
    tool=$(fs_command "$1" write filetool-probe sigign.txt 0 <<< again)
    if [[ -n "${plain}" && "${tool}" == "${plain}" ]]; then
        echo "SigIgn of a write over an existing file as in a plain session"
    else
        echo "SigIgn of a write over an existing file: ${tool:-none}, of a plain session: ${plain:-none}"
    fi
    docker exec "$1" sh -c 'cd "$1" && stat -c "%a %n" new.txt old.txt created.txt status.txt bytes.bin sigign.txt outside/swapped.txt swap-moved/swapped.txt && cat new.txt old.txt created.txt status.txt outside/swapped.txt' \
        probe "${HOME_DIR}/filetool-probe" 2>&1
}
# FILE_STEPS: the exit status of each file tool command and the checks of the
# bytes and the ignored signals, the same with and without OPENCLAW_UMASK;
# FILE_CONTENTS: what new.txt, old.txt, created.txt, status.txt and
# outside/swapped.txt hold afterwards
FILE_STEPS=$'write new.txt exit 0\nwrite old.txt exit 0\ncreate created.txt exit 0\ncreate old.txt exit 17\nwrite swap/swapped.txt exit 0\nwrite status.txt exit 5\nwrite bytes.bin exit 0 same\nSigIgn of a write over an existing file as in a plain session'
FILE_CONTENTS=$'new\nchanged\ncreated\nstatus\noutside'
PASS_THROUGH=$'exec exit 7 same\nsftp exit 0 same\nscp exit 0 same\nSSH_ORIGINAL_COMMAND in the session: 0'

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

    # a writer of the home put a link to /root in place of ~/.ssh: the
    # entrypoint follows no link as root, stops with a message, and nothing in
    # /root changes; docker diff of the stopped container lists no change of
    # /root or anything in it
    OUT=""
    if ! OUT=$(docker run --rm "${STACK_LABELS[@]}" --network none -v "${PREFIX}-planted:${HOME_DIR}" --entrypoint sh "${IMAGE}" \
        -c "rm -rf ${HOME_DIR}/.ssh && ln -s /root ${HOME_DIR}/.ssh" 2>&1); then
        _fail "planted_link_leaves_its_target_unchanged" "the link could not be written: ${OUT}"
    elif start_sandbox "${PREFIX}-planted" "${PREFIX}-planted"; then
        _fail "planted_link_leaves_its_target_unchanged" "sshd started; changes: $(docker diff "${SANDBOX_ID}" 2>&1 | tr '\n' ' ')"
    elif [[ -z "${SANDBOX_ID}" ]]; then
        _fail "planted_link_leaves_its_target_unchanged" "the container was not created"
    else
        EXIT=$(docker inspect --format '{{.State.Running}} {{.State.ExitCode}}' "${SANDBOX_ID}" 2>&1)
        LOG=$(docker logs "${SANDBOX_ID}" 2>&1)
        if ! CHANGES=$(docker diff "${SANDBOX_ID}" 2>&1); then
            _fail "planted_link_leaves_its_target_unchanged" "docker diff failed: ${CHANGES}"
        elif [[ "${EXIT}" =~ ^false\ [1-9][0-9]*$ && "${LOG}" == *"${HOME_DIR}/.ssh is no folder"* ]] \
            && ! grep -qE '^[ACD] /root(/|$)' <<< "${CHANGES}"; then
            _pass "planted_link_leaves_its_target_unchanged"
        else
            _fail "planted_link_leaves_its_target_unchanged" "state and exit code: ${EXIT}; changes: $(tr '\n' ' ' <<< "${CHANGES}"); log: ${LOG}"
        fi
    fi
    remove_sandbox

    # files other members of the group wrote, such as Nextcloud with uid 33
    # into ~/workspaces, which root created as Docker does for a mount, and
    # uid 1001 into the folder of a scope that has lost the group's access, as
    # OpenClaw leaves it: with OPENCLAW_WORKSPACE_GID=500 the sandbox starts,
    # gives ~/workspaces to the agent's user, installs the skills there,
    # shares the agent's scope folders, and leaves both files as they are
    FOREIGN_SCOPE="${HOME_DIR}/workspaces/openclaw-ssh-foreign"
    OUT=""
    if ! OUT=$(docker run --rm "${STACK_LABELS[@]}" --network none -v "${PREFIX}-foreign:${HOME_DIR}" --entrypoint sh "${IMAGE}" \
        -c "mkdir -p ${FOREIGN_SCOPE}/workspace && echo nextcloud > ${HOME_DIR}/workspaces/nextcloud.txt && chown 33:500 ${HOME_DIR}/workspaces/nextcloud.txt && echo foreign > ${FOREIGN_SCOPE}/workspace/foreign.txt && chown 1001:500 ${FOREIGN_SCOPE}/workspace/foreign.txt && chmod 0640 ${FOREIGN_SCOPE}/workspace/foreign.txt && chown 1000:1000 ${FOREIGN_SCOPE} ${FOREIGN_SCOPE}/workspace && chmod 0700 ${FOREIGN_SCOPE} ${FOREIGN_SCOPE}/workspace" 2>&1); then
        _fail "file_of_another_owner_keeps_its_owner" "the files could not be written: ${OUT}"
    elif start_sandbox "${PREFIX}-foreign" "${PREFIX}-foreign" "" -e OPENCLAW_WORKSPACE_GID=500 \
        && OUT=$(skills_installed "${SANDBOX_ID}") \
        && OUT=$(docker exec "${SANDBOX_ID}" stat -c '%a %u:%g %n' "${HOME_DIR}/workspaces/nextcloud.txt" "${FOREIGN_SCOPE}" "${FOREIGN_SCOPE}/workspace" "${FOREIGN_SCOPE}/workspace/foreign.txt" 2>&1) \
        && [[ "${OUT}" == "644 33:500 ${HOME_DIR}/workspaces/nextcloud.txt"$'\n'"2770 1000:500 ${FOREIGN_SCOPE}"$'\n'"2770 1000:500 ${FOREIGN_SCOPE}/workspace"$'\n'"640 1001:500 ${FOREIGN_SCOPE}/workspace/foreign.txt" ]]; then
        _pass "file_of_another_owner_keeps_its_owner"
    else
        _fail "file_of_another_owner_keeps_its_owner" "${OUT:-} $(stack_logs "${SANDBOX_ID}")"
    fi
    remove_sandbox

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
    remove_sandbox

    # the SSH session of the agent with OPENCLAW_UMASK=0007 and without it
    WITH=""
    WITHOUT=""
    PROBES_WITH=""
    PROBES_WITHOUT=""
    start_sandbox "${PREFIX}-umask" "${PREFIX}-umask" "" -e OPENCLAW_UMASK=0007 && WITH=$(session "${SANDBOX_ID}" "${UMASK_PROBE}" 2>&1) \
        && PROBES_WITH=$(session_probes "${SANDBOX_ID}" with 2>&1)
    WITH_LOG=$(stack_logs "${SANDBOX_ID}")
    remove_sandbox
    start_sandbox "${PREFIX}-umask-default" "${PREFIX}-umask-default" && WITHOUT=$(session "${SANDBOX_ID}" "${UMASK_PROBE}" 2>&1) \
        && PROBES_WITHOUT=$(session_probes "${SANDBOX_ID}" without 2>&1)
    WITHOUT_LOG=$(stack_logs "${SANDBOX_ID}")
    remove_sandbox

    # every SSH session runs through openclaw-ssh-session (ForceCommand): a
    # command with quotes gets its binary input unchanged and ends with its own
    # exit status, sftp and scp transfer a file unchanged, and the session has
    # no SSH_ORIGINAL_COMMAND, with and without OPENCLAW_UMASK
    if [[ "$(head -n 4 <<< "${PROBES_WITH}")" == "${PASS_THROUGH}" && "$(head -n 4 <<< "${PROBES_WITHOUT}")" == "${PASS_THROUGH}" ]]; then
        _pass "ssh_session_passes_commands_and_transfers_through"
    else
        _fail "ssh_session_passes_commands_and_transfers_through" "with 0007: ${PROBES_WITH:-no session}; without: ${PROBES_WITHOUT:-no session}"
    fi

    # the commands of OpenClaw's file tools create files with mode 600 and keep
    # the mode of a file they overwrite; under OPENCLAW_UMASK=0007 the files
    # that write and create created get 660, the overwritten old.txt keeps 600,
    # and the file written into the folder that became a link to outside keeps
    # 600, as does outside/swapped.txt; status.txt, whose command ended with 5,
    # keeps 600, bytes.bin gets 660 and every byte, and the write over the
    # existing sigign.txt ignores the signals a plain session ignores; without
    # the setting all keep 600; the exit statuses, 17 for create on an
    # existing file and 5 passed on, and the contents are the same with and
    # without the setting
    if [[ "$(tail -n +5 <<< "${PROBES_WITH}")" == "${FILE_STEPS}"$'\n660 new.txt\n600 old.txt\n660 created.txt\n600 status.txt\n660 bytes.bin\n600 sigign.txt\n600 outside/swapped.txt\n600 swap-moved/swapped.txt\n'"${FILE_CONTENTS}" \
        && "$(tail -n +5 <<< "${PROBES_WITHOUT}")" == "${FILE_STEPS}"$'\n600 new.txt\n600 old.txt\n600 created.txt\n600 status.txt\n600 bytes.bin\n600 sigign.txt\n600 outside/swapped.txt\n600 swap-moved/swapped.txt\n'"${FILE_CONTENTS}" ]]; then
        _pass "file_tool_files_follow_openclaw_umask"
    else
        _fail "file_tool_files_follow_openclaw_umask" "with 0007: ${PROBES_WITH:-no session}; without: ${PROBES_WITHOUT:-no session}"
    fi
    # without the setting the session keeps the umask of the image, measured
    # 0002: sshd starts with 0022, and pam_umask of /etc/pam.d/common-session
    # copies the owner bits to the group bits, because /etc/login.defs has
    # USERGROUPS_ENAB yes, no UMASK, and the agent's group bears its name
    if [[ "${WITH}" == $'0007\n770 somebody:somebody\n660 somebody:somebody' \
        && "${WITHOUT}" == $'0002\n775 somebody:somebody\n664 somebody:somebody' ]]; then
        _pass "ssh_session_follows_openclaw_umask"
    else
        _fail "ssh_session_follows_openclaw_umask" "with 0007: ${WITH:-no session} ${WITH_LOG}; without: ${WITHOUT:-no session} ${WITHOUT_LOG}"
    fi

    # a value that is no octal umask ends the entrypoint before sshd starts
    if start_sandbox "${PREFIX}-umask-invalid" "${PREFIX}-umask-default" "" -e OPENCLAW_UMASK=0800; then
        _fail "invalid_umask_stops_the_sandbox" "sshd started: $(stack_logs "${SANDBOX_ID}")"
    elif [[ -z "${SANDBOX_ID}" ]]; then
        _fail "invalid_umask_stops_the_sandbox" "the container was not created"
    else
        EXIT=$(docker inspect --format '{{.State.Running}} {{.State.ExitCode}}' "${SANDBOX_ID}" 2>&1)
        LOG=$(docker logs "${SANDBOX_ID}" 2>&1)
        if [[ "${EXIT}" =~ ^false\ [1-9][0-9]*$ && "${LOG}" == *"OPENCLAW_UMASK must be an octal umask"* && "${LOG}" != *0800* && "${LOG}" != *"Setting SSH Authorized Key"* ]]; then
            _pass "invalid_umask_stops_the_sandbox"
        else
            _fail "invalid_umask_stops_the_sandbox" "state and exit code: ${EXIT}; log: ${LOG}"
        fi
    fi
    remove_sandbox

    # the workspace folders with OPENCLAW_WORKSPACE_GID=500: the first session
    # leaves them as OpenClaw does, the second shows them shared and takes the
    # write access of the group from the two folders, the third shows it back
    SHARED=$'2770 500 .\n2770 500 openclaw-ssh-probe\n2770 500 openclaw-ssh-probe/workspace\n660 500 openclaw-ssh-probe/workspace/copied.txt\n700 1000 openclaw-ssh-probe.bootstrap-probe\n700 1000 ../.ssh'
    UNCHANGED=$'700 1000 .\n700 1000 openclaw-ssh-probe\n775 1000 openclaw-ssh-probe/workspace\n600 1000 openclaw-ssh-probe/workspace/copied.txt\n700 1000 openclaw-ssh-probe.bootstrap-probe\n700 1000 ../.ssh'
    WITH=""
    AGAIN=""
    WITHOUT=""
    start_sandbox "${PREFIX}-workspace-gid" "${PREFIX}-workspace-gid" "" -e OPENCLAW_WORKSPACE_GID=500 -e OPENCLAW_UMASK=0007 \
        && session "${SANDBOX_ID}" "${SCOPE_SETUP}" \
        && WITH=$(session "${SANDBOX_ID}" "${SCOPE_PROBE} && cd && ${SCOPE_STRIP}" 2>&1) \
        && AGAIN=$(session "${SANDBOX_ID}" "${SCOPE_PROBE}" 2>&1)
    WITH_LOG=$(stack_logs "${SANDBOX_ID}")
    remove_sandbox
    start_sandbox "${PREFIX}-workspace-gid-default" "${PREFIX}-workspace-gid-default" \
        && session "${SANDBOX_ID}" "${SCOPE_SETUP}" \
        && WITHOUT=$(session "${SANDBOX_ID}" "${SCOPE_PROBE}" 2>&1)
    WITHOUT_LOG=$(stack_logs "${SANDBOX_ID}")
    remove_sandbox
    # the groups of the session: the agent's group 1000 and the groups the image
    # gives the agent's user, such as docker; with the setting group 500 as well
    WITHOUT_GROUPS=$(head -n 1 <<< "${WITHOUT}")
    if [[ "${WITHOUT_GROUPS}" =~ ^1000( [0-9]+)*$ && ! "${WITHOUT_GROUPS}" =~ \ 500( |$) \
        && "$(head -n 1 <<< "${WITH}")" == "${WITHOUT_GROUPS} 500" && "$(tail -n +2 <<< "${WITH}")" == "${SHARED}" \
        && "${AGAIN}" == "${WITH}" \
        && "$(tail -n +2 <<< "${WITHOUT}")" == "${UNCHANGED}" ]]; then
        _pass "ssh_session_shares_the_workspace_folders_with_openclaw_workspace_gid"
    else
        _fail "ssh_session_shares_the_workspace_folders_with_openclaw_workspace_gid" "with 500: ${WITH:-no session}; after the group lost its write access: ${AGAIN:-no session} ${WITH_LOG}; without: ${WITHOUT:-no session} ${WITHOUT_LOG}"
    fi

    # a value that is no group id, and the id of the group root of the image,
    # each end the entrypoint before sshd starts
    for gid in 5x0 0; do
        if start_sandbox "${PREFIX}-workspace-gid-invalid" "${PREFIX}-workspace-gid-default" "" -e "OPENCLAW_WORKSPACE_GID=${gid}"; then
            _fail "invalid_workspace_gid_stops_the_sandbox" "${gid}: sshd started: $(stack_logs "${SANDBOX_ID}")"
        elif [[ -z "${SANDBOX_ID}" ]]; then
            _fail "invalid_workspace_gid_stops_the_sandbox" "${gid}: the container was not created"
        else
            EXIT=$(docker inspect --format '{{.State.Running}} {{.State.ExitCode}}' "${SANDBOX_ID}" 2>&1)
            LOG=$(docker logs "${SANDBOX_ID}" 2>&1)
            if [[ "${EXIT}" =~ ^false\ [1-9][0-9]*$ && "${LOG}" == *"OPENCLAW_WORKSPACE_GID must be a group id"* && "${LOG}" != *5x0* && "${LOG}" != *"Setting SSH Authorized Key"* ]]; then
                _pass "invalid_workspace_gid_stops_the_sandbox ${gid}"
            else
                _fail "invalid_workspace_gid_stops_the_sandbox" "${gid}: state and exit code: ${EXIT}; log: ${LOG}"
            fi
        fi
        remove_sandbox
    done
fi

echo ""
echo "==> Sandbox image contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
