#!/usr/bin/env bash
# Ownership contract of tests/stack.sh and the runners of tests/, with a fake
# `docker` first in PATH: a stack is changed only when its containers, volumes
# and networks were listed and every one carries this checkout's owner label,
# only while the lock of the stack is free; a failed removal stops a runner
# before it starts anything, a failed start stops it before it tests anything,
# and a failed final cleanup turns a green run red. The runners test the images
# they build from this checkout under private tags, clean up after INT and TERM,
# use only the containers they created, and count a check only from a command
# that succeeded. The fake docker records its calls, keeps an image store and
# answers single commands by rules; nothing is started. The negative cases run
# on copies in a temporary directory.
#
# Usage: tests/stack-ownership.sh [--sections <section>[,<section>...]]
#        tests/stack-ownership.sh --list
# Without --sections it runs every section of --list; the pipeline runs the
# sections in two parts, test:ownership:1 and test:ownership:2 of package.json.

set -uo pipefail
SECTIONS=(stack images interruptions env containers observations frames producers)
SELECTED=" ${SECTIONS[*]} "
case "${1:-}" in
    "") ;;
    --list) printf '%s\n' "${SECTIONS[@]}"; exit 0 ;;
    --sections)
        SELECTED=" "
        IFS=, read -r -a wanted <<< "${2:-}"
        for section in "${wanted[@]}"; do
            if [[ " ${SECTIONS[*]} " != *" ${section} "* || "${SELECTED}" == *" ${section} "* ]]; then
                echo "--sections names «${section}», which is no section or stands twice; the sections are: ${SECTIONS[*]}" >&2
                exit 2
            fi
            SELECTED+="${section} "
        done
        if [[ "${SELECTED}" == " " || $# -ne 2 ]]; then
            echo "usage: tests/stack-ownership.sh [--sections <section>[,<section>...]] | --list" >&2
            exit 2
        fi ;;
    *) echo "usage: tests/stack-ownership.sh [--sections <section>[,<section>...]] | --list" >&2; exit 2 ;;
esac
# _section <name>: the section is selected; its start is printed with the
# seconds since the start, which the parts of the pipeline are sized by
_section() {
    [[ "${SELECTED}" == *" $1 "* ]] || return 1
    echo "==> section $1 after ${SECONDS}s"
}
ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
OWNER="$(printf '%s' "${ROOT}" | sha256sum | cut -c1-8)"
STACK=openclaw-opencode-local

# runner: stack name, and whether it runs a compose project or plain containers
declare -A STACKS=(
    [opencode-local.sh]=openclaw-opencode-local
    [oidc.sh]=openclaw-oidc-e2e
    [forward-auth.sh]=openclaw-forward-auth-e2e
    [mcp-servers.sh]=openclaw-mcp-servers-test
    [subscription.sh]=openclaw-subscription-e2e
    [alert-network.sh]=openclaw-alert-network-test
    [stack-security.sh]=openclaw-stack-test
    [gateway-image.sh]=openclaw-gateway-image-test
    [state-migration.sh]=openclaw-state-migration-test
    [sandbox-image.sh]=openclaw-sandbox-image-test
    [hindsight-banks.sh]=openclaw-hindsight-banks-test
    [opencode-delegation.sh]=openclaw-opencode-delegation
)
COMPOSE_RUNNERS=(opencode-local.sh oidc.sh forward-auth.sh mcp-servers.sh subscription.sh alert-network.sh stack-security.sh)
PLAIN_RUNNERS=(gateway-image.sh state-migration.sh sandbox-image.sh hindsight-banks.sh opencode-delegation.sh)

PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
mkdir "${WORK}/bin"
cat > "${WORK}/bin/docker" << 'FAKE'
#!/usr/bin/env bash
echo "$* [project=${COMPOSE_PROJECT_NAME:-}] [subnet=${E2E_SUBNET:-}] [proxy=${OPENCLAW_E2E_PROXY_ADDRESS:-}]" >> "${FAKE_DOCKER_LOG}"
# the text of the last alert tests/subscription.sh posts, its last argument
[[ "$*" == *"/alerts"* ]] && printf '%s' "${@: -1}" > "${FAKE_DOCKER_LOG}.alert"
# FAKE_RULES: a file of lines <regex> TAB <status> TAB <output, as printf %b
# takes it, where @ALERT@ stands for the text of the last alert>; the first
# regex that matches the arguments decides the output and the status of the call
if [[ -n "${FAKE_RULES:-}" ]]; then
    while IFS=$'\t' read -r pattern status output; do
        [[ -z "${pattern}" ]] && continue
        if [[ "$*" =~ ${pattern} ]]; then
            output="${output//@ALERT@/$(cat "${FAKE_DOCKER_LOG}.alert" 2> /dev/null)}"
            [[ -n "${output}" ]] && printf '%b\n' "${output}"
            exit "${status}"
        fi
    done < "${FAKE_RULES}"
fi
# FAKE_IMAGES: a directory with one file per image reference that holds where
# the image came from; every reference a command names that is in it is
# recorded with that origin in ${FAKE_DOCKER_LOG}.used
_image_file() { echo "${FAKE_IMAGES}/${1//\//%}"; }
_origin() { [[ -n "${FAKE_IMAGES:-}" && -f "$(_image_file "$1")" ]] && cat "$(_image_file "$1")"; }
_used() {
    local argument origin
    for argument in "$@"; do
        origin=$(_origin "${argument}") && echo "USED ${argument} ${origin}" >> "${FAKE_DOCKER_LOG}.used"
    done
}
# _build_sleep: a build that takes its time and runs to its end through INT and
# TERM, as an interrupted build can still write its tag; it closes the lock of
# the stack it inherited, so only the runner holds that
_build_sleep() {
    [[ -n "${FAKE_BUILD_SLEEP:-}" ]] || return 0
    trap '' INT TERM
    sleep "${FAKE_BUILD_SLEEP}" 9>&-
}
_id() { printf '%064d\n' "${RANDOM}"; }
# _listing <mode> <kind>: the name and owner label lines a listing prints
_listing() {
    local name="${COMPOSE_PROJECT_NAME}-$2"
    case "$1" in
        fail) exit 1 ;;
        own) echo "${name}-1 ${FAKE_OWNER}" ;;
        foreign) echo "${name}-1 ffffffff" ;;
        unlabelled) echo "${name}-1 " ;;
        mixed) echo "${name}-1 ${FAKE_OWNER}"; echo "${name}-2 " ;;
    esac
}
if [[ "$1" == compose ]]; then
    # compose refuses a file whose ${VAR:?message} variable is unset or empty
    args=("$@")
    for ((i = 0; i < ${#args[@]}; i++)); do
        [[ "${args[i]}" == -f ]] || continue
        for var in $(grep -o -E '\$\{[A-Za-z_][A-Za-z0-9_]*:\?' "${args[i+1]}" 2> /dev/null | tr -d '${:?'); do
            if [[ -z "${!var:-}" ]]; then
                echo "required variable ${var} is missing a value" >&2
                exit 1
            fi
        done
    done
    # the env file compose reads, as compose finds it: --env-file, else the .env
    # of the project directory, which is --project-directory or the directory of
    # the first -f file, else the working directory; its path is recorded, and
    # its content only below FAKE_WORK, where the synthetic .env of a case lies,
    # so the fake never opens the .env of a real checkout
    env_file=""
    project_directory=""
    for ((i = 1; i < ${#args[@]}; i++)); do
        case "${args[i]}" in
            --env-file) env_file="${args[i+1]}" ;;
            --project-directory) project_directory="${args[i+1]}" ;;
            -f) [[ -n "${project_directory}" ]] || project_directory="$(dirname "${args[i+1]}")" ;;
        esac
    done
    [[ -n "${env_file}" ]] || env_file="${project_directory:-.}/.env"
    if [[ -f "${env_file}" ]]; then
        echo "ENV-FILE ${env_file}" >> "${FAKE_DOCKER_LOG}"
        [[ "$(realpath "${env_file}")" == "${FAKE_WORK}/"* ]] && sed 's/^/ENV-READ /' "${env_file}" >> "${FAKE_DOCKER_LOG}"
    fi
    [[ " $* " == *" down "* && "${FAKE_DOWN:-ok}" == fail ]] && exit 1
    [[ " $* " == *" up "* && "${FAKE_UP:-ok}" == fail ]] && { echo "Error response from daemon: start failed" >&2; exit 1; }
    if [[ " $* " == *" build "* ]]; then
        _build_sleep
        [[ "${FAKE_BUILD:-ok}" == fail ]] && { echo "build failed" >&2; exit 1; }
        files=()
        directory=""
        services=()
        building=""
        for ((i = 1; i < ${#args[@]}; i++)); do
            case "${args[i]}" in
                -f) files+=("${args[i+1]}"); i=$((i + 1)) ;;
                --project-directory) directory="${args[i+1]}"; i=$((i + 1)) ;;
                build) building=1 ;;
                -*) ;;
                *) [[ -n "${building}" ]] && services+=("${args[i]}") ;;
            esac
        done
        if [[ " ${files[*]} " == *"/tests/private-image.yml "* ]]; then
            # the product of the checkout of the project directory, under the private tag of each service
            for service in "${services[@]}"; do
                case "${service}" in
                    openclaw-gateway) tag="${OPENCLAW_E2E_GATEWAY_IMAGE}" ;;
                    openclaw-sandbox) tag="${OPENCLAW_E2E_SANDBOX_IMAGE}" ;;
                    openclaw-alert-relay) tag="${OPENCLAW_E2E_ALERT_RELAY_IMAGE}" ;;
                    *) continue ;;
                esac
                [[ -n "${FAKE_IMAGES:-}" ]] && echo "checkout:${directory}" > "$(_image_file "${tag}")"
            done
        else
            # a test compose file: the images its inline Dockerfiles derive from
            for file in "${files[@]}"; do
                while read -r reference; do
                    if [[ "${reference}" =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*) ]]; then
                        reference="${!BASH_REMATCH[1]:-}"
                    fi
                    _used "${reference}"
                done < <(grep -o -E 'dockerfile_inline: FROM [^ ]+' "${file}" 2> /dev/null | cut -d ' ' -f 3)
            done
        fi
    fi
    # the version tests/forward-auth.sh reads from the MCP gateway image before the start
    [[ " $* " == *" run "*"--entrypoint /usr/bin/node openclaw-mcp-gateway "* ]] && echo "${FAKE_MCP_VERSION:-1.1.11}"
    # the token of the Authentik outpost tests/forward-auth.sh reads from the worker
    [[ " $* " == *" exec "*" authentik-worker ak shell "* ]] && echo "OUTPOST_TOKEN=fake-outpost-token"
    exit 0
