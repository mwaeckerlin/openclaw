#!/usr/bin/env bash
# End to end of the sign-in through Traefik with forward auth, on the stack
# tests/forward-auth/docker-compose.yml: Authentik with its server, its worker
# and a proxy outpost, Traefik asking that outpost in front of the gateway in
# trusted-proxy mode, the MCP gateway beside it, and pytest with Playwright in
# the browser engines OPENCLAW_E2E_ENGINES names, by default Chromium and
# Firefox; a range of the pipeline runs one of them (package.json):
#
#   - the browser signs in through Authentik's login flow, the Control UI opens
#     without a token prompt, and the browser pairs its device over plain http
#     with automatic device approval
#   - a member of the admin group gets operator.admin, in the session and in
#     the grant of its paired device; another user gets neither, also when the
#     browser sends the scope header of an administrator
#   - a browser signed in through Traefik receives no device token from the
#     gateway; the grant stays in the record of its device
#   - an allowed user for whom the outpost sends no scope header is refused by
#     the gateway, also by a second gateway without an allow list, as
#     production runs, and a user outside the application is refused by Authentik;
#     headers from an address the gateway does not trust, forged headers
#     without a sign-in, a forged user header and a forged scope header through
#     Traefik are refused
#   - the MCP gateway runs OpenClaw commands as trusted proxy, and a refusal of
#     the gateway reaches the agent as the error of its command
#   - with the cron settings of the image, the scheduler runs a one-shot agent
#     turn and a one-shot command job at their time: the agent turn records
#     the answer of the model, qwen3:0.6b with a fixed seed on Ollama, the
#     command its exit code 0 and its output, both
#     in their run history; the jobs come from the Gateway RPC client of the
#     MCP gateway, as trusted proxy with operator.admin
#   - the gateway password of a Docker secret signs in from the gateway's own
#     loopback alone, never from a network client, also at the trusted address
#     of the MCP gateway
#   - `openclaw devices list` and `openclaw devices remove` in the gateway
#     container work with the gateway password of a Docker secret: the device
#     of the MCP gateway leaves the list, and its next call is refused
#
# The gateway derives from the one built from this checkout under the private
# tag of the stack. Usage: tests/forward-auth.sh   (with
# mwaeckerlin/openclaw-mcp-gateway 1.1.11 or later built in its own project or
# pulled from Docker Hub)

set -uo pipefail
cd "$(dirname "$0")/forward-auth" || exit 1

source ../stack.sh
stack_use openclaw-forward-auth-e2e
# the network proxy-gateway takes the /28 after the subnet of the checkout and
# the network gateway-mcp-gateway the /28 after that one, so this stack and the
# one of tests/oidc.sh, which takes the subnet of the checkout, run at the same
# time; the gateway trusts the fixed address of Traefik in the first and of the
# two MCP gateways in the second, at addresses 10 and 11, outside the first /29
# from which Docker hands out the dynamic addresses
PROXY_NET_BASE=$(( (E2E_NET_BASE + 16) % 256 ))
MCP_NET_BASE=$(( (E2E_NET_BASE + 32) % 256 ))
export OPENCLAW_E2E_PROXY_SUBNET="${E2E_NET}.${PROXY_NET_BASE}/28"
export OPENCLAW_E2E_PROXY_RANGE="${E2E_NET}.${PROXY_NET_BASE}/29"
export OPENCLAW_E2E_PROXY_ADDRESS="${E2E_NET}.$(( PROXY_NET_BASE + 10 ))"
export OPENCLAW_E2E_MCP_SUBNET="${E2E_NET}.${MCP_NET_BASE}/28"
export OPENCLAW_E2E_MCP_RANGE="${E2E_NET}.${MCP_NET_BASE}/29"
export OPENCLAW_E2E_MCP_ADDRESS="${E2E_NET}.$(( MCP_NET_BASE + 10 ))"
export OPENCLAW_E2E_MCP_REFUSED_ADDRESS="${E2E_NET}.$(( MCP_NET_BASE + 11 ))"
export OPENCLAW_E2E_AUTHENTIK_SECRET_KEY="e2e-authentik-secret-key-of-the-openclaw-forward-auth-stack"
export OPENCLAW_E2E_AUTHENTIK_DB_PASSWORD="e2e-authentik-db-password-of-the-forward-auth-stack"
export OPENCLAW_E2E_AUTHENTIK_ADMIN_PASSWORD="e2e-authentik-admin-password-of-the-forward-auth-stack"
export OPENCLAW_E2E_USER_PASSWORD="e2e-user-password-of-the-forward-auth-stack"
export OPENCLAW_E2E_GATEWAY_PASSWORD="e2e-gateway-password-of-the-forward-auth-stack"
# the device identity of the MCP gateway and its pairing on the gateway,
# generated for this run: generate-device-pairing.mjs prints each value as a
# JSON string for an env file, which is decoded here
if ! PAIRING=$(node "${STACK_ROOT}/generate-device-pairing.mjs" --stdout); then
    echo "FAIL  the device pairing of the MCP gateway could not be generated"
    exit 1
