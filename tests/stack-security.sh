#!/usr/bin/env bash
# Stack security contract: in the running stack, the AI agent can neither
# reach a credential nor ask for one.
#
#   - the agent's sessions are sandboxed, and their tool policy grants no tool
#     that requests a credential (secrets), runs in the gateway (gateway,
#     elevated exec) or reaches the web (web_fetch, web_search, browser)
#   - elevated mode is switched off
#   - the sandbox container, where the agent's commands run, holds none of the
#     credentials the gateway holds, neither in its environment nor as a
#     Docker secret file
#   - a cron agent turn runs its tool in the sandbox: the job fires, the model
#     calls exec, the command runs in the sandbox as the agent user and leaves
#     its file there, and the run record holds what the command printed
#   - with OPENCLAW_UMASK=0007 on gateway and sandbox, the folders and files
#     the agent creates in its workspace with exec and with its write tool are
#     readable and writable for their group and closed to others, and the
#     gateway runs with umask 0007; without the setting the gateway keeps the
#     umask of its image, and a value that is no octal umask stops the gateway
#     and the openclaw command
#   - with OPENCLAW_WORKSPACE_GID=500 on the sandbox, the folder of the scope
#     the cron turns create is new and shared with group 500: from
#     ~/workspaces down to the file of the write tool every folder has mode
#     2770 and group 500 (namei), and a process with group 500 and another
#     user reads and writes that file; ~/.ssh keeps mode 700, closed to it
#
# Starts gateway and sandbox (with docker-in-docker and the GitHub MCP
# service they depend on) of docker-compose.yml with tests/stack-override.yml
# under the compose project of the checkout with test credentials, and removes
# everything again. The images derive from the ones built from this checkout
# under the private tags of the stack. The model of the gateway is the scripted
# model of tests/scripted-model in the place of LiteLLM, which answers from
# templates, so no real model is tested.
# Usage: tests/stack-security.sh

set -uo pipefail
cd "$(dirname "$0")/.."

source tests/stack.sh
stack_use openclaw-stack-test
WORK="$(mktemp -d)"
ENV_FILE="${WORK}/stack.env"
COMPOSE=(docker compose --env-file "${ENV_FILE}" -f docker-compose.yml -f tests/stack-override.yml --profile model)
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

# every value below is a credential of the gateway; none may reach the agent
SECRET_VALUES=(
    stack-test-gateway-token
    sk-stack-test-openai
    123456789:stack-test-telegram-token-AAAAAAAAAAAAAAAA
    stack-test-discord-token
    stack-test-github-token
    stack-test-litellm-key
    stack-test-hindsight-key
)

ssh-keygen -q -t ed25519 -N "" -C stack-test -f "${WORK}/key"
{
    echo "OPENCLAW_GATEWAY_TOKEN=${SECRET_VALUES[0]}"
    echo "OPENCLAW_SANDBOX_SSH_PUBLIC_KEY=$(cat "${WORK}/key.pub")"
    echo "OPENCLAW_SANDBOX_SSH_PRIVATE_KEY=$(sed -z 's/\n/\\n/g' "${WORK}/key")"
    echo "OPENAI_API_KEY=${SECRET_VALUES[1]}"
    echo "OPENCLAW_TELEGRAM_BOT_TOKEN=${SECRET_VALUES[2]}"
    echo "OPENCLAW_DISCORD_BOT_TOKEN=${SECRET_VALUES[3]}"
    echo "OPENCLAW_GITHUB_TOKEN=${SECRET_VALUES[4]}"
    # the scripted model of tests/stack-override.yml as the model of the gateway
    echo "LITELLM_BASE_URL=http://scripted-model:8000/v1"
    echo "LITELLM_API_KEY=${SECRET_VALUES[5]}"
    echo "OPENCLAW_PRIMARY_MODEL=litellm/cron-model"
    echo 'OPENCLAW_LITELLM_MODELS_JSON=[{"id":"cron-model","name":"cron-model"}]'
    echo "OPENCLAW_HINDSIGHT_SHARED_URL=http://hindsight:8888/mcp/shared/"
    echo "OPENCLAW_HINDSIGHT_API_KEY=${SECRET_VALUES[6]}"
    echo "OPENCLAW_UMASK=0007"
    echo "OPENCLAW_WORKSPACE_GID=500"
} > "${ENV_FILE}"