fi
case "$1" in
    ps)
        # the full id of one container, as tests/subscription.sh looks up the
        # container of its browser suite and the gateway; FAKE_APP=fail fails
        # the lookup of the gateway
        if [[ " $* " == *" --no-trunc --quiet "* ]]; then
            if [[ " $* " == *"com.docker.compose.service=openclaw-gateway"* ]]; then
                [[ "${FAKE_APP:-ok}" == fail ]] && exit 1
                printf '%064d\n' 2
            elif [[ " $* " == *"-browser-frames\$"* ]]; then
                printf '%064d\n' 1
            fi
            exit 0
        fi
        _listing "${FAKE_PS:-empty}" container ;;
    cp)
        # a copy out of a container writes a picture to the destination;
        # FAKE_CP=fail fails it
        if [[ "$2" == *:* ]]; then
            [[ "${FAKE_CP:-ok}" == fail ]] && exit 1
            echo "picture of ${2%%:*}" > "${@: -1}"
        fi ;;
    volume) [[ "$2" == ls ]] && _listing "${FAKE_VOLUMES:-empty}" volume
            [[ "$2" == rm && "${FAKE_VOLUME_RM:-ok}" == fail ]] && exit 1
            [[ "$2" == create && "${FAKE_VOLUME_CREATE:-ok}" == fail ]] && exit 1
            if [[ "$2" == inspect ]]; then
                case "${FAKE_VOLUME_LABELS:-own}" in
                    fail) exit 1 ;;
                    foreign) echo "ffffffff ${COMPOSE_PROJECT_NAME}" ;;
                    *) echo "${FAKE_OWNER} ${COMPOSE_PROJECT_NAME}" ;;
                esac
            fi ;;
    network)
        [[ "$2" == create && "${FAKE_NETWORK_CREATE:-ok}" == fail ]] && { echo "network with name exists" >&2; exit 1; }
        # the listing of every network id, and their subnets, for the overlap check
        if [[ "$2" == ls && " $* " == *" --quiet "* ]]; then
            [[ "${FAKE_NETWORK_IDS:-}" == fail ]] && exit 1
            [[ -n "${FAKE_NETWORK_IDS:-}" ]] && echo "${FAKE_NETWORK_IDS}"
            exit 0
        fi
        if [[ "$2" == inspect ]]; then
            [[ "${FAKE_NETWORK_SUBNETS:-}" == fail ]] && exit 1
            printf '%b\n' "${FAKE_NETWORK_SUBNETS:-}"
            exit 0
        fi
        [[ "$2" == ls ]] && _listing "${FAKE_NETWORKS:-empty}" network
        [[ "$2" == rm && "${FAKE_NETWORK_RM:-ok}" == fail ]] && exit 1 ;;
    rm) [[ "${FAKE_CONTAINER_RM:-ok}" == fail ]] && { echo "Error: cannot remove" >&2; exit 1; } ;;
    inspect)
        # the owner and stack labels stack_own reads
        if [[ " $* " == *openclaw.e2e-owner*openclaw.e2e-stack* ]]; then
            case "${FAKE_INSPECT_LABELS:-own}" in
                fail) echo "Error: No such object" >&2; exit 1 ;;
                foreign-stack) echo "${FAKE_OWNER} ${COMPOSE_PROJECT_NAME%-*}-other" ;;
                foreign-owner) echo "ffffffff ${COMPOSE_PROJECT_NAME}" ;;
                *) echo "${FAKE_OWNER} ${COMPOSE_PROJECT_NAME}" ;;
            esac
        fi
        # the image of a container, as tests/screenshot-provenance.py reads it;
        # FAKE_INSPECT_IMAGE=fail fails the inspect, =short prints no full id
        if [[ " $* " == *" --format {{.Image}} "* ]]; then
            case "${FAKE_INSPECT_IMAGE:-ok}" in
                fail) echo "Error: No such object" >&2; exit 1 ;;
                short) echo "sha256:0123" ;;
                *) echo "sha256:$(printf '%064d' 3)" ;;
            esac
        fi ;;
    exec)
        # `devices list` of tests/gateway-image.sh lists the pairing the gateway
        # was started with; FAKE_DEVICES=fail prints it and fails
        if [[ " $* " == *" devices list "* && -f "${FAKE_DOCKER_LOG}.pairing" ]]; then
            cat "${FAKE_DOCKER_LOG}.pairing"
            [[ "${FAKE_DEVICES:-ok}" == fail ]] && exit 1
        fi ;;
    create | run)
        _used "$@"
        for argument in "$@"; do
            [[ "${argument}" == OPENCLAW_DEVICE_PAIRING=* ]] && printf '%s\n' "${argument#*=}" > "${FAKE_DOCKER_LOG}.pairing"
        done
        if [[ "$1" == run && -n "${FAKE_RUN_SLEEP:-}" ]]; then
            sleep "${FAKE_RUN_SLEEP}" 9>&-
        fi
        # the probe of tests/opencode-delegation.sh for its stalled server ends
        # with curl exit 28 at once, so the runner does not wait for 30 probes
        # of a second each in every case
        [[ " $* " == *" --entrypoint curl "*" -m 1 "*"-stalled:4096/ "* ]] && exit 28
        # create and run -d print the id of the container they created; FAKE_CREATE
        # and FAKE_RUN_DETACHED make them fail, fail after a plausible id, or print no id
        if [[ "$1" == create || " $* " == *" -d "* ]]; then
            mode="${FAKE_CREATE:-ok}"
            [[ "$1" == run ]] && mode="${FAKE_RUN_DETACHED:-ok}"
            case "${mode}" in
                conflict) echo 'Conflict. The container name is already in use by container "abc"' >&2; exit 1 ;;
                failwithid) _id; exit 1 ;;
                noid) echo "created" ;;
                *) _id ;;
            esac
        fi ;;
    build)
        source=$(sed -n 's/^FROM //p')
        _build_sleep
        [[ "${FAKE_BUILD:-ok}" == fail ]] && { echo "build failed" >&2; exit 1; }
        args=("$@")
        for ((i = 1; i < ${#args[@]}; i++)); do
            [[ "${args[i]}" == --tag ]] && tag="${args[i+1]}"
        done
        origin=$(_origin "${source}") && echo "${origin}" > "$(_image_file "${tag}")" ;;
    image)
        # FAKE_RM_SLEEP: a removal that takes its time and notes when it ran to its end
        if [[ "$2" == rm && -n "${FAKE_RM_SLEEP:-}" ]]; then
            sleep "${FAKE_RM_SLEEP}" 9>&-
            echo "removal finished" >> "${FAKE_DOCKER_LOG}"
        fi
        [[ "$2" == rm && "${FAKE_RM:-ok}" == fail ]] && exit 1
        if [[ "$2" == rm && -n "${FAKE_IMAGES:-}" ]]; then
            rm -f "$(_image_file "$3")"
        fi
        if [[ "$2" == inspect && -n "${FAKE_IMAGES:-}" ]]; then
            [[ -f "$(_image_file "$3")" ]] || exit 1
        fi
        if [[ "$2" == ls ]]; then
            [[ "${FAKE_IMAGE_LS:-}" == fail ]] && exit 1
            if [[ -n "${FAKE_IMAGES:-}" ]]; then
                [[ -f "$(_image_file "${5#reference=}")" ]] && echo "0123456789ab"
                exit 0
            fi
            case "${FAKE_IMAGE_LS:-present}" in
                absent) ;;
                *) echo "0123456789ab" ;;
            esac
        fi ;;
esac
exit 0
FAKE
chmod +x "${WORK}/bin/docker"
export PATH="${WORK}/bin:${PATH}"
export FAKE_DOCKER_LOG="${WORK}/docker.log"
export FAKE_OWNER="${OWNER}"
export E2E_LOCK_DIR="${WORK}/locks"
FAKE_WORK="$(realpath "${WORK}")"
export FAKE_WORK
# the frames and records tests/subscription.sh writes, kept out of the checkout
export SCREENSHOT_DIR="${WORK}/screenshots"
# the newest Authentik release the runners of tests/oidc.sh and
# tests/forward-auth.sh read, from a file instead of GitHub
printf '{"tag_name":"version/2026.11.0"}' > "${WORK}/authentik-release.json"
export OPENCLAW_E2E_AUTHENTIK_RELEASES_URL="file://${FAKE_WORK}/authentik-release.json"
# the runners build the product from the checkout, also when this contract
# runs in a range of tests/test-range.sh, which takes the published images;
# the cases of that setting set it themselves
unset OPENCLAW_E2E_PUBLISHED_IMAGES

# a command of the fake log that changes a stack or starts something
CHANGES='^(rm|run|create|build|exec|start|restart|cp|tag) |^(network|volume|image) (rm|create) |^compose .* (down|up|build|run|exec)( |$)'
_changed() { grep -q -E "${CHANGES}" "${FAKE_DOCKER_LOG}"; }
# _after_start <pattern>: the commands the fake log holds after the first line of the pattern
_after_start() {
    local first
    first=$(grep -n -m 1 -E "$1" "${FAKE_DOCKER_LOG}" | cut -d: -f1)
    [[ -n "${first}" ]] && tail -n +$((first + 1)) "${FAKE_DOCKER_LOG}"
}

# _helper <work> [<root>]: the work in a shell that sourced stack.sh of the root (default this checkout)
_helper() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; eval "$3"' _ "${2:-${ROOT}}" "${STACK}" "$1" 2>&1)
    STATUS=$?
}

# _runner <runner> [<env>...]: the real runner under the fake docker, with the
# environment given and the arguments of RUNNER_ARGS
RUNNER_ARGS=()
_runner() {
    local runner="$1"
    shift
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env "$@" bash "${RUNNER_ROOT:-${ROOT}}/tests/${runner}" ${RUNNER_ARGS[@]+"${RUNNER_ARGS[@]}"} 2>&1)
    STATUS=$?
}

# _images: a fresh image store of the fake docker in which the shared tags
# mwaeckerlin/openclaw:* hold the images another checkout built in between
_images() {
    rm -rf "${WORK}/images"
    mkdir "${WORK}/images"
    for tag in gateway sandbox alert-relay; do echo "another-checkout" > "${WORK}/images/mwaeckerlin%openclaw:${tag}"; done
    : > "${FAKE_DOCKER_LOG}.used"
}
# _private_left <project>: a private tag of the project is still in the image store
_private_left() { compgen -G "${WORK}/images/$1:*" > /dev/null; }
_is_compose() { [[ " ${COMPOSE_RUNNERS[*]} " == *" $1 "* ]]; }
PRIVATE_BUILD="^compose --env-file /dev/null --project-directory ${ROOT} -f ${ROOT}/docker-compose.yml -f ${ROOT}/tests/private-image.yml build --quiet "

# _rule <regex> <status> <output>: one rule of the fake docker, see FAKE_RULES
_rule() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "${WORK}/rules"; }
# _has_line <text>: OUTPUT holds a line that is the text, or the text followed
# by a colon and the detail of a failure
_has_line() {
    local line
    while IFS= read -r line; do
        [[ "${line}" == "$1" || "${line}" == "$1:"* || ( "$1" == *": "* && "${line}" == "$1"* ) ]] && return 0
    done <<< "${OUTPUT}"
    return 1
}
# _observe <case> <runner> <expected line> <unexpected text or empty> [<env>…]:
# the runner under the rules written before; the case passes when its output
# holds the expected line and not the unexpected text
_observe() {
    local case="$1" runner="$2" expected="$3" unexpected="$4"
    _runner "${runner}" FAKE_RULES="${WORK}/rules" "${@:5}"
    if _has_line "${expected}" && { [[ -z "${unexpected}" ]] || ! grep -q -F -- "${unexpected}" <<< "${OUTPUT}"; }; then
        _pass "${case}"
    else
        _fail "${case}" "expected «${expected}»${unexpected:+ without «${unexpected}»}: $(grep -E '^  (PASS|FAIL)  ' <<< "${OUTPUT}" | tr '\n' ' ')"
    fi
    : > "${WORK}/rules"
}
HEALTH='^inspect --format \{\{\.State\.Health\.Status\}\}'
# _ends <verdict>: the verb of a case name, passes or fails
_ends() { if [[ "$1" == PASS ]]; then echo passes; else echo fails; fi; }
: > "${WORK}/rules"

echo "==> Ownership contract: tests/stack.sh and the runners of tests/, sections:${SELECTED% }"

if _section stack; then
# the own stack, and a successfully listed empty one, are removed under the project of the checkout
for listing in own empty; do
    FAKE_PS="${listing}" _helper 'COMPOSE=(docker compose -f x.yml); stack_down'
    if [[ ${STATUS} -eq 0 ]] && grep -q "^compose -f x.yml down --volumes --remove-orphans \[project=${STACK}-${OWNER}\]" "${FAKE_DOCKER_LOG}"; then
        _pass "${listing}_stack_is_removed_under_the_project_of_the_checkout"
    else
        _fail "${listing}_stack_is_removed_under_the_project_of_the_checkout" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
done

# a stack it cannot list, or one with a container, volume or network of another
# owner or without an owner label, also at the end of a list, stays
for kind in PS VOLUMES NETWORKS; do
    for listing in fail foreign unlabelled mixed; do
        env "FAKE_${kind}=${listing}" bash -c '
            : > "${FAKE_DOCKER_LOG}"
            source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); stack_down' _ "${ROOT}" "${STACK}" > "${WORK}/out" 2>&1
        STATUS=$?
        OUTPUT=$(<"${WORK}/out")
        if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"could not be listed"* || "${OUTPUT}" == *"another owner or without an owner label"* ]]; then
            _pass "${listing}_${kind,,}_keep_the_stack"
        else
            _fail "${listing}_${kind,,}_keep_the_stack" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"
        fi
    done
done

# a failing removal fails the helper
FAKE_PS=own FAKE_DOWN=fail _helper 'COMPOSE=(docker compose -f x.yml); stack_down'
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"failed, so it may still stand"* ]]; then
    _pass "failed_removal_fails_the_helper"
else
    _fail "failed_removal_fails_the_helper" "exit ${STATUS}: ${OUTPUT}"
fi

# without compose, the containers with their anonymous volumes, then the networks,
# then the volumes of the stack label are removed; a failed removal fails the helper
FAKE_PS=own FAKE_NETWORKS=own FAKE_VOLUMES=own _helper 'stack_down'
if [[ ${STATUS} -eq 0 ]] \
    && [[ "$(grep -o -E '^(rm -f -v|network rm|volume rm) [^ ]+' "${FAKE_DOCKER_LOG}" | paste -sd ',')" == "rm -f -v ${STACK}-${OWNER}-container-1,network rm ${STACK}-${OWNER}-network-1,volume rm ${STACK}-${OWNER}-volume-1" ]] \
    && grep -q "^ps -a --filter label=openclaw.e2e-stack=${STACK}-${OWNER} " "${FAKE_DOCKER_LOG}"; then
    _pass "plain_stack_is_removed_by_its_stack_label"
else
    _fail "plain_stack_is_removed_by_its_stack_label" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"
fi
for failing in FAKE_CONTAINER_RM FAKE_NETWORK_RM FAKE_VOLUME_RM; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env FAKE_PS=own FAKE_NETWORKS=own FAKE_VOLUMES=own "${failing}=fail" bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; stack_down' _ "${ROOT}" "${STACK}" 2>&1)
    STATUS=$?
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"failed, so it may still stand"* ]]; then
        _pass "failed_plain_removal_fails_the_helper_${failing#FAKE_}"
    else
        _fail "failed_plain_removal_fails_the_helper_${failing#FAKE_}" "exit ${STATUS}: ${OUTPUT}"
    fi
done