fi
while IFS='=' read -r name value; do
    case "${name}" in
        OPENCLAW_DEVICE_IDENTITY) OPENCLAW_E2E_DEVICE_IDENTITY=$(node -e 'process.stdout.write(JSON.parse(process.argv[1]))' "${value}") || exit 1 ;;
        OPENCLAW_DEVICE_PAIRING) OPENCLAW_E2E_DEVICE_PAIRING=$(node -e 'process.stdout.write(JSON.parse(process.argv[1]))' "${value}") || exit 1 ;;
    esac
done <<< "${PAIRING}"
export OPENCLAW_E2E_DEVICE_IDENTITY OPENCLAW_E2E_DEVICE_PAIRING
# the browser engines the image of the suite installs and the suite runs in
export OPENCLAW_E2E_ENGINES="${OPENCLAW_E2E_ENGINES:-chromium,firefox}"
if [[ ! "${OPENCLAW_E2E_ENGINES}" =~ ^(chromium|firefox|chromium,firefox)$ ]]; then
    echo "OPENCLAW_E2E_ENGINES is '${OPENCLAW_E2E_ENGINES}'; it must be chromium, firefox or chromium,firefox" >&2
    exit 2
fi
# Authentik and its outpost run from the images of the newest release, as
# production takes them; the run stops when GitHub does not name it
OPENCLAW_E2E_AUTHENTIK_VERSION=$(python3 "${STACK_ROOT}/tests/authentik-release.py") || exit 1
export OPENCLAW_E2E_AUTHENTIK_VERSION
COMPOSE=(docker compose -f docker-compose.yml)
# the images the services of the stack were built as
STACK_DOWN_ARGS=(--rmi local)
PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }
# the seconds since the start of the runner at the end of a stage, which the
# ranges of the pipeline are sized by (TESTS.md)
_stage() { echo "  STAGE $1 after ${SECONDS}s"; }

stack_subnet_free "${OPENCLAW_E2E_PROXY_SUBNET}" || exit 1
stack_subnet_free "${OPENCLAW_E2E_MCP_SUBNET}" || exit 1
stack_down || exit 1
stack_trap stack_cleanup

echo "==> Forward-auth sign-in end to end, Authentik ${OPENCLAW_E2E_AUTHENTIK_VERSION}, ${OPENCLAW_E2E_ENGINES}"
stack_private_build openclaw-gateway || exit 1
"${COMPOSE[@]}" build --quiet || exit 1
_stage "images built"

# the MCP gateway signs in as trusted proxy from 1.1.10 on, and from 1.1.11
# on openclaw_devices_list shows the scopes of each device token, which the
# grant test reads; an older image would not start without a token or would
# hide the grant, so its version is read before the stack starts
MCP_VERSION=$("${COMPOSE[@]}" run --rm --no-deps -T --entrypoint /usr/bin/node openclaw-mcp-gateway -p 'require("/app/package.json").version')
if [[ "${MCP_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$(printf '%s\n' 1.1.11 "${MCP_VERSION}" | sort -V | head -n 1)" == 1.1.11 ]]; then
    _pass "mcp_gateway_signs_in_as_trusted_proxy_from_its_version"
else
    _fail "mcp_gateway_signs_in_as_trusted_proxy_from_its_version" "mwaeckerlin/openclaw-mcp-gateway is «${MCP_VERSION}»; the test needs 1.1.11 or later, built in its own project or pulled from Docker Hub"
    exit 1
fi

# Authentik migrates its database at the first start, and compose waits for
# the health checks of its server and its worker
if ! "${COMPOSE[@]}" up -d --wait --wait-timeout 900 authentik-db authentik authentik-worker; then
    _fail "authentik_healthy" "$("${COMPOSE[@]}" logs --tail 40 authentik authentik-worker 2>&1)"
    exit 1
