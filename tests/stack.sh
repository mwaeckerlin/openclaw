# Sourced by the runners of tests/: the test stack of a runner belongs to the
# checkout. Its compose project, and the prefix of every container, network,
# volume and image a runner creates without compose, carry the hash of the path
# of the checkout; each resource carries that hash as the label
# openclaw.e2e-owner and the run of the machine queue as claude.machine-run.
# One command of a stack runs at a time under its flock in build/, and a stack
# is removed only after its containers, volumes and networks were listed and
# all carry this checkout; a listing that fails keeps the stack.
#
# The product images a runner tests are built from this checkout under the
# private tags of its stack (stack_private_build), never taken from the shared
# tags mwaeckerlin/openclaw:*, which another checkout can build in between;
# only OPENCLAW_E2E_PUBLISHED_IMAGES=true, set by the ranges of the pipeline
# (tests/test-range.sh), takes those tags as they are.
#
# The traps of stack_trap clean up on every way out: INT and TERM end the runner
# with 130 and 143 once the command that runs has ended, and the cleanup runs
# to its end while the lock of the stack is still held.

STACK_ROOT="$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")"
E2E_OWNER="$(printf '%s' "${STACK_ROOT}" | sha256sum | cut -c1-8)"
export E2E_OWNER
COMPOSE=()
# the private tags this run tried to build, recorded before each build
STACK_PRIVATE_TAGS=()
# the command stack_run waits for, which a signal handler waits for as well
STACK_CHILD=""

# stack_net <owner>: E2E_SUBNET, the /28 of the checkout with the hash <owner> for
# a stack with fixed addresses, 10.<128 + byte0 mod 64>.<byte1>.<16 * (byte2 mod 16)>/28,
# so two checkouts get two subnets
stack_net() {
    E2E_NET="10.$((128 + 0x${1:0:2} % 64)).$((0x${1:2:2}))"
    E2E_NET_BASE=$((16 * (0x${1:4:2} % 16)))
    export E2E_SUBNET="${E2E_NET}.${E2E_NET_BASE}/28"
}
stack_net "${E2E_OWNER}"

# stack_address <offset>: the address <offset> of E2E_SUBNET
stack_address() {
    echo "${E2E_NET}.$((E2E_NET_BASE + $1))"
}

# _ip_range <cidr>: the first and the last address of an IPv4 subnet as numbers
_ip_range() {
    local a b c d bits="${1#*/}" first
    IFS=. read -r a b c d <<< "${1%/*}"
    first=$(( ((a << 24) + (b << 16) + (c << 8) + d) & ~((1 << (32 - bits)) - 1) & 0xFFFFFFFF ))
    echo "${first} $(( first + (1 << (32 - bits)) - 1 ))"
}