# a container is removed in the middle of a run only when an inspect that
# succeeded shows the owner label of this checkout and the stack label of this
# run; another stack, another owner or an inspect that fails refuses the
# removal, fails the helper and leaves the container
FAKE_INSPECT_LABELS=own _helper 'stack_rm x-1'
if [[ ${STATUS} -eq 0 ]] && grep -q "^rm -f -v x-1 " "${FAKE_DOCKER_LOG}"; then _pass "own_container_is_removed_in_the_run"; else _fail "own_container_is_removed_in_the_run" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_INSPECT_LABELS=foreign-stack _helper 'stack_rm x-1'
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"so this run does not use it and it stays"* ]] && ! grep -q "^rm " "${FAKE_DOCKER_LOG}"; then _pass "foreign_container_stays_in_the_run"; else _fail "foreign_container_stays_in_the_run" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_INSPECT_LABELS=foreign-owner _helper 'stack_rm x-1'
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"so this run does not use it and it stays"* ]] && ! grep -q "^rm " "${FAKE_DOCKER_LOG}"; then _pass "container_of_another_owner_stays_in_the_run"; else _fail "container_of_another_owner_stays_in_the_run" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
FAKE_INSPECT_LABELS=fail _helper 'stack_rm x-1'
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"could not be read"* ]] && ! grep -q "^rm " "${FAKE_DOCKER_LOG}"; then _pass "failed_label_inspect_keeps_the_container_in_the_run"; else _fail "failed_label_inspect_keeps_the_container_in_the_run" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi

# a container is used only by the 64-digit id the command that created it
# printed, once its labels are this run's; a failed create, also one that
# printed a plausible id, an output that is no id and a container of another
# stack leave STACK_CONTAINER empty and fail
_container() {
    _helper 'stack_container create --name x-1 img; status=$?; echo "id=${STACK_CONTAINER}"; exit ${status}'
}
FAKE_CREATE=ok _container
if [[ ${STATUS} -eq 0 && "${OUTPUT}" =~ id=[0-9a-f]{64} ]] && grep -q -E '^inspect --format .*openclaw.e2e-owner.* [0-9a-f]{64} ' "${FAKE_DOCKER_LOG}"; then _pass "created_container_is_used_by_its_returned_id"; else _fail "created_container_is_used_by_its_returned_id" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
for mode in conflict failwithid noid; do
    FAKE_CREATE="${mode}" _container
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"id=" ]] && ! grep -q '^inspect ' "${FAKE_DOCKER_LOG}"; then _pass "create_${mode}_uses_no_container"; else _fail "create_${mode}_uses_no_container" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
done
FAKE_INSPECT_LABELS=foreign-stack _container
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"id=" ]]; then _pass "created_container_of_another_stack_is_not_used"; else _fail "created_container_of_another_stack_is_not_used" "exit ${STATUS}: ${OUTPUT}"; fi

# a volume is used only when its labels read back are this run's: `docker
# volume create` also succeeds for a volume that exists; a network that exists
# fails its create
FAKE_VOLUME_LABELS=own _helper 'stack_volume v-1'
if [[ ${STATUS} -eq 0 ]]; then _pass "own_volume_is_used"; else _fail "own_volume_is_used" "exit ${STATUS}: ${OUTPUT}"; fi
for mode in foreign fail; do
    FAKE_VOLUME_LABELS="${mode}" _helper 'stack_volume v-1'
    if [[ ${STATUS} -ne 0 ]]; then _pass "volume_with_${mode}_labels_is_not_used"; else _fail "volume_with_${mode}_labels_is_not_used" "exit ${STATUS}: ${OUTPUT}"; fi
done
FAKE_NETWORK_CREATE=fail _helper 'stack_network n-1'
if [[ ${STATUS} -ne 0 ]]; then _pass "network_that_exists_is_not_used"; else _fail "network_that_exists_is_not_used" "exit ${STATUS}: ${OUTPUT}"; fi

# the images of this checkout are found by reference first; an absent one is left alone,
# a listing or a removal that fails fails, and nothing is pruned
_image_rm() { FAKE_IMAGE_LS="$1" FAKE_RM="$2" _helper 'stack_image_rm img:1'; }
_image_rm present ok
if [[ ${STATUS} -eq 0 ]] && grep -q "^image ls --quiet --filter reference=img:1" "${FAKE_DOCKER_LOG}" && grep -q "^image rm img:1" "${FAKE_DOCKER_LOG}" && ! grep -q "prune" "${FAKE_DOCKER_LOG}"; then _pass "image_is_listed_by_reference_then_removed"; else _fail "image_is_listed_by_reference_then_removed" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
_image_rm absent ok
if [[ ${STATUS} -eq 0 ]] && ! grep -q "^image rm" "${FAKE_DOCKER_LOG}"; then _pass "absent_image_is_not_removed"; else _fail "absent_image_is_not_removed" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
_image_rm fail ok
if [[ ${STATUS} -ne 0 ]] && ! grep -q "^image rm" "${FAKE_DOCKER_LOG}"; then _pass "failed_image_listing_fails_and_removes_nothing"; else _fail "failed_image_listing_fails_and_removes_nothing" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi
_image_rm present fail
if [[ ${STATUS} -ne 0 ]]; then _pass "failed_image_removal_fails"; else _fail "failed_image_removal_fails" "exit ${STATUS}: ${OUTPUT}"; fi

# the tag of a run is built from the image of `npm run build` with the labels of the stack
_helper 'stack_image mwaeckerlin/openclaw:gateway img:1'
if [[ ${STATUS} -eq 0 ]] && grep -q "^build --quiet --label openclaw.e2e-owner=${OWNER} --label openclaw.e2e-stack=${STACK}-${OWNER} --label claude.machine-run=[^ ]* --tag img:1 - " "${FAKE_DOCKER_LOG}"; then _pass "run_tag_is_built_with_the_labels_of_the_stack"; else _fail "run_tag_is_built_with_the_labels_of_the_stack" "exit ${STATUS}: ${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"; fi

# the final cleanup of a runner: it keeps the status of the work, and a green
# run turns red when the removal of the stack or of an image fails
# _finish <root> <work-status> <down> <image-rm>: a runner trap around work that exits with <work-status>
_finish() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_PS=own FAKE_DOWN="$3" FAKE_RM="$4" bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; COMPOSE=(docker compose -f x.yml); cleanup() { stack_down && stack_image_rm img:1; }; STACK_CLEANUP=cleanup; trap stack_finish EXIT; exit "$3"' _ "$1" "${STACK}" "$2" 2>&1)
    STATUS=$?
}
_finish "${ROOT}" 0 ok ok
if [[ ${STATUS} -eq 0 ]]; then _pass "green_run_stays_green_after_a_clean_cleanup"; else _fail "green_run_stays_green_after_a_clean_cleanup" "exit ${STATUS}: ${OUTPUT}"; fi
_finish "${ROOT}" 0 fail ok
if [[ ${STATUS} -ne 0 ]]; then _pass "green_run_turns_red_when_the_stack_removal_fails"; else _fail "green_run_turns_red_when_the_stack_removal_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_finish "${ROOT}" 0 ok fail
if [[ ${STATUS} -ne 0 ]]; then _pass "green_run_turns_red_when_the_image_removal_fails"; else _fail "green_run_turns_red_when_the_image_removal_fails" "exit ${STATUS}: ${OUTPUT}"; fi
_finish "${ROOT}" 3 fail fail
if [[ ${STATUS} -eq 3 ]]; then _pass "red_run_keeps_its_status_when_the_cleanup_fails"; else _fail "red_run_keeps_its_status_when_the_cleanup_fails" "exit ${STATUS}: ${OUTPUT}"; fi

for runner in "${COMPOSE_RUNNERS[@]}" "${PLAIN_RUNNERS[@]}"; do
    name="${runner%.sh}"
    project="${STACKS[${runner}]}-${OWNER}"

    # a stack it cannot list, or one with a container of another owner or without one, stays
    for listing in fail foreign unlabelled mixed; do
        _runner "${runner}" FAKE_PS="${listing}"
        if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"could not be listed"* || "${OUTPUT}" == *"another owner or without an owner label"* ]]; then
            _pass "${name}_keeps_the_stack_on_a_${listing}_listing"
        else
            _fail "${name}_keeps_the_stack_on_a_${listing}_listing" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
        fi
    done

    # a removal that fails at the start stops the runner before it builds or starts anything
    if [[ " ${COMPOSE_RUNNERS[*]} " == *" ${runner} "* ]]; then
        _runner "${runner}" FAKE_PS=own FAKE_DOWN=fail
    else
        _runner "${runner}" FAKE_PS=own FAKE_CONTAINER_RM=fail
    fi
    if [[ ${STATUS} -ne 0 ]] && ! grep -q -E '^(run|create|build|exec|start) |^(network|volume) create |^compose .* (up|build|run|exec)( |$)' "${FAKE_DOCKER_LOG}" && [[ "${OUTPUT}" == *"failed, so it may still stand"* ]]; then
        _pass "${name}_does_not_start_after_a_failed_removal"
    else
        _fail "${name}_does_not_start_after_a_failed_removal" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi

    # a start that fails stops the runner before it tests anything, and the cleanup still runs
    if [[ " ${COMPOSE_RUNNERS[*]} " == *" ${runner} "* ]]; then
        _runner "${runner}" FAKE_UP=fail
        START='^compose .* up '
        CLEANED='^compose .* down '
    else
        _runner "${runner}" FAKE_BUILD=fail
        START='^compose .* build '
        CLEANED='^ps -a --filter label=openclaw.e2e-stack='
    fi
    AFTER=$(_after_start "${START}")
    if [[ ${STATUS} -ne 0 ]] && grep -q -E "${START}.*\[project=${project}\]" "${FAKE_DOCKER_LOG}" \
        && ! grep -q -E '^(run|create|exec|start|restart|cp) |^(network|volume) create |^compose .* (up|run|exec|ps)( |$)' <<< "${AFTER}" \
        && grep -q -E "${CLEANED}" <<< "${AFTER}"; then
        _pass "${name}_stops_after_a_failed_start"
    else
        _fail "${name}_stops_after_a_failed_start" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi

    # the lock of the stack is held: the runner touches nothing
    mkdir -p "${E2E_LOCK_DIR}"
    exec 8> "${E2E_LOCK_DIR}/e2e-${STACKS[${runner}]}.lock"
    flock -n 8
    _runner "${runner}" FAKE_PS=own
    exec 8>&-
    if [[ ${STATUS} -ne 0 ]] && [[ ! -s "${FAKE_DOCKER_LOG}" ]] && [[ "${OUTPUT}" == *"another command of the stack ${STACKS[${runner}]}"* ]]; then
        _pass "${name}_changes_nothing_while_the_lock_is_held"
    else
        _fail "${name}_changes_nothing_while_the_lock_is_held" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
done

# an MCP gateway image older than 1.1.11 stops the forward-auth runner before the
# start, with the version named, and the cleanup still runs
_runner forward-auth.sh FAKE_MCP_VERSION=1.1.10
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"«1.1.10»"* ]] && ! grep -q -E '^compose .* up ' "${FAKE_DOCKER_LOG}" \
    && grep -q -E "^compose .* down .*\[project=${STACKS[forward-auth.sh]}-${OWNER}\]" <<< "$(_after_start '^compose .* run .*--entrypoint /usr/bin/node openclaw-mcp-gateway ')"; then
    _pass "forward-auth_stops_before_the_start_on_an_mcp_gateway_older_than_1.1.11"
else
    _fail "forward-auth_stops_before_the_start_on_an_mcp_gateway_older_than_1.1.11" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi

# a newest Authentik release that cannot be read stops the runners of the two
# Authentik stacks before they change or build anything, with the address named
for runner in oidc.sh forward-auth.sh; do
    _runner "${runner}" "OPENCLAW_E2E_AUTHENTIK_RELEASES_URL=file://${FAKE_WORK}/no-release.json"
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"could not be read from file://${FAKE_WORK}/no-release.json"* ]] \
        && ! _changed; then
        _pass "${runner%.sh}_stops_when_the_newest_authentik_release_cannot_be_read"
    else
        _fail "${runner%.sh}_stops_when_the_newest_authentik_release_cannot_be_read" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
done

# the ranges of the pipeline select a former release of the migration test and
# a browser engine of the forward-auth test; a selection runs only what it
# names, and one that names nothing known stops the runner before it changes
# anything
_runner state-migration.sh OPENCLAW_E2E_MIGRATION_RELEASES=2026.9.6
if grep -q -F "openclaw/openclaw:2026.9.6" "${FAKE_DOCKER_LOG}" && ! grep -q -F "alpine/openclaw:2026.6.9" "${FAKE_DOCKER_LOG}"; then
    _pass "migration_runs_only_the_selected_former_release"
else
    _fail "migration_runs_only_the_selected_former_release" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi
while IFS='|' read -r name runner setting expected; do
    _runner "${runner}" "${setting}" < /dev/null
    if [[ ${STATUS} -eq 2 && "${OUTPUT}" == *"${expected}"* ]] && ! _changed; then
        _pass "${name}"
    else
        _fail "${name}" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