fi
_stage "Authentik healthy"

# the worker applies the blueprint after its start, and Authentik creates the
# token of the outpost with it; the token is read from the worker as soon as
# the outpost exists, for at most 600s, enough for a loaded machine
OUTPOST_TOKEN=""
READ_TOKEN='from authentik.outposts.models import Outpost; outpost = Outpost.objects.filter(name="openclaw-outpost").first(); print("OUTPOST_TOKEN=" + (outpost.token.key if outpost else ""))'
for _ in $(seq 1 120); do
    OUTPOST_TOKEN=$("${COMPOSE[@]}" exec -T authentik-worker ak shell -c "${READ_TOKEN}" 2>/dev/null | sed -n 's/^OUTPOST_TOKEN=//p')
    [[ -n "${OUTPOST_TOKEN}" ]] && break
    sleep 5
done
if [[ -n "${OUTPOST_TOKEN}" ]]; then
    _pass "authentik_outpost_created_by_the_blueprint"
else
    _fail "authentik_outpost_created_by_the_blueprint" "$("${COMPOSE[@]}" logs --tail 40 authentik authentik-worker 2>&1)"
    exit 1
fi
export OPENCLAW_E2E_OUTPOST_TOKEN="${OUTPOST_TOKEN}"
_stage "outpost token read"

# the gateway imports the device pairing with openclaw doctor before it
# starts, which takes minutes on a loaded machine; compose waits for the
# health checks of the gateway and the MCP gateways
if "${COMPOSE[@]}" up -d --wait --wait-timeout 900 ollama authentik-outpost traefik openclaw-gateway openclaw-gateway-open openclaw-mcp-gateway openclaw-mcp-gateway-refused; then
    _pass "gateway_healthy_in_trusted_proxy_mode"
else
    _fail "gateway_healthy_in_trusted_proxy_mode" "$("${COMPOSE[@]}" logs --tail 40 openclaw-gateway openclaw-gateway-open openclaw-mcp-gateway authentik-outpost 2>&1)"
    exit 1
fi
_stage "gateway healthy"

# cron_jobs <action> [<argument>...]: forward-auth/cron-jobs.mjs in the
# container of the MCP gateway, whose address the gateway trusts
cron_jobs() {
    "${COMPOSE[@]}" exec -T openclaw-mcp-gateway /usr/bin/node --input-type=module -e "$(cat cron-jobs.mjs)" "$@" 2>&1
}
# two one-shot jobs that fire 15s from now, created before the browser suite
# runs, so they fire while it runs
CRON_JOBS=$(cron_jobs add)
CRON_JOBS_STATUS=$?
read -r CRON_TAG CRON_AGENT_ID CRON_COMMAND_ID CRON_AT_MS <<< "$(grep -m 1 '^JOBS ' <<< "${CRON_JOBS}")"

if "${COMPOSE[@]}" run --rm browser; then
    _pass "browser_suite"
else
    _fail "browser_suite" "see the pytest output above"
fi
_stage "browser suite ended"

# the scheduler runs both jobs at their time: the agent turn ends with a text
# of the model, the command ends with 0 and its output, and each leaves its
# record in the run history
if [[ ${CRON_JOBS_STATUS} -eq 0 && "${CRON_TAG:-}" == JOBS ]]; then
    CRON_CHECK=$(cron_jobs check "${CRON_AGENT_ID}" "${CRON_COMMAND_ID}" "${CRON_AT_MS}")
    # the text of the agent turn came from Ollama: its request log holds an
    # answered completion; nothing else in the stack asks the model
    OLLAMA_LOG=$("${COMPOSE[@]}" logs --no-color ollama 2>&1)
    COMPLETIONS=$(grep -c -E '\| 200 \|.*POST +"/v1/chat/completions"' <<< "${OLLAMA_LOG}")
    # each request of the model with its status, duration and client address
    grep -E '\[GIN\].*"/v1/chat/completions"' <<< "${OLLAMA_LOG}" | sed 's/^/        /'
    for name in cron_agent_turn_runs_at_its_time cron_command_runs_at_its_time; do
        line=$(grep -m 1 -E "^(PASS|FAIL) ${name}:" <<< "${CRON_CHECK}")
        if [[ "${name}" == cron_agent_turn_runs_at_its_time && "${line}" == "PASS ${name}:"* && ${COMPLETIONS} -eq 0 ]]; then
            _fail "${name}" "the run passed, but Ollama answered no completion: $(tail -c 600 <<< "${OLLAMA_LOG}")"
        elif [[ "${line}" == "PASS ${name}:"* ]]; then
            _pass "${name}"
            echo "        ${line#PASS "${name}": }"
        else
            _fail "${name}" "${line:-$(tail -c 600 <<< "${CRON_CHECK}")}"
        fi
    done