# stack_subnet_free <cidr>: no docker network outside the project of this stack
# holds an IPv4 subnet that shares an address with <cidr>; a listing that fails
# or an overlap fails and names the network
stack_subnet_free() {
    local ids listing name subnets subnet first last other_first other_last
    read -r first last <<< "$(_ip_range "$1")"
    if ! ids=$(docker network ls --quiet); then
        echo "the docker networks could not be listed, so the subnet $1 stays unchecked and nothing starts" >&2
        return 1
    fi
    [[ -z "${ids}" ]] && return 0
    # shellcheck disable=SC2086 # one argument per network id
    if ! listing=$(docker network inspect --format '{{.Name}} {{range .IPAM.Config}}{{.Subnet}} {{end}}' ${ids}); then
        echo "the subnets of the docker networks could not be read, so the subnet $1 stays unchecked and nothing starts" >&2
        return 1
    fi
    while read -r name subnets; do
        [[ -z "${name}" || "${name}" == "${COMPOSE_PROJECT_NAME}_"* ]] && continue
        for subnet in ${subnets}; do
            [[ "${subnet}" == */* && "${subnet}" != *:* ]] || continue
            read -r other_first other_last <<< "$(_ip_range "${subnet}")"
            if (( first <= other_last && other_first <= last )); then
                echo "the subnet $1 of the stack ${COMPOSE_PROJECT_NAME} overlaps the subnet ${subnet} of the docker network ${name}, so nothing starts" >&2
                return 1
            fi
        done
    done <<< "${listing}"
}

# stack_use <name>: the project of the stack <name> of this checkout, under its
# lock; STACK_LABELS are the labels of what a runner creates without compose
stack_use() {
    export COMPOSE_PROJECT_NAME="$1-${E2E_OWNER}"
    STACK_NAME="$1"
    STACK_LABELS=(--label "openclaw.e2e-owner=${E2E_OWNER}" --label "openclaw.e2e-stack=${COMPOSE_PROJECT_NAME}" --label "claude.machine-run=${PACTA_LOCK_HOLDER_MACHINE:-}")
    # the private tags of the product images of this stack; the compose files of
    # tests/ derive their images from them
    export OPENCLAW_E2E_GATEWAY_IMAGE="${COMPOSE_PROJECT_NAME}:gateway"
    export OPENCLAW_E2E_SANDBOX_IMAGE="${COMPOSE_PROJECT_NAME}:sandbox"
    export OPENCLAW_E2E_ALERT_RELAY_IMAGE="${COMPOSE_PROJECT_NAME}:alert-relay"
    local lock="${E2E_LOCK_DIR:-${STACK_ROOT}/build}/e2e-$1.lock"
    mkdir -p "$(dirname "${lock}")"
    exec 9> "${lock}"
    if ! flock -n 9; then
        echo "FAIL  another command of the stack $1 of this checkout runs"
        exit 1
    fi
}

# _stack_ls <kind> <filter>: name and owner label of the containers, volumes or networks the filter finds
_stack_ls() {
    if [[ "$1" == container ]]; then
        docker ps -a --filter "$2" --format '{{.Names}} {{.Label "openclaw.e2e-owner"}}'
    else
        docker "$1" ls --filter "$2" --format '{{.Name}} {{.Label "openclaw.e2e-owner"}}'
    fi
}

# stack_owned: the stack is empty or this checkout's. Its containers, volumes and
# networks are found by the project label of Compose, by the stack label of a
# runner and by the name prefixes `<project>-` and `<project>_`; every one of
# them carries this checkout's owner label, or everything stays.
stack_owned() {
    local kind filter listing name owner
    for kind in container volume network; do
        for filter in "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" "label=openclaw.e2e-stack=${COMPOSE_PROJECT_NAME}" "name=${COMPOSE_PROJECT_NAME}-" "name=${COMPOSE_PROJECT_NAME}_"; do
            if ! listing=$(_stack_ls "${kind}" "${filter}"); then
                echo "the ${kind}s of the stack ${COMPOSE_PROJECT_NAME} could not be listed, so the stack stays" >&2
                return 1
            fi
            while read -r name owner; do
                [[ -z "${name}" ]] && continue
                # the name filter matches inside a name; only the prefix belongs to this stack
                [[ "${filter}" == name=* && "${name}" != "${filter#name=}"* ]] && continue
                if [[ "${owner}" != "${E2E_OWNER}" ]]; then
                    echo "the stack ${COMPOSE_PROJECT_NAME} holds the ${kind} ${name} of another owner or without an owner label and stays" >&2
                    return 1
                fi
            done <<< "${listing}"
        done
    done
}

# _stack_rm_plain: removes the containers with their anonymous volumes, then the
# networks, then the volumes that carry the stack label of this run; a listing
# or a removal that fails fails the function
_stack_rm_plain() {
    local kind listing name owner status=0
    for kind in container network volume; do
        if ! listing=$(_stack_ls "${kind}" "label=openclaw.e2e-stack=${COMPOSE_PROJECT_NAME}"); then
            echo "the ${kind}s of the stack ${COMPOSE_PROJECT_NAME} could not be listed, so they stay" >&2
            return 1
        fi
        while read -r name owner; do
            [[ -z "${name}" ]] && continue
            if [[ "${owner}" != "${E2E_OWNER}" ]]; then
                status=1
            elif [[ "${kind}" == container ]]; then
                docker rm -f -v "${name}" > /dev/null || status=1
            else
                docker "${kind}" rm "${name}" > /dev/null || status=1
            fi
        done <<< "${listing}"
    done
    return "${status}"
}

# stack_down: removes the stack when it is this checkout's: the compose project of
# COMPOSE with its volumes and the arguments of STACK_DOWN_ARGS, or without
# COMPOSE what the runner created with STACK_LABELS; a removal that fails fails the function
stack_down() {
    stack_owned || return 1
    if [[ ${#COMPOSE[@]} -gt 0 ]]; then
        if ! "${COMPOSE[@]}" down --volumes --remove-orphans ${STACK_DOWN_ARGS[@]+"${STACK_DOWN_ARGS[@]}"}; then
            echo "removing the stack ${COMPOSE_PROJECT_NAME} failed, so it may still stand" >&2
            return 1
        fi
    elif ! _stack_rm_plain; then
        echo "removing the stack ${COMPOSE_PROJECT_NAME} failed, so it may still stand" >&2
        return 1
    fi
}

# stack_own <container>...: every container carries the owner label of this
# checkout and the stack label of this run, read by an inspect that succeeded;
# an inspect that fails or other labels fail, and the container stays untouched
stack_own() {
    local name labels
    for name in "$@"; do
        if ! labels=$(docker inspect --format '{{index .Config.Labels "openclaw.e2e-owner"}} {{index .Config.Labels "openclaw.e2e-stack"}}' "${name}"); then
            echo "the labels of the container ${name} could not be read, so this run does not use it and it stays" >&2
            return 1
        fi
        if [[ "${labels}" != "${E2E_OWNER} ${COMPOSE_PROJECT_NAME}" ]]; then
            echo "the container ${name} carries the owner and stack «${labels}» and not «${E2E_OWNER} ${COMPOSE_PROJECT_NAME}», so this run does not use it and it stays" >&2
            return 1
        fi
    done
}

# stack_rm <container>...: removes containers of this run in the middle of it,
# each only when stack_own establishes it as this run's; a container it cannot
# establish, or a removal that fails, fails the function and stays
stack_rm() {
    local name status=0
    for name in "$@"; do
        if ! stack_own "${name}"; then
            status=1
        elif ! docker rm -f -v "${name}" > /dev/null; then
            echo "the container ${name} could not be removed" >&2
            status=1
        fi
    done
    return "${status}"
}

# stack_container <create or run arguments>...: `docker create` or `docker run
# -d` with the arguments; STACK_CONTAINER is the 64-digit id the command
# printed, once stack_own established it. A command that fails, an output that
# is no id or a container of other labels fails, and this run uses nothing of
# the name it asked for
stack_container() {
    local output
    STACK_CONTAINER=""
    if ! output=$(docker "$@"); then
        echo "docker $1 failed, so this run uses no container of the name it asked for" >&2
        return 1
    fi
    output="${output##*$'\n'}"
    if [[ ! "${output}" =~ ^[0-9a-f]{64}$ ]]; then
        echo "docker $1 printed no container id («${output}»), so this run uses no container of the name it asked for" >&2
        return 1
    fi
    stack_own "${output}" || return 1
    STACK_CONTAINER="${output}"
}

# stack_volume <name>: a volume of this run, with the labels of the stack, so the
# cleanup finds it; `docker run -v` would create it without them. `docker volume
# create` also succeeds for a volume that already exists, so its labels are read
# back; a volume of other labels fails and stays
stack_volume() {
    local labels
    docker volume create "${STACK_LABELS[@]}" "$1" > /dev/null || return 1
    if ! labels=$(docker volume inspect --format '{{index .Labels "openclaw.e2e-owner"}} {{index .Labels "openclaw.e2e-stack"}}' "$1"); then
        echo "the labels of the volume $1 could not be read, so this run does not use it" >&2
        return 1
    fi
    if [[ "${labels}" != "${E2E_OWNER} ${COMPOSE_PROJECT_NAME}" ]]; then
        echo "the volume $1 carries the owner and stack «${labels}», so this run does not use it and it stays" >&2
        return 1
    fi
}

# stack_network <name>: a network of this run, with the labels of the stack;
# `docker network create` refuses a name that exists, which fails the function
stack_network() {
    docker network create "${STACK_LABELS[@]}" "$1" > /dev/null
}

# stack_image <image> <tag>: builds the tag of this run from the image given to a
# runner as its argument; the tag is recorded for the cleanup before the build
stack_image() {
    STACK_PRIVATE_TAGS+=("$2")
    printf 'FROM %s\n' "$1" | docker build --quiet "${STACK_LABELS[@]}" --tag "$2" - > /dev/null
}

# stack_private_build <service>...: builds the services of docker-compose.yml
# from this checkout, as `npm run build` does, under the private tags of this
# stack (tests/private-image.yml); the tags are recorded for the cleanup before
# the build starts, since an interrupted build can already have written one.
# The empty env file keeps compose from reading the .env of the checkout, which
# holds the credentials of the developer's own stack. With
# OPENCLAW_E2E_PUBLISHED_IMAGES=true it builds nothing and takes the images
# under the names docker-compose.yml gives them, as the job test of the
# pipeline pulls them and `npm run build` tags them, under the private tags
stack_private_build() {
    local service tag
    case "${OPENCLAW_E2E_PUBLISHED_IMAGES:-false}" in
        true)
            local published
            for service in "$@"; do
                tag=$(_stack_private_tag "${service}") || return 1
                published=$(_stack_published_image "${service}") || return 1
                if ! docker image inspect "${published}" > /dev/null 2>&1; then
                    echo "${published} is not on this machine; the pipeline pulls it, and locally \`npm run build\` builds it" >&2
                    return 1
                fi
                stack_image "${published}" "${tag}" || return 1
            done
            return 0 ;;
        false) ;;
        *) echo "OPENCLAW_E2E_PUBLISHED_IMAGES is '${OPENCLAW_E2E_PUBLISHED_IMAGES}'; it must be true or false" >&2; return 1 ;;
    esac
    for service in "$@"; do
        tag=$(_stack_private_tag "${service}") || return 1
        STACK_PRIVATE_TAGS+=("${tag}")
    done
    stack_run docker compose --env-file /dev/null --project-directory "${STACK_ROOT}" -f "${STACK_ROOT}/docker-compose.yml" -f "${STACK_ROOT}/tests/private-image.yml" build --quiet "$@"
}

# _stack_published_image <service>: the image the service names in
# docker-compose.yml, read from its `image:` line
_stack_published_image() {
    local line service=false image=""
    local key='^  [^ #]' image_line='^    image: *([^ ]+) *$'
    while IFS= read -r line; do
        if [[ "${line}" =~ ${key} ]]; then
            if [[ "${line}" == "  $1:" ]]; then service=true; else service=false; fi
        elif [[ "${service}" == true && "${line}" =~ ${image_line} ]]; then
            image="${BASH_REMATCH[1]}"
            break
        fi
    done < "${STACK_ROOT}/docker-compose.yml"
    if [[ -z "${image}" ]]; then
        echo "the service $1 names no image in ${STACK_ROOT}/docker-compose.yml" >&2
        return 1
    fi
    echo "${image}"
}

# _stack_private_tag <service>: the private tag of a product service of docker-compose.yml
_stack_private_tag() {
    case "$1" in
        openclaw-gateway) echo "${OPENCLAW_E2E_GATEWAY_IMAGE}" ;;
        openclaw-sandbox) echo "${OPENCLAW_E2E_SANDBOX_IMAGE}" ;;
        openclaw-alert-relay) echo "${OPENCLAW_E2E_ALERT_RELAY_IMAGE}" ;;
        *) echo "the service $1 has no private tag" >&2; return 1 ;;
    esac
}

# stack_product <service> [<image>]: builds the image a runner without compose
# tests, under the private tag of the service: from <image>, the argument the
# runner got, or without one the service of docker-compose.yml from this checkout
stack_product() {
    local tag
    tag=$(_stack_private_tag "$1") || return 1
    if [[ $# -gt 1 ]]; then
        stack_image "$2" "${tag}"
    else
        stack_private_build "$1"
    fi
}

# stack_logs <container> [<lines>]: the last lines of the log of a container
# this run created, for the detail of a failure; without one, a note
stack_logs() {
    if [[ -z "$1" ]]; then
        echo "(this run created no container to read a log from)"
    else
        docker logs --tail "${2:-20}" "$1" 2>&1
    fi
}

# stack_search_verdict <status> <output>: the verdict on a `grep -rlF` for a
# text that must be absent, from its status and its output with its errors:
# "found" when it named a file, "absent" for status 1 without an error, or for
# status 2 when every error is a file that vanished during the search, and
# "failed" for every other status or error
stack_search_verdict() {
    local line hits="" vanished="" errors=""
    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        if [[ "${line}" == /* ]]; then
            hits=1
        elif [[ "${line}" == "grep: "*": No such file or directory" ]]; then
            vanished=1
        else
            errors=1
        fi
    done <<< "$2"
    if [[ -n "${hits}" || "$1" -eq 0 ]]; then
        echo found
    elif [[ -z "${errors}" && ( "$1" -eq 1 && -z "${vanished}" || "$1" -eq 2 && -n "${vanished}" ) ]]; then
        echo absent
    else
        echo failed
    fi
}

# stack_private_rm: removes the private tags this run tried to build
stack_private_rm() {
    stack_image_rm ${STACK_PRIVATE_TAGS[@]+"${STACK_PRIVATE_TAGS[@]}"}
}

# stack_cleanup: the cleanup of a runner without files of its own: the stack,
# then the private tags; both run, and a failure of either fails the function
stack_cleanup() {
    local status=0
    stack_down || status=1
    stack_private_rm || status=1
    return "${status}"
}

# stack_image_rm <image>...: removes the images of this checkout that exist, found
# by `docker image ls --filter reference=`; a listing or a removal that fails fails the function
stack_image_rm() {
    local image listing status=0
    for image in "$@"; do
        if ! listing=$(docker image ls --quiet --filter "reference=${image}"); then
            echo "the image ${image} could not be listed, so it stays" >&2
            status=1
            continue
        fi
        [[ -z "${listing}" ]] && continue
        docker image rm "${image}" > /dev/null || status=1
    done
    return "${status}"
}

# stack_run <command>...: runs the command as the child that the signal
# handlers of stack_trap wait for
stack_run() {
    local status
    "$@" &
    STACK_CHILD=$!
    wait "${STACK_CHILD}"
    status=$?
    STACK_CHILD=""
    return "${status}"
}

# _stack_interrupted <status>: a signal lets the active child end by itself and
# ends the runner with the status of the signal; the EXIT trap cleans up. Bash
# runs a trap between two commands, so a signal right after `"$@" &` of
# stack_run finds STACK_CHILD still empty. The trap therefore waits for every
# background child. That is the child of stack_run, the only background
# command of a runner
_stack_interrupted() {
    wait 2> /dev/null
    exit "$1"
}

# stack_trap <cleanup>: the traps of a runner, set before it builds or starts
# anything: the function <cleanup> runs on every way out, after INT with 130 and
# after TERM with 143
stack_trap() {
    STACK_CLEANUP="$1"
    trap stack_finish EXIT
    trap '_stack_interrupted 130' INT
    trap '_stack_interrupted 143' TERM
}

# stack_finish: the EXIT trap of a runner; it calls the function named in
# STACK_CLEANUP, keeps the status of the work, and turns a green run red when
# that final cleanup fails; a further signal does not cut the cleanup short, so
# the lock of the stack stays held until it has ended
stack_finish() {
    local status=$?
    trap '' INT TERM
    trap - EXIT
    if ! "${STACK_CLEANUP}"; then
        echo "the final cleanup failed" >&2
        [[ ${status} -eq 0 ]] && status=1
    fi
    exit "${status}"
}