done << 'SELECTIONS'
migration_stops_on_an_unknown_former_release|state-migration.sh|OPENCLAW_E2E_MIGRATION_RELEASES=2026.1.1|names 2026.1.1, which is none of the former releases
migration_stops_on_a_selection_without_a_release|state-migration.sh|OPENCLAW_E2E_MIGRATION_RELEASES=,|names no former release
migration_stops_on_a_release_named_twice|state-migration.sh|OPENCLAW_E2E_MIGRATION_RELEASES=2026.9.6,2026.9.6|names 2026.9.6 twice
forward-auth_stops_on_an_unknown_browser_engine|forward-auth.sh|OPENCLAW_E2E_ENGINES=webkit|OPENCLAW_E2E_ENGINES is 'webkit'
SELECTIONS

# the variables the compose files require are defined before the first compose
# call, with none of them in the environment of the runner; the fake compose
# refuses a missing one like compose does
for runner in "${COMPOSE_RUNNERS[@]}"; do
    _runner "${runner}" -u E2E_OWNER FAKE_PS=own FAKE_DOWN=fail
    if [[ "${OUTPUT}" != *"required variable"* ]] && grep -q -E '^compose .* down ' "${FAKE_DOCKER_LOG}"; then
        _pass "${runner%.sh}_defines_the_required_variables_before_the_first_compose_call"
    else
        _fail "${runner%.sh}_defines_the_required_variables_before_the_first_compose_call" "${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
done

# the subnet of a checkout and the address of its trusted proxy follow from the owner hash
for case in c3a7f15e:10.131.167.16/28:10.131.167.26 ffffffff:10.191.255.240/28:10.191.255.250 00000000:10.128.0.0/28:10.128.0.10; do
    IFS=: read -r owner subnet address <<< "${case}"
    GOT=$(bash -c 'source "$1/tests/stack.sh"; stack_net "$2"; echo "${E2E_SUBNET} $(stack_address 10)"' _ "${ROOT}" "${owner}" 2>&1)
    if [[ "${GOT}" == "${subnet} ${address}" ]]; then _pass "subnet_and_proxy_address_of_owner_${owner}"; else _fail "subnet_and_proxy_address_of_owner_${owner}" "expected ${subnet} ${address}, got ${GOT}"; fi
done
SECOND=$((128 + 0x${OWNER:0:2} % 64))
SUBNET="10.${SECOND}.$((0x${OWNER:2:2})).$((16 * (0x${OWNER:4:2} % 16)))/28"
PROXY="10.${SECOND}.$((0x${OWNER:2:2})).$((16 * (0x${OWNER:4:2} % 16) + 10))"
OIDC_PROJECT="${STACKS[oidc.sh]}-${OWNER}"

# the oidc runner hands the subnet and the proxy address of this checkout to compose
_runner oidc.sh FAKE_UP=fail
if grep -q -E "^compose .* up .*\[project=${OIDC_PROJECT}\] \[subnet=${SUBNET//./\\.}\] \[proxy=${PROXY//./\\.}\]" "${FAKE_DOCKER_LOG}" \
    && ! grep -q '10\.231\.57' "${ROOT}/tests/oidc/docker-compose.yml" "${ROOT}/tests/oidc.sh"; then
    _pass "oidc_stack_takes_the_subnet_and_proxy_address_of_the_checkout"
else
    _fail "oidc_stack_takes_the_subnet_and_proxy_address_of_the_checkout" "expected ${SUBNET} and ${PROXY}: $(cat "${FAKE_DOCKER_LOG}")"
fi

# an overlap with another docker network, or a listing that fails, stops the oidc
# runner before it creates or removes anything, with the subnet and the network named
for case in "same|busy_net ${SUBNET}|busy_net" "enclosing|wide_net 10.${SECOND}.0.0/16|wide_net" "listing|fail|could not be listed" "inspect|fail-inspect|could not be read"; do
    IFS='|' read -r label networks expected <<< "${case}"
    if [[ "${networks}" == fail ]]; then
        _runner oidc.sh FAKE_NETWORK_IDS=fail
    elif [[ "${networks}" == fail-inspect ]]; then
        _runner oidc.sh FAKE_NETWORK_IDS=n1 FAKE_NETWORK_SUBNETS=fail
    else
        _runner oidc.sh FAKE_NETWORK_IDS=n1 "FAKE_NETWORK_SUBNETS=${networks}"
    fi
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"${SUBNET}"* && "${OUTPUT}" == *"${expected}"* ]] && ! _changed && ! grep -q '^compose ' "${FAKE_DOCKER_LOG}"; then
        _pass "oidc_refuses_an_overlap_${label}_before_it_creates_or_removes_anything"
    else
        _fail "oidc_refuses_an_overlap_${label}_before_it_creates_or_removes_anything" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
    fi
done

# networks without an overlap, IPv6 subnets and the network of the own project let the oidc runner start
_runner oidc.sh FAKE_UP=fail FAKE_NETWORK_IDS=n1 "FAKE_NETWORK_SUBNETS=bridge 172.17.0.0/16 fd00::/64\n${OIDC_PROJECT}_proxy-gateway ${SUBNET}"
if grep -q -E '^compose .* up ' "${FAKE_DOCKER_LOG}"; then _pass "oidc_starts_beside_networks_without_an_overlap"; else _fail "oidc_starts_beside_networks_without_an_overlap" "${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"; fi
# the neighbours of a /28 share no address with it, a /29 inside it does
for case in "10.131.167.0/28:0" "10.131.167.32/28:0" "10.131.167.24/29:1" "10.131.167.31/32:1"; do
    other="${case%:*}"
    FAKE_NETWORK_IDS=n1 FAKE_NETWORK_SUBNETS="other ${other}" _helper 'stack_subnet_free 10.131.167.16/28'
    if [[ "${case##*:}" == 1 && ${STATUS} -ne 0 ]] || [[ "${case##*:}" == 0 && ${STATUS} -eq 0 ]]; then
        _pass "subnet_10.131.167.16/28_beside_${other}"
    else
        _fail "subnet_10.131.167.16/28_beside_${other}" "exit ${STATUS}: ${OUTPUT}"
    fi
done

# negative on a copy: without the owner check, the foreign stack is removed
mkdir -p "${WORK}/blind/tests"
BLIND=$(<"${ROOT}/tests/stack.sh")
CHECK='if [[ "${owner}" != "${E2E_OWNER}" ]]; then'
BLIND="${BLIND/"${CHECK}"/"if false; then"}"
if [[ "${BLIND}" != "$(<"${ROOT}/tests/stack.sh")" ]]; then
    printf '%s\n' "${BLIND}" > "${WORK}/blind/tests/stack.sh"
    FAKE_PS=foreign _helper 'COMPOSE=(docker compose -f x.yml); stack_down' "${WORK}/blind"
    if [[ ${STATUS} -eq 0 ]] && grep -q -E '^compose .* down ' "${FAKE_DOCKER_LOG}"; then _pass "mutant_without_the_owner_check_removes_the_foreign_stack"; else _fail "mutant_without_the_owner_check_removes_the_foreign_stack" "exit ${STATUS}: ${OUTPUT}"; fi
else
    _fail "mutant_of_the_owner_check_was_built" "the owner check of stack_owned has another form"
fi

# negative on a copy: without the red status of a failed cleanup, a green run stays green
mkdir -p "${WORK}/lenient/tests"
LENIENT=$(<"${ROOT}/tests/stack.sh")
RED='[[ ${status} -eq 0 ]] && status=1'
LENIENT="${LENIENT/"${RED}"/":"}"
if [[ "${LENIENT}" != "$(<"${ROOT}/tests/stack.sh")" ]]; then
    printf '%s\n' "${LENIENT}" > "${WORK}/lenient/tests/stack.sh"
    _finish "${WORK}/lenient" 0 fail ok
    if [[ ${STATUS} -eq 0 ]]; then _pass "mutant_without_the_red_cleanup_stays_green"; else _fail "mutant_without_the_red_cleanup_stays_green" "exit ${STATUS}: ${OUTPUT}"; fi
else
    _fail "mutant_of_the_red_cleanup_was_built" "stack_finish has another form"
fi

# negative on a copy: a runner that goes on after a failed start tests a stack that does not run
mkdir -p "${WORK}/careless/tests"
cp "${ROOT}/tests/stack.sh" "${WORK}/careless/tests/stack.sh"
CARELESS=$(<"${ROOT}/tests/stack-security.sh")
STOP='>/dev/null || exit 1
GATEWAY='
CARELESS="${CARELESS/"${STOP}"/">/dev/null
GATEWAY="}"
if [[ "${CARELESS}" != "$(<"${ROOT}/tests/stack-security.sh")" ]]; then
    printf '%s\n' "${CARELESS}" > "${WORK}/careless/tests/stack-security.sh"
    RUNNER_ROOT="${WORK}/careless" _runner stack-security.sh FAKE_UP=fail
    if grep -q -E '^compose .* ps ' <<< "$(_after_start '^compose .* up ')"; then _pass "mutant_without_the_start_check_goes_on"; else _fail "mutant_without_the_start_check_goes_on" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
else
    _fail "mutant_of_the_start_check_was_built" "the start of tests/stack-security.sh has another form"
fi
fi

# ---- the images a runner tests: built from this checkout under private tags ----
if _section images; then
# OPENCLAW_E2E_PUBLISHED_IMAGES=true: a runner builds nothing from the checkout
# and takes the image docker-compose.yml names under its private tag; that
# image missing on the machine, or another value, stops it before it builds
SANDBOX_PROJECT="${STACKS[sandbox-image.sh]}-${OWNER}"
_images
_runner sandbox-image.sh FAKE_IMAGES="${WORK}/images" OPENCLAW_E2E_PUBLISHED_IMAGES=true
if grep -q -E '^image inspect mwaeckerlin/openclaw:sandbox( |$)' "${FAKE_DOCKER_LOG}" \
    && grep -q -E "^build .*--tag ${SANDBOX_PROJECT}:sandbox " "${FAKE_DOCKER_LOG}" \
    && ! grep -q -E '^compose .* build' "${FAKE_DOCKER_LOG}"; then
    _pass "published_images_are_taken_without_a_build"
else
    _fail "published_images_are_taken_without_a_build" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi
_images
rm -f "${WORK}/images/mwaeckerlin%openclaw:sandbox"
_runner sandbox-image.sh FAKE_IMAGES="${WORK}/images" OPENCLAW_E2E_PUBLISHED_IMAGES=true
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"mwaeckerlin/openclaw:sandbox is not on this machine"* ]] && ! grep -q -E '^(build|compose .* build) ' "${FAKE_DOCKER_LOG}"; then
    _pass "missing_published_image_stops_the_runner"
else
    _fail "missing_published_image_stops_the_runner" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi
_runner sandbox-image.sh OPENCLAW_E2E_PUBLISHED_IMAGES=maybe
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"OPENCLAW_E2E_PUBLISHED_IMAGES is 'maybe'"* ]] && ! grep -q -E '^(build|compose .* build) ' "${FAKE_DOCKER_LOG}"; then
    _pass "invalid_published_images_setting_stops_the_runner"
else
    _fail "invalid_published_images_setting_stops_the_runner" "exit ${STATUS}: ${OUTPUT: -300}; $(cat "${FAKE_DOCKER_LOG}")"
fi

# every runner builds the product of this checkout under its private tags and
# tests only those, while the shared tags hold the images of another checkout;
# its private tags are gone after the run
for runner in "${COMPOSE_RUNNERS[@]}" "${PLAIN_RUNNERS[@]}"; do
    name="${runner%.sh}"
    project="${STACKS[${runner}]}-${OWNER}"
    _images
    if _is_compose "${runner}"; then
        _runner "${runner}" FAKE_IMAGES="${WORK}/images" FAKE_UP=fail
    else
        _runner "${runner}" FAKE_IMAGES="${WORK}/images"
    fi
    USED=$(<"${FAKE_DOCKER_LOG}.used")
    if [[ -n "${USED}" ]] && ! grep -q -v " checkout:${ROOT}$" <<< "${USED}" && grep -q -E "${PRIVATE_BUILD}" "${FAKE_DOCKER_LOG}" && ! _private_left "${project}"; then
        _pass "${name}_tests_the_product_built_from_this_checkout_beside_a_swapped_shared_tag"
    else
        _fail "${name}_tests_the_product_built_from_this_checkout_beside_a_swapped_shared_tag" "used: ${USED:-nothing}; images left: $(ls "${WORK}/images"); ${OUTPUT: -300}"
    fi
done

# an image given as the argument of a runner is the one it tests: the swapped
# shared tag given explicitly is what the run uses, without a private build
for runner in "${PLAIN_RUNNERS[@]}"; do
    name="${runner%.sh}"
    project="${STACKS[${runner}]}-${OWNER}"
    product=gateway
    [[ "${runner}" == sandbox-image.sh || "${runner}" == opencode-delegation.sh ]] && product=sandbox
    _images
    RUNNER_ARGS=("mwaeckerlin/openclaw:${product}")
    _runner "${runner}" FAKE_IMAGES="${WORK}/images"
    RUNNER_ARGS=()
    USED=$(<"${FAKE_DOCKER_LOG}.used")
    if [[ -n "${USED}" ]] && ! grep -q -v " another-checkout$" <<< "${USED}" && ! grep -q -E "${PRIVATE_BUILD}" "${FAKE_DOCKER_LOG}" \
        && grep -q -E "^build --quiet .* --tag ${project}:${product} - " "${FAKE_DOCKER_LOG}" && ! _private_left "${project}"; then
        _pass "${name}_tests_an_explicit_image_argument_as_given"
    else
        _fail "${name}_tests_an_explicit_image_argument_as_given" "used: ${USED:-nothing}; images left: $(ls "${WORK}/images"); ${OUTPUT: -300}"
    fi