else
    _fail "cron_agent_turn_runs_at_its_time" "the jobs were not created: $(tail -c 600 <<< "${CRON_JOBS}")"
    _fail "cron_command_runs_at_its_time" "the jobs were not created"
fi
_stage "cron jobs checked"

# the gateway password signs in from the gateway's own loopback alone: POST
# /tools/invoke with the correct password answers 200 there. With
# X-Forwarded-For from loopback it answers 403, because loopback is no trusted
# proxy (OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_LOOPBACK is false) and the gateway
# refuses forwarded client headers from such an address. The browser
# container, an address the gateway does not trust, gets 401, and so does the
# trusted address of the MCP gateway with X-Forwarded-For 192.0.2.10. From
# that trusted address, X-Forwarded-For 127.0.0.1 and «127.0.0.1, 192.0.2.10»
# name loopback as the client and are refused with 401 or 403 as well, so no
# network client gets the password taken as from loopback. The password comes
# from the Docker secret in the gateway, where curl reads the header from its
# standard input, and from the environment of this runner elsewhere
INVOKE_BODY='{"tool":"sessions_list","args":{}}'
loopback_status() {
    "${COMPOSE[@]}" exec -T openclaw-gateway sh -c 'body="$1"; shift; printf "header = \"Authorization: Bearer %s\"\n" "$(cat /run/secrets/openclaw_gateway_password)" | curl -K - -s -o /dev/null -w "%{http_code}" -m 30 -H "content-type: application/json" -d "${body}" "$@" http://127.0.0.1:18789/tools/invoke' _ "${INVOKE_BODY}" "$@" 2>&1
}
PASSWORD_LOOPBACK=$(loopback_status)
PASSWORD_LOOPBACK_FORWARDED=$(loopback_status -H "X-Forwarded-For: 192.0.2.10")
PASSWORD_UNTRUSTED=$("${COMPOSE[@]}" run --rm --no-deps -T -e OPENCLAW_E2E_GATEWAY_PASSWORD -e INVOKE_BODY="${INVOKE_BODY}" --entrypoint /opt/venv/bin/python browser -c '
import json, os, requests
assert os.environ.get("OPENCLAW_E2E_GATEWAY_PASSWORD"), "no password in the environment"
response = requests.post("http://openclaw-gateway:18789/tools/invoke", json=json.loads(os.environ["INVOKE_BODY"]), timeout=30,
                         headers={"Authorization": "Bearer " + os.environ["OPENCLAW_E2E_GATEWAY_PASSWORD"]})
print(response.status_code)' 2>&1)
# proxy_status <X-Forwarded-For>: the status of the call with the password from
# the trusted address of the MCP gateway
proxy_status() {
    "${COMPOSE[@]}" exec -T -e OPENCLAW_E2E_GATEWAY_PASSWORD -e INVOKE_BODY="${INVOKE_BODY}" openclaw-mcp-gateway /usr/bin/node -e '
if (!process.env.OPENCLAW_E2E_GATEWAY_PASSWORD) { console.log("no password in the environment"); process.exit(1) }
fetch("http://openclaw-gateway:18789/tools/invoke", { method: "POST", body: process.env.INVOKE_BODY, headers: {
  authorization: `Bearer ${process.env.OPENCLAW_E2E_GATEWAY_PASSWORD}`, "content-type": "application/json", "x-forwarded-for": process.argv[1] } })
  .then((response) => console.log(response.status), (error) => { console.log(`error ${error.message}`); process.exit(1) })' "$1" 2>&1
}
PASSWORD_PROXY=$(proxy_status "192.0.2.10")
PASSWORD_PROXY_LOOPBACK=$(proxy_status "127.0.0.1")
PASSWORD_PROXY_LOOPBACK_CHAIN=$(proxy_status "127.0.0.1, 192.0.2.10")
if [[ "${PASSWORD_LOOPBACK}" == 200 && "${PASSWORD_LOOPBACK_FORWARDED}" == 403 && "$(tail -n 1 <<< "${PASSWORD_UNTRUSTED}")" == 401 \
    && "${PASSWORD_PROXY}" == 401 && "${PASSWORD_PROXY_LOOPBACK}" =~ ^40[13]$ && "${PASSWORD_PROXY_LOOPBACK_CHAIN}" =~ ^40[13]$ ]]; then
    _pass "gateway_password_signs_in_from_loopback_alone"
    echo "        trusted proxy address with X-Forwarded-For 127.0.0.1: ${PASSWORD_PROXY_LOOPBACK}, with «127.0.0.1, 192.0.2.10»: ${PASSWORD_PROXY_LOOPBACK_CHAIN}"
else
    _fail "gateway_password_signs_in_from_loopback_alone" "loopback ${PASSWORD_LOOPBACK}, loopback with X-Forwarded-For ${PASSWORD_LOOPBACK_FORWARDED}, untrusted address $(tail -c 300 <<< "${PASSWORD_UNTRUSTED}"), trusted proxy address with X-Forwarded-For 192.0.2.10 ${PASSWORD_PROXY}, with 127.0.0.1 ${PASSWORD_PROXY_LOOPBACK}, with «127.0.0.1, 192.0.2.10» ${PASSWORD_PROXY_LOOPBACK_CHAIN}"
fi
_stage "gateway password checked"

# the operator removes a paired device with the openclaw command in the
# gateway container, which takes the gateway password from its Docker secret:
# the device of the MCP gateway stands in the list, the removal takes it out,
# and the next call of the MCP gateway, which went through before, is refused
# with «NOT_PAIRED: pairing required»;
# it runs last, as every other call of the MCP gateway needs the device
devices_cli() {
    "${COMPOSE[@]}" exec -T openclaw-gateway openclaw devices "$@" --json 2>&1
}
MCP_DEVICE_ID=$(node -e 'process.stdout.write(JSON.parse(process.argv[1]).deviceId)' "${OPENCLAW_E2E_DEVICE_IDENTITY}")
MCP_DEVICE_ID_STATUS=$?
if [[ ${MCP_DEVICE_ID_STATUS} -eq 0 && -n "${MCP_DEVICE_ID}" ]]; then
    LISTED=$(devices_cli list)
    LISTED_STATUS=$?
    BEFORE=$(cron_jobs list)
    BEFORE_STATUS=$?
    REMOVED=$(devices_cli remove "${MCP_DEVICE_ID}")
    REMOVED_STATUS=$?
    AFTER=$(devices_cli list)
    AFTER_STATUS=$?
    REFUSED=$(cron_jobs list)
    REFUSED_STATUS=$?
fi
if [[ ${MCP_DEVICE_ID_STATUS} -ne 0 || -z "${MCP_DEVICE_ID}" ]]; then
    _fail "device_removed_in_the_gateway_container_is_refused" "the device id of the MCP gateway could not be read from its generated identity (exit ${MCP_DEVICE_ID_STATUS})"
elif [[ ${LISTED_STATUS} -eq 0 && "${LISTED}" == *"\"${MCP_DEVICE_ID}\""* && ${BEFORE_STATUS} -eq 0 && "${BEFORE}" == LISTED* \
    && ${REMOVED_STATUS} -eq 0 && "${REMOVED}" == *"\"${MCP_DEVICE_ID}\""* \
    && ${AFTER_STATUS} -eq 0 && "${AFTER}" == *'"paired"'* && "${AFTER}" != *"\"${MCP_DEVICE_ID}\""* \
    && ${REFUSED_STATUS} -ne 0 && "${REFUSED}" == "FAIL cron_jobs_list: "*"pairing required"* ]]; then
    _pass "device_removed_in_the_gateway_container_is_refused"
    echo "        ${REFUSED}"
else
    _fail "device_removed_in_the_gateway_container_is_refused" "list (exit ${LISTED_STATUS}): $(tail -c 300 <<< "${LISTED}"); call before (exit ${BEFORE_STATUS}): ${BEFORE}; remove (exit ${REMOVED_STATUS}): $(tail -c 300 <<< "${REMOVED}"); list after (exit ${AFTER_STATUS}): $(tail -c 300 <<< "${AFTER}"); call after (exit ${REFUSED_STATUS}): ${REFUSED}"
fi
_stage "device removed"
echo ""
echo "==> Forward-auth sign-in end to end: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    "${COMPOSE[@]}" logs --tail 60 authentik authentik-worker openclaw-gateway openclaw-gateway-open openclaw-mcp-gateway openclaw-mcp-gateway-refused traefik authentik-outpost 2>&1
    exit 1
fi