# every compose call reads the env file, so the stack is removed once it exists
stack_down || { rm -rf "${WORK}"; exit 1; }
stack_trap cleanup

echo "==> Stack security contract: agent without credentials"

stack_private_build openclaw-sandbox openclaw-gateway || exit 1
compose build --quiet openclaw-sandbox openclaw-gateway scripted-model || exit 1
compose up -d --no-build openclaw-sandbox openclaw-gateway scripted-model >/dev/null || exit 1
GATEWAY="$(compose ps -q openclaw-gateway)"
SANDBOX="$(compose ps -q openclaw-sandbox)"

HEALTHY=""
if [[ -n "${GATEWAY}" ]]; then
    for _ in $(seq 1 300); do
        if docker exec "${GATEWAY}" node -e "fetch('http://127.0.0.1:18789/healthz').then((r)=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" 2>/dev/null; then
            HEALTHY=yes
            break
        fi
        sleep 3
    done
fi
if [[ -n "${HEALTHY}" ]]; then
    _pass "stack_starts"
else
    _fail "stack_starts" "$(compose logs --tail 30 2>&1)"
fi

if [[ -n "${HEALTHY}" ]]; then
    EXPLAIN=$(docker exec "${GATEWAY}" node openclaw.mjs sandbox explain --json 2>/dev/null)
    EXPLAIN_STATUS=$?
    # parse the JSON document out of the command output and check the policy
    POLICY=$(printf '%s' "${EXPLAIN}" | docker exec -i "${GATEWAY}" node -e '
        const text = require("fs").readFileSync(0, "utf8")
        const explain = JSON.parse(text.slice(text.indexOf("{"), text.lastIndexOf("}") + 1))
        const allow = explain.sandbox.tools.allow
        const forbidden = ["secrets", "gateway", "web_fetch", "web_search", "browser", "nodes", "canvas"]
        const problems = []
        if (explain.sandbox.mode !== "all" || explain.sessionIsSandboxed === false) problems.push("sessions not sandboxed: " + explain.sandbox.mode)
        for (const tool of forbidden) if (allow.includes(tool)) problems.push("tool granted: " + tool)
        if (explain.elevated.enabled !== false) problems.push("elevated mode enabled")
        if (explain.elevated.allowedByConfig !== false) problems.push("elevated mode allowed by config")
        console.log(problems.length ? problems.join("; ") : "ok")
    ' 2>&1)
    # under pipefail, the status of the parser and of the docker exec around it
    POLICY_STATUS=$?
    if [[ ${EXPLAIN_STATUS} -eq 0 && ${POLICY_STATUS} -eq 0 && "${POLICY}" == "ok" ]]; then
        _pass "agent_tool_policy"
    else
        _fail "agent_tool_policy" "sandbox explain ended with ${EXPLAIN_STATUS}, the policy check with ${POLICY_STATUS}: ${POLICY}"
    fi

    # a cron agent turn whose tool runs in the sandbox (tests/cron-tool-turn.mjs):
    # the scripted model calls exec, whose command writes a new UUID to
    # CRON_TOOL_FILE in the sandbox and prints it, and replies with the tool
    # result. The file is absent before the job and afterwards holds a UUID,
    # owned by the agent user somebody; the model got a tool result, and the
    # summary of the run record holds that UUID. A tool call the model only
    # claims leaves no file, and the model cannot know the UUID without the
    # tool result
    CRON_TOOL_FILE=/tmp/openclaw-cron-tool
    cron_turn() { docker exec "${GATEWAY}" node --input-type=module -e "$(cat tests/cron-tool-turn.mjs)" "$@" 2>&1; }
    BEFORE=$(docker exec "${SANDBOX}" sh -c "if [ -e ${CRON_TOOL_FILE} ]; then echo present; fi" 2>&1)
    BEFORE_STATUS=$?
    # the folders of the scopes before the first agent turn: none, so the one
    # the turns use is created at runtime, after the start of the sandbox
    SCOPES_BEFORE=$(docker exec "${SANDBOX}" sh -c 'ls -d /home/somebody/workspaces/openclaw-ssh-* 2>/dev/null; exit 0' 2>&1)
    SCOPES_BEFORE_STATUS=$?
    # group 500 may enter the agent's home, as the deployment allows it in the
    # home of the user; without write access, which OpenClaw refuses there
    HOME_GROUP=$(docker exec "${SANDBOX}" sh -c 'chgrp 500 /home/somebody && stat -c "%a %g" /home/somebody' 2>&1)
    HOME_GROUP_STATUS=$?
    JOB=$(cron_turn add)
    JOB_STATUS=$?
    read -r _ JOB_ID JOB_AT <<< "$(grep -m 1 '^JOB ' <<< "${JOB}")"
    if [[ ${BEFORE_STATUS} -ne 0 || -n "${BEFORE}" ]]; then
        _fail "cron_agent_turn_runs_a_tool_in_the_sandbox" "${CRON_TOOL_FILE} in the sandbox before the job (exit ${BEFORE_STATUS}): ${BEFORE}"
    elif [[ ${JOB_STATUS} -ne 0 || -z "${JOB_ID:-}" || -z "${JOB_AT:-}" ]]; then
        _fail "cron_agent_turn_runs_a_tool_in_the_sandbox" "the job was not created (exit ${JOB_STATUS}): ${JOB}"
    else
        RUN=$(cron_turn check "${JOB_ID}" "${JOB_AT}")
        RUN_STATUS=$?
        SUMMARY=$(sed -n 's/^SUMMARY //p' <<< "${RUN}")
        TOOL_FILE=$(docker exec "${SANDBOX}" stat -c '%U %n' "${CRON_TOOL_FILE}" 2>&1)
        TOOL_FILE_STATUS=$?
        UUID=$(docker exec "${SANDBOX}" cat "${CRON_TOOL_FILE}" 2>&1)
        UUID_STATUS=$?
        MODEL_LOG=$(compose logs --no-log-prefix scripted-model 2>&1)
        MODEL_LOG_STATUS=$?
        if [[ ${RUN_STATUS} -eq 0 && ${TOOL_FILE_STATUS} -eq 0 && "${TOOL_FILE}" == "somebody ${CRON_TOOL_FILE}" \
            && ${UUID_STATUS} -eq 0 && "${UUID}" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ \
            && "${SUMMARY}" == *"cron tool turn done"* && "${SUMMARY}" == *"${UUID}"* \
            && ${MODEL_LOG_STATUS} -eq 0 && "${MODEL_LOG}" == *"tool-call exec "* ]]; then
            _pass "cron_agent_turn_runs_a_tool_in_the_sandbox"
        else
            _fail "cron_agent_turn_runs_a_tool_in_the_sandbox" "check (exit ${RUN_STATUS}): ${RUN}; file in the sandbox (exit ${TOOL_FILE_STATUS}): ${TOOL_FILE}; its content (exit ${UUID_STATUS}): ${UUID}; scripted model log (exit ${MODEL_LOG_STATUS}): ${MODEL_LOG: -600}; gateway log: $(compose logs --tail 20 openclaw-gateway 2>&1)"
        fi
    fi

    # a second cron agent turn with the write tool, which writes
    # umask-probe/written-by-the-write-tool.txt into the workspace, beside the
    # folder umask-probe/exec and its file written-by-exec.txt that the command
    # of exec above created. Under OPENCLAW_UMASK=0007 each folder has mode 770
    # and each file 660, owned by the agent user; OPENCLAW_WORKSPACE_GID=500
    # adds the setgid bit and the group workspace, the name the sandbox gives 500
    WRITE_JOB=$(cron_turn add write)
    WRITE_JOB_STATUS=$?
    read -r _ WRITE_JOB_ID WRITE_JOB_AT <<< "$(grep -m 1 '^JOB ' <<< "${WRITE_JOB}")"
    if [[ ${WRITE_JOB_STATUS} -ne 0 || -z "${WRITE_JOB_ID:-}" || -z "${WRITE_JOB_AT:-}" ]]; then
        _fail "agent_writes_group_rw_with_umask_0007" "the job of the write tool was not created (exit ${WRITE_JOB_STATUS}): ${WRITE_JOB}"
    else
        WRITE_RUN=$(cron_turn check "${WRITE_JOB_ID}" "${WRITE_JOB_AT}")
        WRITE_RUN_STATUS=$?
        # per file the mode and owner of its folder, then of the file, one line
        # each, and last the paths of the files
        MODES=$(docker exec "${SANDBOX}" bash -c '
            paths=""
            for name in written-by-exec.txt written-by-the-write-tool.txt; do
                found=$(find /home/somebody -name "$name" -type f) || exit 1
                if [ -z "$found" ] || [ "$(printf "%s\n" "$found" | wc -l)" -ne 1 ]; then
                    echo "$name found as: ${found:-nothing}"
                    exit 1
                fi
                stat -c "%a %U:%G" "$(dirname "$found")" "$found" || exit 1
                paths="$paths $found"
            done
            echo "PATHS$paths"' 2>&1)
        MODES_STATUS=$?
        EXPECTED_MODES=$'2770 somebody:workspace\n660 somebody:workspace\n2770 somebody:workspace\n660 somebody:workspace'
        if [[ ${WRITE_RUN_STATUS} -eq 0 && ${MODES_STATUS} -eq 0 && "$(grep -v '^PATHS' <<< "${MODES}")" == "${EXPECTED_MODES}" ]]; then
            _pass "agent_writes_group_rw_with_umask_0007"
            # the modes on the way to the files, for the group that reads them
            read -r _ _ WRITTEN <<< "$(grep '^PATHS' <<< "${MODES}")"
            echo "        modes on the way to ${WRITTEN}: $(docker exec "${SANDBOX}" namei -mo "${WRITTEN}" 2>&1 | tail -n +2 | tr -s ' \n' ' ')"
        else
            _fail "agent_writes_group_rw_with_umask_0007" "check of the write turn (exit ${WRITE_RUN_STATUS}): ${WRITE_RUN}; modes, owners and paths (exit ${MODES_STATUS}): ${MODES}; scripted model log: $(compose logs --no-log-prefix --tail 10 scripted-model 2>&1)"
        fi
    fi

    # the file of the write tool in the new scope, seen by group 500: namei
    # lists mode, owner and group of every folder on the way, from
    # ~/workspaces on each "drwxrws--- somebody workspace"; a process of user
    # 1001 in group 500 alone reads the file and appends a line; ~/.ssh keeps
    # mode 700, and the key of the gateway's login lies outside the home,
    # owned by root, in /etc/ssh/authorized_keys, with no copy in ~/.ssh
    WRITTEN=$(docker exec "${SANDBOX}" find /home/somebody/workspaces -name written-by-the-write-tool.txt -type f 2>&1)
    WRITTEN_STATUS=$?
    NAMEI=$(docker exec "${SANDBOX}" namei -mo "${WRITTEN}" 2>&1)
    NAMEI_STATUS=$?
    # from the line of workspaces on: mode, owner and group of each entry
    SHARED_WAY=$(awk 'found || $4 == "workspaces" { found = 1; print $1, $2, $3 }' <<< "${NAMEI}")
    # workspaces, the folder of the scope, workspace, umask-probe, the file
    EXPECTED_WAY=$'drwxrws--- somebody workspace\ndrwxrws--- somebody workspace\ndrwxrws--- somebody workspace\ndrwxrws--- somebody workspace\n-rw-rw---- somebody workspace'
    GROUP_ACCESS=$(docker exec -u 1001:500 "${SANDBOX}" sh -c 'cat "$1" && echo "written by group 500" >> "$1" && tail -n 1 "$1" && id -u && id -G' group-access "${WRITTEN}" 2>&1)
    GROUP_ACCESS_STATUS=$?
    CREDENTIAL_ROOT=$(docker exec "${SANDBOX}" stat -c '%a %U:%G' /home/somebody/.ssh 2>&1)
    CREDENTIAL_ROOT_STATUS=$?
    LOGIN_KEY=$(docker exec "${SANDBOX}" stat -c '%a %U:%G %n' /etc/ssh/authorized_keys /etc/ssh/authorized_keys/somebody 2>&1)
    LOGIN_KEY_STATUS=$?
    docker exec "${SANDBOX}" test -e /home/somebody/.ssh/authorized_keys
    HOME_KEY_STATUS=$?
    if [[ ${SCOPES_BEFORE_STATUS} -eq 0 && -z "${SCOPES_BEFORE}" && ${HOME_GROUP_STATUS} -eq 0 && "${HOME_GROUP}" == "750 500" \
        && ${WRITTEN_STATUS} -eq 0 && "${WRITTEN}" == /home/somebody/workspaces/openclaw-ssh-*/workspace/umask-probe/written-by-the-write-tool.txt \
        && ${NAMEI_STATUS} -eq 0 && "${SHARED_WAY}" == "${EXPECTED_WAY}" \
        && ${GROUP_ACCESS_STATUS} -eq 0 && "${GROUP_ACCESS}" == $'written by the write tool\nwritten by group 500\n1001\n500' \
        && ${CREDENTIAL_ROOT_STATUS} -eq 0 && "${CREDENTIAL_ROOT}" == "700 somebody:somebody" \
        && ${LOGIN_KEY_STATUS} -eq 0 && "${LOGIN_KEY}" == $'755 root:root /etc/ssh/authorized_keys\n644 root:root /etc/ssh/authorized_keys/somebody' \
        && ${HOME_KEY_STATUS} -eq 1 ]]; then
        _pass "workspace_group_reads_and_writes_the_files_of_a_new_scope"
        echo "        namei: $(tail -n +2 <<< "${NAMEI}" | tr -s ' \n' ' ')"
    else
        _fail "workspace_group_reads_and_writes_the_files_of_a_new_scope" "scopes before the turns (exit ${SCOPES_BEFORE_STATUS}): ${SCOPES_BEFORE:-none}; home (exit ${HOME_GROUP_STATUS}): ${HOME_GROUP}; file (exit ${WRITTEN_STATUS}): ${WRITTEN}; namei (exit ${NAMEI_STATUS}): ${NAMEI}; read and write by 1001:500 (exit ${GROUP_ACCESS_STATUS}): ${GROUP_ACCESS}; ~/.ssh (exit ${CREDENTIAL_ROOT_STATUS}): ${CREDENTIAL_ROOT}; login key (exit ${LOGIN_KEY_STATUS}): ${LOGIN_KEY}; test -e ~/.ssh/authorized_keys ended with ${HOME_KEY_STATUS}"
    fi

    # the umask of OpenClaw: the process the entrypoint of the gateway replaced
    # itself with, the only child of the init process of the container
    GATEWAY_UMASK=$(docker exec "${GATEWAY}" node -e '
        const fs = require("fs")
        const found = []
        for (const pid of fs.readdirSync("/proc").filter((name) => /^\d+$/.test(name))) {
          try {
            const status = fs.readFileSync(`/proc/${pid}/status`, "utf8")
            if (/^PPid:\s*1$/m.test(status)) found.push(status.match(/^Umask:\s*(\d+)$/m)?.[1] ?? "none")
          } catch {}
        }
        console.log(found.join(" "))' 2>&1)
    GATEWAY_UMASK_STATUS=$?
fi

if [[ -n "${SANDBOX}" ]]; then
    SANDBOX_ENV=$(docker exec "${SANDBOX}" env 2>&1)
    SANDBOX_ENV_STATUS=$?
    # /run/secrets is listed only where it exists, so an absent directory ends
    # with 0 and no output, and a listing that fails ends with its own status
    SANDBOX_SECRET_FILES=$(docker exec "${SANDBOX}" sh -c 'if [ -e /run/secrets ]; then ls /run/secrets; fi' 2>&1)
    SANDBOX_SECRET_FILES_STATUS=$?
    LEAKED=""
    for value in "${SECRET_VALUES[@]}"; do
        [[ "${SANDBOX_ENV}" == *"${value}"* ]] && LEAKED="${LEAKED} ${value}"
    done
    if [[ ${SANDBOX_ENV_STATUS} -ne 0 || ${SANDBOX_SECRET_FILES_STATUS} -ne 0 ]]; then
        _fail "sandbox_holds_no_credential" "the environment (exit ${SANDBOX_ENV_STATUS}) or /run/secrets (exit ${SANDBOX_SECRET_FILES_STATUS}) of the sandbox could not be read"
    elif [[ -z "${LEAKED}" && -z "${SANDBOX_SECRET_FILES}" ]]; then
        _pass "sandbox_holds_no_credential"
    else
        _fail "sandbox_holds_no_credential" "in the sandbox:${LEAKED} ${SANDBOX_SECRET_FILES}"
    fi
else
    _fail "sandbox_holds_no_credential" "sandbox container not running"
fi

# the gateway image without OPENCLAW_UMASK and with a value that is no octal
# umask, each in a container of its own without network, as the stack starts
# the gateway; the entrypoint ends with the command it is given in the place of
# OpenClaw
GATEWAY_RUN=(docker run --rm "${STACK_LABELS[@]}" --network none -e OPENCLAW_GATEWAY_TOKEN=umask-test-token
    -e "OPENCLAW_SANDBOX_SSH_PRIVATE_KEY=-----BEGIN OPENSSH PRIVATE KEY-----\ntest\n-----END OPENSSH PRIVATE KEY-----"
    -e OPENCLAW_DUCKDUCKGO_ENABLED=false)
DEFAULT_UMASK=$("${GATEWAY_RUN[@]}" "${OPENCLAW_E2E_GATEWAY_IMAGE}" sh -c umask 2>&1)
DEFAULT_UMASK_STATUS=$?
if [[ ${GATEWAY_UMASK_STATUS:-1} -eq 0 && "${GATEWAY_UMASK:-}" == "0007" \
    && ${DEFAULT_UMASK_STATUS} -eq 0 && "$(tail -n 1 <<< "${DEFAULT_UMASK}")" == "0022" ]]; then
    _pass "gateway_umask_follows_openclaw_umask"
else
    _fail "gateway_umask_follows_openclaw_umask" "with OPENCLAW_UMASK=0007 the children of init (exit ${GATEWAY_UMASK_STATUS:-none}): ${GATEWAY_UMASK:-}; without it (exit ${DEFAULT_UMASK_STATUS}): $(tail -n 5 <<< "${DEFAULT_UMASK}")"
fi

REFUSED=$("${GATEWAY_RUN[@]}" -e OPENCLAW_UMASK=u=rwx,g=rwx "${OPENCLAW_E2E_GATEWAY_IMAGE}" sh -c 'echo command started' 2>&1)
REFUSED_STATUS=$?
if [[ ${REFUSED_STATUS} -ne 0 && "${REFUSED}" == *"OPENCLAW_UMASK must be an octal umask"* && "${REFUSED}" != *"u=rwx,g=rwx"* \
    && "${REFUSED}" != *"Setting All Secrets"* && "${REFUSED}" != *"command started"* ]]; then
    _pass "gateway_refuses_an_invalid_umask"
else
    _fail "gateway_refuses_an_invalid_umask" "exit ${REFUSED_STATUS}: $(tail -n 5 <<< "${REFUSED}")"
fi

if [[ -n "${GATEWAY}" ]]; then
    REFUSED=$(docker exec -e OPENCLAW_UMASK=0800 "${GATEWAY}" openclaw --version 2>&1)
    REFUSED_STATUS=$?
    if [[ ${REFUSED_STATUS} -ne 0 && "${REFUSED}" == *"OPENCLAW_UMASK must be an octal umask"* && "${REFUSED}" != *0800* && "${REFUSED}" != *"OpenClaw "* ]]; then
        _pass "openclaw_command_refuses_an_invalid_umask"
    else
        _fail "openclaw_command_refuses_an_invalid_umask" "exit ${REFUSED_STATUS}: $(tail -n 5 <<< "${REFUSED}")"
    fi
else
    _fail "openclaw_command_refuses_an_invalid_umask" "gateway container not running"
fi

echo ""
echo "==> Stack security contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