done
fi

# ---- interruptions: the traps of stack_trap through the real runners ----
if _section interruptions; then
# _interrupt <signal> <seconds> <runner> [<env>...]: the real runner, ended
# with the signal after the seconds; the image store is fresh
_interrupt() {
    local signal="$1" after="$2" runner="$3"
    shift 3
    _images
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env FAKE_IMAGES="${WORK}/images" "$@" timeout --preserve-status --signal="${signal}" "${after}" bash "${RUNNER_ROOT:-${ROOT}}/tests/${runner}" 2>&1)
    STATUS=$?
}
STARTED='^(run|create|exec|start|cp) |^compose .* (up|run|exec)( |$)'

# a TERM while the private build runs ends every runner with 143 once the
# build has ended, starts nothing, and the cleanup removes the tag the build wrote
for runner in "${COMPOSE_RUNNERS[@]}" "${PLAIN_RUNNERS[@]}"; do
    name="${runner%.sh}"
    project="${STACKS[${runner}]}-${OWNER}"
    _interrupt TERM 1 "${runner}" FAKE_BUILD_SLEEP=3
    if [[ ${STATUS} -eq 143 ]] && ! _private_left "${project}" && grep -q "^image rm ${project}:" "${FAKE_DOCKER_LOG}" \
        && ! grep -q -E "${STARTED}" <<< "$(_after_start "${PRIVATE_BUILD}")"; then
        _pass "${name}_term_during_the_private_build_ends_with_143_and_leaves_no_private_tag"
    else
        _fail "${name}_term_during_the_private_build_ends_with_143_and_leaves_no_private_tag" "exit ${STATUS}; images left: $(ls "${WORK}/images"); $(cat "${FAKE_DOCKER_LOG}")"
    fi
done

for runner in "${PLAIN_RUNNERS[@]}"; do
    name="${runner%.sh}"
    project="${STACKS[${runner}]}-${OWNER}"

    # INT during the private build: 130, and the same cleanup
    _interrupt INT 1 "${runner}" FAKE_BUILD_SLEEP=3
    if [[ ${STATUS} -eq 130 ]] && ! _private_left "${project}" && grep -q "^image rm ${project}:" "${FAKE_DOCKER_LOG}"; then
        _pass "${name}_int_during_the_private_build_ends_with_130_and_leaves_no_private_tag"
    else
        _fail "${name}_int_during_the_private_build_ends_with_130_and_leaves_no_private_tag" "exit ${STATUS}; images left: $(ls "${WORK}/images"); $(cat "${FAKE_DOCKER_LOG}")"
    fi

    # TERM while the check runs a container: 143, the containers of the stack
    # and the private tag are removed
    _interrupt TERM 1 "${runner}" FAKE_RUN_SLEEP=4
    AFTER=$(_after_start "${PRIVATE_BUILD}")
    if [[ ${STATUS} -eq 143 ]] && ! _private_left "${project}" && grep -q '^ps -a --filter label=openclaw.e2e-stack=' <<< "${AFTER}"; then
        _pass "${name}_term_during_the_check_ends_with_143_and_cleans_up"
    else
        _fail "${name}_term_during_the_check_ends_with_143_and_cleans_up" "exit ${STATUS}; images left: $(ls "${WORK}/images"); $(cat "${FAKE_DOCKER_LOG}")"
    fi

    # a lookup or a removal of the private tag that fails during the cleanup
    # after the signal is reported, keeps 143 and leaves the tag
    _interrupt TERM 1 "${runner}" FAKE_RUN_SLEEP=4 FAKE_IMAGE_LS=fail
    if [[ ${STATUS} -eq 143 && "${OUTPUT}" == *"could not be listed, so it stays"* ]] && _private_left "${project}"; then
        _pass "${name}_failed_private_tag_lookup_after_a_signal_keeps_143"
    else
        _fail "${name}_failed_private_tag_lookup_after_a_signal_keeps_143" "exit ${STATUS}: ${OUTPUT: -300}"
    fi
    _interrupt TERM 1 "${runner}" FAKE_RUN_SLEEP=4 FAKE_RM=fail
    if [[ ${STATUS} -eq 143 && "${OUTPUT}" == *"the final cleanup failed"* ]] && _private_left "${project}"; then
        _pass "${name}_failed_private_tag_removal_after_a_signal_keeps_143"
    else
        _fail "${name}_failed_private_tag_removal_after_a_signal_keeps_143" "exit ${STATUS}: ${OUTPUT: -300}"
    fi
done

# a TERM right after stack_run started its child, before STACK_CHILD names it:
# the runner ends with 143 only after that child has ended, so the cleanup
# finds what the child wrote, such as the private tag of a build. timeout
# sends TERM to its whole process group, which ends the foreground sleep at
# once, while the child ignores it
CHILD_MARK="${WORK}/child-ended"
OUTPUT=$(timeout --preserve-status --signal=TERM 2 bash -c 'source "$1/tests/stack.sh"; stack_trap true; ( trap "" TERM; sleep 3; : > "$2" ) > /dev/null 2>&1 & sleep 5' _ "${ROOT}" "${CHILD_MARK}" 2>&1)
STATUS=$?
if [[ ${STATUS} -eq 143 && -e "${CHILD_MARK}" ]]; then
    _pass "term_before_the_child_is_named_waits_for_the_child"
else
    _fail "term_before_the_child_is_named_waits_for_the_child" "exit ${STATUS}, child ended before the runner: $([[ -e "${CHILD_MARK}" ]] && echo yes || echo no): ${OUTPUT: -300}"
fi

# the lock of the stack stays held until the cleanup after a signal has ended
LOCKFILE="${E2E_LOCK_DIR}/e2e-${STACKS[gateway-image.sh]}.lock"
_images
: > "${FAKE_DOCKER_LOG}"
env FAKE_IMAGES="${WORK}/images" FAKE_RUN_SLEEP=4 FAKE_RM_SLEEP=2 timeout --preserve-status --signal=TERM 1 bash "${ROOT}/tests/gateway-image.sh" > "${WORK}/lockheld.out" 2>&1 &
WRAPPER=$!
for _ in $(seq 1 100); do grep -q "^image rm " "${FAKE_DOCKER_LOG}" && break; sleep 0.1; done
if flock -n "${LOCKFILE}" true; then DURING=free; else DURING=held; fi
wait "${WRAPPER}"
STATUS=$?
if flock -n "${LOCKFILE}" true; then AFTER=free; else AFTER=held; fi
if [[ "${DURING}" == held && "${AFTER}" == free && ${STATUS} -eq 143 ]]; then _pass "lock_stays_held_while_the_cleanup_after_a_signal_runs"; else _fail "lock_stays_held_while_the_cleanup_after_a_signal_runs" "during ${DURING}, after ${AFTER}, exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi

# _twice <root>: tests/gateway-image.sh of the root gets TERM after 1s from the
# inner timeout, which sends it to the runner alone, while its private build of
# 2s runs, and a second TERM after 3.5s from the outer timeout, which sends it
# to the whole process group while the removal of the private tag takes 4s;
# DURING is whether the lock was held during that removal, AFTER whether it is
# after the runner ended, and the log notes the end of the runner
_twice() {
    local runner
    _images
    : > "${FAKE_DOCKER_LOG}"
    env FAKE_IMAGES="${WORK}/images" FAKE_BUILD_SLEEP=2 FAKE_RM_SLEEP=4 \
        timeout --preserve-status --signal=TERM 3.5 timeout --foreground --preserve-status --signal=TERM 1 \
        bash "$1/tests/gateway-image.sh" > "${WORK}/twice.out" 2>&1 &
    runner=$!
    for _ in $(seq 1 100); do grep -q "^image rm " "${FAKE_DOCKER_LOG}" && break; sleep 0.1; done
    sleep 1.5
    if flock -n "$2" true; then DURING=free; else DURING=held; fi
    wait "${runner}"
    STATUS=$?
    echo "runner ended" >> "${FAKE_DOCKER_LOG}"
    if flock -n "$2" true; then AFTER=free; else AFTER=held; fi
}
# _finished_before_the_end: the removal ran to its end before the runner ended
_finished_before_the_end() {
    local finished ended
    finished=$(grep -n -m 1 "^removal finished" "${FAKE_DOCKER_LOG}" | cut -d: -f1)
    ended=$(grep -n -m 1 "^runner ended" "${FAKE_DOCKER_LOG}" | cut -d: -f1)
    [[ -n "${finished}" && -n "${ended}" && ${finished} -lt ${ended} ]]
}
# a second TERM during the cleanup ends neither the runner nor the removal: the
# lock stays held until the removal ended, is free after, and the status is 143
_twice "${ROOT}" "${LOCKFILE}"
if [[ "${DURING}" == held && "${AFTER}" == free && ${STATUS} -eq 143 ]] && _finished_before_the_end && ! _private_left "${STACKS[gateway-image.sh]}-${OWNER}"; then
    _pass "second_term_during_the_cleanup_does_not_end_the_runner_and_the_lock_stays_held"
else
    _fail "second_term_during_the_cleanup_does_not_end_the_runner_and_the_lock_stays_held" "during ${DURING}, after ${AFTER}, exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"
fi
# negative on a copy: a cleanup that resets INT and TERM instead of ignoring
# them is ended by the second TERM before the removal ran to its end
mkdir -p "${WORK}/twice/tests"
TWICE=$(<"${ROOT}/tests/stack.sh")
TWICE="${TWICE/"    trap '' INT TERM"/"    trap - INT TERM"}"
if [[ "${TWICE}" != "$(<"${ROOT}/tests/stack.sh")" ]]; then
    printf '%s\n' "${TWICE}" > "${WORK}/twice/tests/stack.sh"
    cp "${ROOT}/tests/gateway-image.sh" "${WORK}/twice/tests/gateway-image.sh"
    _twice "${WORK}/twice" "${E2E_LOCK_DIR}/e2e-${STACKS[gateway-image.sh]}.lock"
    # a removal the second TERM did not end would note its end within 4s
    sleep 4.5
    if ! _finished_before_the_end; then _pass "mutant_that_resets_int_and_term_in_the_cleanup_is_ended_by_the_second_term"; else _fail "mutant_that_resets_int_and_term_in_the_cleanup_is_ended_by_the_second_term" "exit ${STATUS}: $(cat "${FAKE_DOCKER_LOG}")"; fi
else
    _fail "mutant_of_the_ignored_second_term_was_built" "stack_finish has another form"
fi

# the normal ends of a run through stack_trap: green stays green, red keeps its
# status, both remove the private tag, and a failed removal turns green red
_ended() {
    _images
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env FAKE_IMAGES="${WORK}/images" "${@:2}" bash -c 'source "$1/tests/stack.sh"; stack_use "$2"; stack_trap stack_cleanup; stack_private_build openclaw-gateway || exit 1; exit "$3"' _ "${ROOT}" "${STACK}" "$1" 2>&1)
    STATUS=$?
}
_ended 0
if [[ ${STATUS} -eq 0 ]] && ! _private_left "${STACK}-${OWNER}" && grep -q "^image rm ${STACK}-${OWNER}:gateway" "${FAKE_DOCKER_LOG}"; then _pass "green_private_build_run_stays_green_and_removes_its_tag"; else _fail "green_private_build_run_stays_green_and_removes_its_tag" "exit ${STATUS}: ${OUTPUT}"; fi
_ended 3
if [[ ${STATUS} -eq 3 ]] && ! _private_left "${STACK}-${OWNER}"; then _pass "red_private_build_run_keeps_its_status_and_removes_its_tag"; else _fail "red_private_build_run_keeps_its_status_and_removes_its_tag" "exit ${STATUS}: ${OUTPUT}"; fi
_ended 0 FAKE_RM=fail
if [[ ${STATUS} -eq 1 ]] && _private_left "${STACK}-${OWNER}"; then _pass "failed_private_tag_removal_turns_a_green_run_red"; else _fail "failed_private_tag_removal_turns_a_green_run_red" "exit ${STATUS}: ${OUTPUT}"; fi

# negative on a copy: without the INT and TERM traps, the runner ends while
# the build still runs, its cleanup finds no tag yet, and the build leaves it
mkdir -p "${WORK}/trapless/tests"
TRAPLESS=$(<"${ROOT}/tests/stack.sh")
TRAPS="    trap '_stack_interrupted 130' INT
    trap '_stack_interrupted 143' TERM"
TRAPLESS="${TRAPLESS/"${TRAPS}"/"    :"}"
if [[ "${TRAPLESS}" != "$(<"${ROOT}/tests/stack.sh")" ]]; then
    printf '%s\n' "${TRAPLESS}" > "${WORK}/trapless/tests/stack.sh"
    cp "${ROOT}/tests/gateway-image.sh" "${WORK}/trapless/tests/gateway-image.sh"
    RUNNER_ROOT="${WORK}/trapless" _interrupt TERM 1 gateway-image.sh FAKE_BUILD_SLEEP=3
    TRAPLESS_PROJECT="${STACKS[gateway-image.sh]}-$(printf '%s' "${WORK}/trapless" | sha256sum | cut -c1-8)"
    for _ in $(seq 1 50); do _private_left "${TRAPLESS_PROJECT}" && break; sleep 0.1; done
    if _private_left "${TRAPLESS_PROJECT}"; then _pass "mutant_without_the_signal_traps_leaves_the_private_tag"; else _fail "mutant_without_the_signal_traps_leaves_the_private_tag" "exit ${STATUS}; images: $(ls "${WORK}/images"); $(cat "${FAKE_DOCKER_LOG}")"; fi
else
    _fail "mutant_of_the_signal_traps_was_built" "stack_trap has another form"
fi
fi

# ---- the .env of the checkout: no compose call of a runner reads it ----
if _section env; then
# _env_check <copy>: a copy of the runners with a synthetic .env at its root
# whose marker must reach no compose call; the private build of
# tests/gateway-image.sh and the compose calls of tests/stack-security.sh,
# whose project directory is the root, run under the fake docker
ENV_MARKER="openclaw-env-marker-$$-${RANDOM}"
_env_check() {
    mkdir -p "$1/tests"
    echo "OPENCLAW_GATEWAY_TOKEN=${ENV_MARKER}" > "$1/.env"
    cp "${ROOT}/tests/gateway-image.sh" "${ROOT}/tests/stack-security.sh" "$1/tests/"
    [[ -f "$1/tests/stack.sh" ]] || cp "${ROOT}/tests/stack.sh" "$1/tests/stack.sh"
    : > "${WORK}/env.log"
    _images
    RUNNER_ROOT="$1" _runner gateway-image.sh FAKE_IMAGES="${WORK}/images" FAKE_RUN_DETACHED=conflict
    cat "${FAKE_DOCKER_LOG}" >> "${WORK}/env.log"
    RUNNER_ROOT="$1" _runner stack-security.sh FAKE_UP=fail
    cat "${FAKE_DOCKER_LOG}" >> "${WORK}/env.log"
}
_env_check "${WORK}/envcheck"
if grep -q -F "compose --env-file /dev/null --project-directory ${FAKE_WORK}/envcheck " "${WORK}/env.log" \
    && grep -q -E '^compose .* up ' "${WORK}/env.log" \
    && ! grep -q -F "${ENV_MARKER}" "${WORK}/env.log" && ! grep -q -F "ENV-FILE ${FAKE_WORK}/envcheck/.env" "${WORK}/env.log"; then
    _pass "private_build_and_root_compose_calls_read_no_project_env"
else
    _fail "private_build_and_root_compose_calls_read_no_project_env" "$(grep -E '^(ENV-|compose )' "${WORK}/env.log")"
fi
# negative on a copy: a private build without its empty env file reads the .env
mkdir -p "${WORK}/envread/tests"
ENVREAD=$(<"${ROOT}/tests/stack.sh")
ENVREAD="${ENVREAD/"docker compose --env-file /dev/null --project-directory"/"docker compose --project-directory"}"
if [[ "${ENVREAD}" != "$(<"${ROOT}/tests/stack.sh")" ]]; then
    printf '%s\n' "${ENVREAD}" > "${WORK}/envread/tests/stack.sh"
    _env_check "${WORK}/envread"
    if grep -q -F "ENV-READ OPENCLAW_GATEWAY_TOKEN=${ENV_MARKER}" "${WORK}/env.log"; then _pass "mutant_without_the_empty_env_file_reads_the_project_env"; else _fail "mutant_without_the_empty_env_file_reads_the_project_env" "$(grep -E '^(ENV-|compose )' "${WORK}/env.log")"; fi
else
    _fail "mutant_of_the_empty_env_file_was_built" "stack_private_build has another form"
fi
fi

# ---- containers: created, checked by their id, never taken by their name ----
if _section containers; then
# a create that fails, also one that printed a plausible id, copies nothing
# into and starts nothing of the name it asked for; the create that succeeded
# is used by its id
for runner in gateway-image.sh hindsight-banks.sh; do
    name="${runner%.sh}"
    mode=conflict
    [[ "${runner}" == hindsight-banks.sh ]] && mode=failwithid
    _runner "${runner}" FAKE_CREATE="${mode}"
    if grep -q '^create ' "${FAKE_DOCKER_LOG}" && ! grep -q -E '^(cp|start) ' "${FAKE_DOCKER_LOG}"; then
        _pass "${name}_uses_nothing_of_a_failed_create_${mode}"
    else
        _fail "${name}_uses_nothing_of_a_failed_create_${mode}" "$(grep -E '^(create|cp|start) ' "${FAKE_DOCKER_LOG}")"
    fi
    _runner "${runner}"
    if grep -q -E '^cp .* [0-9a-f]{64}:/run/secrets ' "${FAKE_DOCKER_LOG}" && grep -q -E '^start [0-9a-f]{64} ' "${FAKE_DOCKER_LOG}"; then
        _pass "${name}_uses_the_created_container_by_its_id"
    else
        _fail "${name}_uses_the_created_container_by_its_id" "$(grep -E '^(create|cp|start) ' "${FAKE_DOCKER_LOG}")"
    fi
done
# a run -d that fails is inspected, read and entered by no name
project="${STACKS[sandbox-image.sh]}-${OWNER}"
_runner sandbox-image.sh FAKE_RUN_DETACHED=failwithid
if grep -q '^run -d ' "${FAKE_DOCKER_LOG}" && ! grep -q -E "^(inspect|logs|exec) .*${project}-" "${FAKE_DOCKER_LOG}" && ! grep -q -E '^inspect --format \{\{\.State\.Running\}\}' "${FAKE_DOCKER_LOG}"; then
    _pass "sandbox-image_uses_nothing_of_a_failed_run"
else
    _fail "sandbox-image_uses_nothing_of_a_failed_run" "$(grep -E '^(run -d|inspect|logs|exec) ' "${FAKE_DOCKER_LOG}")"
fi
_runner sandbox-image.sh
if grep -q -E '^inspect --format \{\{\.State\.Running\}\} [0-9a-f]{64} ' "${FAKE_DOCKER_LOG}"; then
    _pass "sandbox-image_uses_the_started_container_by_its_id"
else
    _fail "sandbox-image_uses_the_started_container_by_its_id" "$(grep -E '^(run -d|inspect) ' "${FAKE_DOCKER_LOG}")"
fi
_runner opencode-delegation.sh FAKE_RUN_DETACHED=conflict
if [[ ${STATUS} -ne 0 ]] && grep -q '^run -d ' "${FAKE_DOCKER_LOG}" && ! grep -q -E '^logs |^run --rm .* curl ' "${FAKE_DOCKER_LOG}"; then
    _pass "opencode-delegation_uses_nothing_of_a_failed_run"
else
    _fail "opencode-delegation_uses_nothing_of_a_failed_run" "exit ${STATUS}: $(grep -E '^(run|logs) ' "${FAKE_DOCKER_LOG}")"
fi
_runner opencode-delegation.sh
if grep -q -E '^run --rm .* --entrypoint curl ' "${FAKE_DOCKER_LOG}" && grep -q -E '^logs [0-9a-f]{64} ' "${FAKE_DOCKER_LOG}"; then
    _pass "opencode-delegation_uses_the_started_server_by_its_id"
else
    _fail "opencode-delegation_uses_the_started_server_by_its_id" "$(grep -E '^(run|logs) ' "${FAKE_DOCKER_LOG}")"
fi
fi

# ---- observations: a result counts only from a producer that succeeded ----
if _section observations; then
# gateway-image: the skills, the plugin, the stored configuration and the log of the healthy gateway
for status in 125 0; do
    verdict=FAIL; [[ ${status} -eq 0 ]] && verdict=PASS
    _rule '^run .*/app/skills/SKILL\.md' "${status}" ""
    _observe "gateway_skills_check_ending_with_${status}_and_no_output_$(_ends "${verdict}")" gateway-image.sh "  ${verdict}  skills_in_image" ""
    _rule '^run .*/app/plugins/litellm-subscription' "${status}" ""
    _observe "gateway_plugin_check_ending_with_${status}_and_no_output_$(_ends "${verdict}")" gateway-image.sh "  ${verdict}  subscription_plugin_in_image" ""
done
for status in 1 0; do
    verdict=FAIL; [[ ${status} -eq 0 ]] && verdict=PASS
    _rule '^exec [^ ]+ cat /home/node/.openclaw/openclaw.json$' "${status}" '${OPENCLAW_GATEWAY_TOKEN}'
    _observe "gateway_stored_config_read_ending_with_${status}_and_the_placeholder_$(_ends "${verdict}")" gateway-image.sh "  ${verdict}  no_token_in_stored_config" ""
    _rule '^logs [^ ]+$' "${status}" ""
    _observe "gateway_log_read_ending_with_${status}_and_no_rejection_$(_ends "${verdict}")" gateway-image.sh "  ${verdict}  gateway_answers_healthz" ""
done

# stack-security: the environment and /run/secrets of the sandbox
for observed in "1 0" "0 2" "0 0"; do
    read -r env_status files_status <<< "${observed}"
    verdict=FAIL; [[ ${env_status} -eq 0 && ${files_status} -eq 0 ]] && verdict=PASS
    _rule 'ps -q openclaw-gateway$' 0 gw
    _rule 'ps -q openclaw-sandbox$' 0 sb
    _rule '^exec sb env$' "${env_status}" ""
    _rule '^exec sb sh -c' "${files_status}" ""
    _observe "sandbox_credential_reads_ending_with_${env_status}_and_${files_status}_${verdict,,}" stack-security.sh "  ${verdict}  sandbox_holds_no_credential" ""
done

# mcp-servers and opencode-local: the environment and the files of the sandbox,
# where grep ends with 1 for no hit and 2 for a search that failed
for runner in mcp-servers.sh opencode-local.sh; do
    contract=no_gitea_token_in_sandbox
    [[ "${runner}" == opencode-local.sh ]] && contract=no_key_in_sandbox
    for observed in "1 1" "0 2" "0 1"; do
        read -r env_status grep_status <<< "${observed}"
        verdict=FAIL; [[ ${env_status} -eq 0 && ${grep_status} -eq 1 ]] && verdict=PASS
        _rule 'ps -q openclaw-sandbox$' 0 sb
        _rule 'ps -q --status running mcp-gitea$' 0 mg
        _rule '--entrypoint cat gitea-setup' 0 tok-123
        _rule '^exec sb cat /etc/environment$' 0 'HINDSIGHT_OWN_BANK=openclaw'
        _rule 'print-config' 0 '{}'
        _rule '^exec sb env$' "${env_status}" "$([[ ${env_status} -eq 0 ]] && echo PATH=/bin)"
        _rule '^exec sb grep -r' "${grep_status}" ""
        _observe "${runner%.sh}_absence_with_env_${env_status}_and_grep_${grep_status}_${verdict,,}" "${runner}" "  ${verdict}  ${contract}" ""
    done
    # grep ends with 2 for a file that vanished during the search, which is no
    # failure, and for any other error, which is one, also beside a vanished file
    for errors in a_vanished_file another_error; do
        verdict=PASS
        output='grep: /tmp/opencode-1234.sock: No such file or directory'
        if [[ "${errors}" == another_error ]]; then
            verdict=FAIL
            output='grep: /tmp/opencode-1234.sock: No such file or directory\ngrep: /run/secrets/x: Permission denied'
        fi
        _rule 'ps -q openclaw-sandbox$' 0 sb
        _rule 'ps -q --status running mcp-gitea$' 0 mg
        _rule '--entrypoint cat gitea-setup' 0 tok-123
        _rule '^exec sb cat /etc/environment$' 0 'HINDSIGHT_OWN_BANK=openclaw'
        _rule 'print-config' 0 '{}'
        _rule '^exec sb env$' 0 PATH=/bin
        _rule '^exec sb grep -r' 2 "${output}"
        _observe "${runner%.sh}_absence_with_grep_2_for_${errors}_${verdict,,}" "${runner}" "  ${verdict}  ${contract}" ""
    done
done

# alert-network: a probe that ended with an error after two PASS lines, a
# probe that left out one contract, and a complete probe
PROBE_RUN='run --rm -T --no-deps -e ALERT_TOKEN alert-network-probe'
ALL6='PASS only_the_relay_answers\nPASS gateway_name_unknown\nPASS other_addresses_answer_404\nPASS no_websocket\nPASS alert_without_token_refused_by_the_gateway\nPASS alert_with_token_reaches_the_chat'
_alert_rules() {
    _rule "${HEALTH}" 0 healthy
    _rule 'ps -q --status running openclaw-alert-relay$' 0 relay
    _rule 'ps -q openclaw-gateway$' 0 gw
    _rule "${PROBE_RUN}" "$1" "$2"
}
_alert_rules 1 'PASS only_the_relay_answers\nPASS gateway_name_unknown\nError: connect ECONNRESET'
_observe "alert_probe_error_after_partial_pass_fails_the_probe" alert-network.sh "  FAIL  only_the_relay_answers: the probe ended with 1 after: PASS only_the_relay_answers" "  PASS  only_the_relay_answers"
_alert_rules 0 "${ALL6}"
_observe "alert_probe_without_a_contract_fails_it" alert-network.sh "  FAIL  body_above_the_limit_refused: the probe printed 0 results for it" "probe_runs"
_alert_rules 0 "${ALL6}\nPASS body_above_the_limit_refused"
_observe "alert_probe_complete_and_green_passes_every_contract" alert-network.sh "  PASS  body_above_the_limit_refused" "probe_runs"

# hindsight-banks: the log of Hindsight, where the count of sessions is read
for status in 1 0; do
    verdict=FAIL; [[ ${status} -eq 0 ]] && verdict=PASS
    _rule '^exec [^ ]+ node openclaw.mjs agent' 0 pong
    _rule '^logs [^ ]+$' "${status}" ""
    _observe "hindsight_log_read_ending_with_${status}_$(_ends "${verdict}")_the_wrong_key_case" hindsight-banks.sh "  ${verdict}  wrong_key_refused" ""
done

# subscription: the log of the gateway, and the history of the plain model
for status in 1 0; do
    verdict=FAIL; [[ ${status} -eq 0 ]] && verdict=PASS
    _rule "${HEALTH}" 0 healthy
    _rule 'logs openclaw-gateway$' "${status}" ""
    _observe "subscription_gateway_log_read_ending_with_${status}_$(_ends "${verdict}")" subscription.sh "  ${verdict}  plugin_loads_without_diagnostic" ""
    _rule "${HEALTH}" 0 healthy
    _rule 'logs openai-unauthorized$' 0 'REQUEST POST /v1/chat/completions model=gpt-plain'
    _rule 'chat.history.*plain-check' "${status}" '[]'
    _observe "subscription_plain_history_read_ending_with_${status}_$(_ends "${verdict}")" subscription.sh "  ${verdict}  failed_model_without_prefix_gets_no_link" ""
done
# subscription: the startup trace of the gateway counts the failures of the
# plugin; counters at zero are no diagnostic, a counter above zero is one
TRACE='openclaw-gateway-1  | [gateway] startup trace: plugins.gateway-load.plugin.litellm-subscription loadMs=911.2 loadFailedCount=0.0 registerFailedCount=0.0 workersStarted=1'
for count in 0.0 1.0; do
    verdict=PASS; [[ ${count} == 1.0 ]] && verdict=FAIL
    _rule "${HEALTH}" 0 healthy
    _rule 'logs openclaw-gateway$' 0 "${TRACE/registerFailedCount=0.0/registerFailedCount=${count}}"
    _observe "subscription_startup_trace_with_register_failures_${count}_$(_ends "${verdict}")" subscription.sh "  ${verdict}  plugin_loads_without_diagnostic" ""
done

# oidc: the status the gateway answers on loopback, from a probe that failed after printing 200
for status in 1 0; do
    verdict=FAIL; [[ ${status} -eq 0 ]] && verdict=PASS
    _rule "${HEALTH}" 0 healthy
    _rule 'tools/invoke' "${status}" 200
    _observe "oidc_loopback_probe_ending_with_${status}_and_200_$(_ends "${verdict}")" oidc.sh "  ${verdict}  gateway_password_taken_on_loopback" ""
done

# state-migration: the configuration and its backup on the migrated volume
for status in 1 0; do
    verdict=FAIL; [[ ${status} -eq 0 ]] && verdict=PASS
    _rule '^run .*openclaw.mjs agent --local' 0 pong
    _rule '^run .*openclaw.mjs sessions --json' 0 'agent:main'
    _rule '^exec [^ ]+ node openclaw.mjs sessions' 0 'agent:main'
    _rule '^exec [^ ]+ sh -c cat' "${status}" '${OPENCLAW_GATEWAY_TOKEN}'
    _observe "migration_config_read_ending_with_${status}_and_the_placeholder_$(_ends "${verdict}")" state-migration.sh "  ${verdict}  no_token_after_migration_of_2026.6.9" ""
done
fi

# ---- the frames of the README: tests/subscription.sh after a green browser suite ----
if _section frames; then
FRAME_NAMES=(openclaw-subscription-login-desktop openclaw-subscription-login-phone
    openclaw-failed-subscription-notice-desktop openclaw-failed-subscription-notice-phone)
BROWSER_ID=$(printf '%064d' 1)
# _frames <rules of the browser run> [<env>…]: the real tests/subscription.sh
# with a healthy gateway; the browser suite ends as the rule says
_frames() {
    local browser_status="$1"
    shift
    _rule "${HEALTH}" 0 healthy
    _rule '^compose -f docker-compose.yml run --name [^ ]+-browser-frames browser$' "${browser_status}" ""
    _runner subscription.sh FAKE_RULES="${WORK}/rules" "$@"
    : > "${WORK}/rules"
}
# _frame_records <current> <reason or empty>: every frame was copied out of the
# browser container and has a record that is current, with the gateway
# container, its image, its test, the commit and unchanged inputs, or that is
# not current and names the reason
_frame_records() {
    python3 - "${SCREENSHOT_DIR}" "$1" "$2" "${ROOT}" "${OWNER}" "${FRAME_NAMES[@]}" << 'PY'
import hashlib, json, os, subprocess, sys
directory, current, reason, root, owner, *frames = sys.argv[1:]
tests = {"subscription-login": "tests/subscription/browser/test_login_tab.py",
         "failed-subscription-notice": "tests/subscription/browser/test_failed_model.py"}
commit = subprocess.run(["git", "-C", root, "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
problems = []
for frame in frames:
    picture = os.path.join(directory, frame + ".png")
    if not os.path.exists(picture) or os.path.getsize(picture) == 0:
        problems.append(f"{frame}.png missing or empty")
        continue
    with open(os.path.join(directory, frame + ".json"), encoding="utf-8") as file:
        record = json.load(file)
    test = next(path for key, path in tests.items() if key in frame)
    if current == "true":
        with open(os.path.join(root, test), "rb") as file:
            test_sha = hashlib.sha256(file.read()).hexdigest()
        expected = {"current": True, "reasons": [], "container_id": "0" * 63 + "2", "image_id": "sha256:" + "0" * 63 + "3",
                    "image_reference": f"openclaw-subscription-e2e-{owner}-openclaw-gateway", "test": test,
                    "test_sha256": test_sha, "commit": commit, "browser": "chromium",
                    "viewport": {"width": 400 if frame.endswith("-phone") else 1280, "height": 800}}
        wrong = {key: record.get(key) for key, value in expected.items() if record.get(key) != value}
        if wrong or record.get("inputs_combined_at_start") != record.get("inputs_combined_at_end") or test not in record.get("inputs", {}):
            problems.append(f"{frame}: {wrong}")
    elif record.get("current") is not False or not any(reason in text for text in record.get("reasons", [])):
        problems.append(f"{frame}: current {record.get('current')}, reasons {record.get('reasons')}")
print("; ".join(problems))
sys.exit(1 if problems else 0)
PY
}
_frames 0
COPIED=1
for frame in "${FRAME_NAMES[@]}"; do
    [[ "${OUTPUT}" == *"PASS  frame_${frame}_copied"* ]] && grep -q -E "^cp ${BROWSER_ID}:/tmp/screenshots/${frame}\.png " "${FAKE_DOCKER_LOG}" || COPIED=0
done
if [[ ${COPIED} -eq 1 && "${OUTPUT}" == *"PASS  browser_suite"* ]] && PROBLEMS=$(_frame_records true "") \
    && grep -q -E "^rm -f -v ${BROWSER_ID} " "${FAKE_DOCKER_LOG}"; then
    _pass "subscription_green_browser_suite_copies_the_four_frames_with_their_records"
else
    _fail "subscription_green_browser_suite_copies_the_four_frames_with_their_records" "${PROBLEMS:-}; $(grep -E 'browser_suite|frame_|browser_container' <<< "${OUTPUT}")"
fi
_frames 0 FAKE_CP=fail
RECORDS=""
for frame in "${FRAME_NAMES[@]}"; do
    [[ -e "${SCREENSHOT_DIR}/${frame}.json" ]] && RECORDS="${RECORDS} ${frame}.json"
done
if [[ $(grep -c -E "FAIL  frame_openclaw-[a-z-]+_copied: the frame could not be copied" <<< "${OUTPUT}") -eq 4 && ${STATUS} -ne 0 && -z "${RECORDS}" ]]; then
    _pass "subscription_frame_that_cannot_be_copied_is_red"
else
    _fail "subscription_frame_that_cannot_be_copied_is_red" "exit ${STATUS}, records ${RECORDS}: $(grep -E 'frame_' <<< "${OUTPUT}")"
fi
for entry in "FAKE_APP=fail:the listing of the container" "FAKE_INSPECT_IMAGE=fail:docker inspect of the container"; do
    _frames 0 "${entry%%:*}"
    name="subscription_${entry%%=*}_leaves_frames_that_are_not_current_and_red"
    if [[ $(grep -c -E "FAIL  frame_openclaw-[a-z-]+_copied: .*is not current" <<< "${OUTPUT}") -eq 4 && ${STATUS} -ne 0 ]] \
        && PROBLEMS=$(_frame_records false "${entry#*:}"); then
        _pass "${name}"
    else
        _fail "${name}" "${PROBLEMS:-}; $(grep -E 'frame_' <<< "${OUTPUT}")"
    fi
done
# the frames and records of an earlier run go before the run; a red browser
# suite copies none
mkdir -p "${SCREENSHOT_DIR}"
for frame in "${FRAME_NAMES[@]}"; do echo stale > "${SCREENSHOT_DIR}/${frame}.png"; echo "{}" > "${SCREENSHOT_DIR}/${frame}.json"; done
_frames 1
LEFT=$(compgen -G "${SCREENSHOT_DIR}/openclaw-*-desktop.*")$(compgen -G "${SCREENSHOT_DIR}/openclaw-*-phone.*")
if [[ "${OUTPUT}" == *"FAIL  browser_suite"* && "${OUTPUT}" != *"frame_"* && -z "${LEFT}" ]] && ! grep -q '^cp ' "${FAKE_DOCKER_LOG}"; then
    _pass "subscription_red_browser_suite_leaves_no_frame_of_an_earlier_run"
else
    _fail "subscription_red_browser_suite_leaves_no_frame_of_an_earlier_run" "left ${LEFT}: $(grep -E 'browser_suite|frame_' <<< "${OUTPUT}")"
fi

# tests/screenshot-provenance.py on a repository of its own, with the fake
# docker: a record is current only with unchanged inputs, a container id of 64
# hex digits and an image id of sha256: and 64 hex digits; two edits of one
# changed file give two records; secrets are never read
PROVENANCE="${ROOT}/tests/screenshot-provenance.py"
SOURCE="${WORK}/provenance-source"
mkdir -p "${SOURCE}"
git -C "${SOURCE}" init -q
printf 'one\n' > "${SOURCE}/app.txt"
printf 'the test\n' > "${SOURCE}/test.py"
git -C "${SOURCE}" add app.txt test.py
git -C "${SOURCE}" -c user.name=probe -c user.email=probe@example.invalid commit -q -m probe
printf 'TOKEN=probe\n' > "${SOURCE}/.env"
printf 'png\n' > "${WORK}/frame.png"
FRAME="${WORK}/frame.json"
APP_ID=$(printf '%064d' 2)
_inputs() { (cd "${SOURCE}" && python3 "${PROVENANCE}" inputs "$1"); }
# _record <inputs> <container> [<option or failure>…]: the record of frame.png; sets RESULT
_record() {
    (cd "${SOURCE}" && python3 "${PROVENANCE}" record "${WORK}/frame.png" "$1" probe:reference "$2" test.py "${@:3}") > /dev/null 2>&1
    RESULT=$?
}
printf 'two\n' > "${SOURCE}/app.txt"
_inputs "${WORK}/start-1.json"
_record "${WORK}/start-1.json" "${APP_ID}"
if [[ ${RESULT} -eq 0 ]] && jq -e --arg app "${APP_ID}" --arg id "sha256:$(printf '%064d' 3)" --arg two "$(sha256sum "${SOURCE}/app.txt" | cut -d' ' -f1)" \
        '.current == true and .reasons == [] and .container_id == $app and .image_id == $id and .image_reference == "probe:reference"
         and .inputs["app.txt"] == $two and (.inputs | has(".env") | not) and .inputs_changed == []' "${FRAME}" > /dev/null; then
    _pass "provenance_green_record_is_current"
else
    _fail "provenance_green_record_is_current" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
fi
STATUS_BEFORE=$(git -C "${SOURCE}" status --porcelain)
printf 'twO\n' > "${SOURCE}/app.txt"
_inputs "${WORK}/start-2.json"
if [[ "$(git -C "${SOURCE}" status --porcelain)" == "${STATUS_BEFORE}" ]] \
    && jq -e -n --slurpfile one "${WORK}/start-1.json" --slurpfile two "${WORK}/start-2.json" \
        '$one[0].combined != $two[0].combined and $one[0].files["app.txt"] != $two[0].files["app.txt"]' > /dev/null; then
    _pass "provenance_a_byte_changed_in_a_changed_file_gives_another_record"
else
    _fail "provenance_a_byte_changed_in_a_changed_file_gives_another_record" "$(cat "${WORK}/start-1.json" "${WORK}/start-2.json" 2>&1)"
fi
_inputs "${WORK}/start-3.json"
printf 'three\n' > "${SOURCE}/app.txt"
_record "${WORK}/start-3.json" "${APP_ID}"
if [[ ${RESULT} -ne 0 && -s "${WORK}/frame.png" ]] \
    && jq -e '.current == false and .inputs_changed == ["app.txt"] and any(.reasons[]; contains("the inputs changed during the run"))' "${FRAME}" > /dev/null; then
    _pass "provenance_inputs_changed_during_the_run_are_not_current_and_red"
else
    _fail "provenance_inputs_changed_during_the_run_are_not_current_and_red" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
fi
_inputs "${WORK}/start-4.json"
for entry in "fail:docker inspect of the container" "short:which is no sha256: id"; do
    FAKE_INSPECT_IMAGE="${entry%%:*}" _record "${WORK}/start-4.json" "${APP_ID}"
    if [[ ${RESULT} -ne 0 ]] && jq -e --arg reason "${entry#*:}" '.current == false and .image_id == null and any(.reasons[]; contains($reason))' "${FRAME}" > /dev/null; then
        _pass "provenance_image_inspect_${entry%%:*}_is_not_current_and_red"
    else
        _fail "provenance_image_inspect_${entry%%:*}_is_not_current_and_red" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
    fi
done
_record "${WORK}/start-4.json" "0123456789ab"
if [[ ${RESULT} -ne 0 ]] && jq -e '.current == false and .container_id == null and .image_id == null' "${FRAME}" > /dev/null; then
    _pass "provenance_short_container_id_is_rejected"
else
    _fail "provenance_short_container_id_is_rejected" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
fi
_record "${WORK}/start-4.json" "${APP_ID}" "the container could not be listed"
if [[ ${RESULT} -ne 0 ]] && jq -e '.current == false and .reasons == ["the container could not be listed"]' "${FRAME}" > /dev/null; then
    _pass "provenance_failed_observation_of_the_runner_is_not_current_and_red"
else
    _fail "provenance_failed_observation_of_the_runner_is_not_current_and_red" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
fi
# the browser and the viewport of a record: a phone frame names 400x800 and the
# browser its caller gives, a record without them names 1280x800 and chromium,
# and a missing or invalid value is refused with exit 2 and no record
_record "${WORK}/start-4.json" "${APP_ID}" --viewport 400x800 --browser firefox
if [[ ${RESULT} -eq 0 ]] && jq -e '.current == true and .viewport == {"width": 400, "height": 800} and .browser == "firefox"' "${FRAME}" > /dev/null; then
    _pass "provenance_phone_frame_records_its_viewport_and_browser"
else
    _fail "provenance_phone_frame_records_its_viewport_and_browser" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
fi
_record "${WORK}/start-4.json" "${APP_ID}"
if [[ ${RESULT} -eq 0 ]] && jq -e '.viewport == {"width": 1280, "height": 800} and .browser == "chromium"' "${FRAME}" > /dev/null; then
    _pass "provenance_record_without_viewport_and_browser_names_1280x800_and_chromium"
else
    _fail "provenance_record_without_viewport_and_browser_names_1280x800_and_chromium" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
fi
for entry in "viewport_with_a_colon:--viewport 400:800" "viewport_of_width_zero:--viewport 0x800" "viewport_without_its_value:--viewport" \
    "unknown_browser:--browser safari" "browser_without_its_value:--browser --viewport 400x800"; do
    rm -f "${FRAME}"
    # shellcheck disable=SC2086 # the options of the entry are words of their own
    _record "${WORK}/start-4.json" "${APP_ID}" ${entry#*:}
    if [[ ${RESULT} -eq 2 && ! -e "${FRAME}" ]]; then
        _pass "provenance_${entry%%:*}_is_refused"
    else
        _fail "provenance_${entry%%:*}_is_refused" "exit ${RESULT}: $(cat "${FRAME}" 2>&1)"
    fi
done
fi

# ---- more producers whose output counts only after they ended with 0 ----
if _section producers; then
# gateway-image: the layers of the official base and of the gateway image
for entry in "base:1:0:FAIL" "image:0:1:FAIL" "both:0:0:PASS"; do
    IFS=: read -r label base_status image_status verdict <<< "${entry}"
    _rule '^image inspect --format .*Layers.* openclaw/openclaw:latest$' "${base_status}" 'sha256:a sha256:b'
    _rule '^image inspect --format .*Layers.* [^ ]+:gateway$' "${image_status}" 'sha256:a sha256:b sha256:c'
    _observe "gateway_layers_read_ending_with_${base_status}_and_${image_status}_$(_ends "${verdict}")" gateway-image.sh "  ${verdict}  official_openclaw_base" ""
done
# gateway-image: the device pairing, listed by a devices list that failed after
# printing the pairing, and by one that succeeded; the log of the restart names
# the migrated state
for devices in fail ok; do
    verdict=FAIL; [[ "${devices}" == ok ]] && verdict=PASS
    _rule '^logs [0-9a-f]{64}$' 0 'state already migrated'
    _observe "gateway_devices_list_${devices}_$(_ends "${verdict}")_the_preseed" gateway-image.sh "  ${verdict}  device_pairing_preseeded" "" FAKE_DEVICES="${devices}"
    _rule '^logs [0-9a-f]{64}$' 0 'state already migrated'
    _observe "gateway_devices_list_${devices}_$(_ends "${verdict}")_the_restart" gateway-image.sh "  ${verdict}  device_pairing_kept_after_restart" "" FAKE_DEVICES="${devices}"
done
# gateway-image in a copy without generate-device-pairing.mjs: no device id,
# so no listing can match it, also one that succeeds
mkdir -p "${WORK}/nopairing/tests"
cp "${ROOT}/tests/stack.sh" "${ROOT}/tests/gateway-image.sh" "${ROOT}/tests/openai-stub.cjs" "${WORK}/nopairing/tests/"
# the containers and volumes of the copy carry the owner hash of its own path
RUNNER_ROOT="${WORK}/nopairing" _runner gateway-image.sh FAKE_OWNER="$(printf '%s' "${FAKE_WORK}/nopairing" | sha256sum | cut -c1-8)"
if [[ "${OUTPUT}" == *"FAIL  device_pairing_preseeded: the pairing could not be generated"* && "${OUTPUT}" == *"FAIL  device_pairing_kept_after_restart"* ]] \
    && ! grep -q ' devices list ' "${FAKE_DOCKER_LOG}"; then
    _pass "gateway_pairing_without_a_device_id_fails_both_pairing_cases"
else
    _fail "gateway_pairing_without_a_device_id_fails_both_pairing_cases" "$(grep -E 'device_pairing' <<< "${OUTPUT}")"
fi
# gateway-image with a node that ends the device id parser (the call with
# Object.keys) with the status of FAKE_PARSER_STATUS after it printed its
# result: the id counts only from a parser that ended with 0
mkdir -p "${WORK}/nodefake"
cat > "${WORK}/nodefake/node" << 'FAKE'
#!/bin/bash
if [[ "$*" == *Object.keys* ]]; then
    "${FAKE_REAL_NODE}" "$@"
    exit "${FAKE_PARSER_STATUS}"
fi
exec "${FAKE_REAL_NODE}" "$@"
FAKE
chmod +x "${WORK}/nodefake/node"
REAL_NODE="$(command -v node)"
for parser in 1 0; do
    _rule '^logs [0-9a-f]{64}$' 0 'state already migrated'
    _runner gateway-image.sh FAKE_RULES="${WORK}/rules" FAKE_DEVICES=ok PATH="${WORK}/nodefake:${PATH}" FAKE_REAL_NODE="${REAL_NODE}" FAKE_PARSER_STATUS="${parser}"
    : > "${WORK}/rules"
    if [[ ${parser} -ne 0 ]]; then
        if [[ "${OUTPUT}" == *"FAIL  device_pairing_preseeded"* && "${OUTPUT}" == *"FAIL  device_pairing_kept_after_restart"* \
            && "${OUTPUT}" != *"PASS  device_pairing_"* ]] && ! grep -q ' devices list ' "${FAKE_DOCKER_LOG}"; then
            _pass "gateway_pairing_parser_ending_with_${parser}_fails_both_pairing_cases"
        else
            _fail "gateway_pairing_parser_ending_with_${parser}_fails_both_pairing_cases" "$(grep -E 'device_pairing' <<< "${OUTPUT}")"
        fi
    else
        if [[ "${OUTPUT}" == *"PASS  device_pairing_preseeded"* && "${OUTPUT}" == *"PASS  device_pairing_kept_after_restart"* ]]; then
            _pass "gateway_pairing_parser_ending_with_${parser}_passes"
        else
            _fail "gateway_pairing_parser_ending_with_${parser}_passes" "$(grep -E 'device_pairing' <<< "${OUTPUT}")"
        fi
    fi
done
# sandbox-image: the start is accepted only on an inspect and a log read that
# ended with 0
for entry in "inspect:1:0:FAIL" "logs:0:1:FAIL" "both:0:0:PASS"; do
    IFS=: read -r label inspect_status logs_status verdict <<< "${entry}"
    _rule '^inspect --format \{\{\.State\.Running\}\} [0-9a-f]{64}$' "${inspect_status}" true
    _rule '^logs [0-9a-f]{64}$' "${logs_status}" 'Starting SSH Daemon'
    _observe "sandbox_start_read_ending_with_${inspect_status}_and_${logs_status}_$(_ends "${verdict}")" sandbox-image.sh "  ${verdict}  first_start_installs_skills" ""
done
# opencode-delegation: the version, the answer with its follow-up, and the
# client with the password, each from a command that failed after printing a
# plausible output and from one that succeeded; the refusal keeps its 5
for status in 1 0; do
    verdict=FAIL; [[ ${status} -eq 0 ]] && verdict=PASS
    _rule '--entrypoint opencode [^ ]+ --version$' "${status}" '1.2.3'
    _observe "delegation_version_ending_with_${status}_$(_ends "${verdict}")" opencode-delegation.sh "  ${verdict}  sandbox_has_opencode_client" ""
    _rule 'OPENCLAW_OPENCODE_URL=http://[^ ]+-front:4096 .*--session ' "${status}" 'pong again\nOpenCode session: ses_probe'
    _rule 'OPENCLAW_OPENCODE_URL=http://[^ ]+-front:4096 ' "${status}" 'pong\nOpenCode session: ses_probe'
    _rule '^logs [0-9a-f]{64}$' 0 'ANSWER 200 /v1/chat/completions\nANSWER 200 POST /v1/chat/completions text "pong again"'
    _observe "delegation_answer_ending_with_${status}_$(_ends "${verdict}")" opencode-delegation.sh "  ${verdict}  task_delegated_and_answered" ""
    _rule 'OPENCLAW_OPENCODE_URL=http://[^ ]+-production:4096 ' "${status}" 'pong\nOpenCode session: ses_probe'
    _observe "delegation_to_the_production_server_ending_with_${status}_$(_ends "${verdict}")" opencode-delegation.sh "  ${verdict}  production_server_answers_the_delegation" ""
    _rule 'OPENCLAW_OPENCODE_URL=http://[^ ]+-locked:4096 ' 5 'OpenCode answered HTTP 401 on GET /api/info; the server asks for a password, so OPENCLAW_OPENCODE_URL must name a proxy that adds it'
    _rule '--entrypoint curl .* -u opencode:' "${status}" 200
    _observe "delegation_client_with_password_ending_with_${status}_$(_ends "${verdict}")" opencode-delegation.sh "  ${verdict}  password_server_refuses_sandbox" ""
done
# OpenCode 2 prints its version as `opencode v2.5.1`, OpenCode 1 the bare number
_rule '--entrypoint opencode [^ ]+ --version$' 0 'opencode v2.5.1'
_observe "delegation_version_of_opencode_2_passes" opencode-delegation.sh "  PASS  sandbox_has_opencode_client" ""
_rule '--entrypoint opencode [^ ]+ --version$' 0 'opencode: not found'
_observe "delegation_version_without_a_number_fails" opencode-delegation.sh "  FAIL  sandbox_has_opencode_client" ""
# subscription: the alert counts only from a history read with exit 0
for status in 1 0; do
    verdict=FAIL; [[ ${status} -eq 0 ]] && verdict=PASS
    _rule "${HEALTH}" 0 healthy
    _rule '/alerts' 0 200
    _rule 'chat.history .*agent:main:main' "${status}" '@ALERT@'
    _observe "subscription_alert_history_read_ending_with_${status}_$(_ends "${verdict}")" subscription.sh "  ${verdict}  alert_runs_no_agent" ""
done
# stack-security: the policy, from a parser that failed after printing ok and
# from one that succeeded
for status in 1 0; do
    verdict=FAIL; [[ ${status} -eq 0 ]] && verdict=PASS
    _rule 'ps -q openclaw-gateway$' 0 gw
    _rule 'ps -q openclaw-sandbox$' 0 sb
    _rule '^exec gw node openclaw.mjs sandbox explain' 0 '{}'
    _rule '^exec -i gw node -e' "${status}" ok
    _observe "policy_check_ending_with_${status}_$(_ends "${verdict}")" stack-security.sh "  ${verdict}  agent_tool_policy" ""
done
fi

echo ""
echo "==> Ownership contract results: ${PASS} passed, ${FAIL} failed, after ${SECONDS}s"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
