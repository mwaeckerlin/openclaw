#!/usr/bin/env bash
# End to end of the sign-in at an OIDC identity provider, on the stack
# tests/oidc/docker-compose.yml: Authentik, an oauth2-proxy and
# mwaeckerlin/reverse-proxy with OIDC_AUTH in front of the gateway in
# trusted-proxy mode, and pytest with Playwright in Chromium and Firefox:
#
#   - the user signed in at Authentik reaches the chat of the Control UI and
#     the HTTP API of the gateway without a token
#   - a user Authentik signed in who is not among the allowed users, a forged
#     user header through the proxy, and a forged user header from an address
#     the gateway does not trust are refused
#   - the path the proxy forwards without a sign-in reaches the relay of the
#     alert route alone: the alert route takes its token and writes into the
#     chat with the gateway password, and no websocket opens there
#
# The gateway and the relay derive from the ones built from this checkout
# under the private tags of the stack. Usage: tests/oidc.sh   (with mwaeckerlin/reverse-proxy
# built in its own project or pulled from Docker Hub)

set -uo pipefail
cd "$(dirname "$0")/oidc"

source ../stack.sh
stack_use openclaw-oidc-e2e
# the network proxy-gateway takes the subnet of the checkout, and the gateway
# trusts the fixed address of the reverse proxy in it
export OPENCLAW_E2E_PROXY_ADDRESS="$(stack_address 10)"
export OPENCLAW_E2E_AUTHENTIK_SECRET_KEY="e2e-authentik-secret-key-of-the-openclaw-oidc-stack"
export OPENCLAW_E2E_AUTHENTIK_DB_PASSWORD="e2e-authentik-db-password-of-the-oidc-stack"
export OPENCLAW_E2E_AUTHENTIK_ADMIN_PASSWORD="e2e-authentik-admin-password-of-the-oidc-stack"
export OPENCLAW_E2E_OIDC_CLIENT_SECRET="e2e-oidc-client-secret-of-the-openclaw-oidc-stack"
# the oauth2-proxy takes a cookie secret of exactly 16, 24 or 32 bytes
export OPENCLAW_E2E_OIDC_COOKIE_SECRET="openclaw-oidc-e2e-cookie-secret!"
export OPENCLAW_E2E_USER_PASSWORD="e2e-user-password-of-the-oidc-stack"
# ends in a newline, as a secret file written by echo does; the entrypoint
# writes that newline as the two characters \n, which the gateway then holds
export OPENCLAW_E2E_GATEWAY_PASSWORD=$'e2e-gateway-password-of-the-oidc-stack\n'
export OPENCLAW_E2E_GATEWAY_PASSWORD_HELD='e2e-gateway-password-of-the-oidc-stack\n'
export OPENCLAW_E2E_ALERT_TOKEN="e2e-alert-token-of-the-oidc-stack"
# Authentik runs from the image of its newest release, as production takes it;
# the run stops when GitHub does not name it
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

stack_subnet_free "${E2E_SUBNET}" || exit 1
stack_down || exit 1
stack_trap stack_cleanup

echo "==> OIDC sign-in end to end, Authentik ${OPENCLAW_E2E_AUTHENTIK_VERSION}"
stack_private_build openclaw-gateway openclaw-alert-relay || exit 1
"${COMPOSE[@]}" build --quiet || exit 1
"${COMPOSE[@]}" up -d authentik-db authentik authentik-worker oauth2-proxy openclaw-gateway openclaw-alert-relay reverse-proxy || exit 1

GATEWAY_UP=""
for _ in $(seq 1 150); do
    case "$(docker inspect --format '{{.State.Health.Status}}' "$("${COMPOSE[@]}" ps -q openclaw-gateway)" 2>/dev/null)" in
        healthy) GATEWAY_UP=yes; break ;;
        unhealthy) break ;;
    esac
    sleep 2
done
if [[ -n "${GATEWAY_UP}" ]]; then
    _pass "gateway_healthy_in_trusted_proxy_mode"
else
    _fail "gateway_healthy_in_trusted_proxy_mode" "$("${COMPOSE[@]}" logs --tail 40 openclaw-gateway 2>&1)"
    exit 1
fi

# the gateway password opens the HTTP API from the gateway's own loopback
# address, so its refusal from another address in the browser suite is no
# wrong password. After the password, OpenClaw answers 503 «Tool policies are
# starting. Please retry.» with Retry-After until its plugin runtime is ready,
# which can be minutes after /healthz turned healthy, so the probe asks again
# on 503 for up to 300s.
STATUS=$("${COMPOSE[@]}" exec -T openclaw-gateway node -e '
    const invoke = () => fetch("http://127.0.0.1:18789/tools/invoke", { method: "POST",
        headers: { authorization: "Bearer " + process.argv[1], "content-type": "application/json" },
        body: JSON.stringify({ tool: "sessions_list", args: {} }) });
    const deadline = Date.now() + 300000;
    const probe = async () => {
        for (;;) {
            const response = await invoke();
            if (response.status !== 503 || Date.now() > deadline) return response.status;
            await new Promise((resolve) => setTimeout(resolve, 2000));
        }
    };
    probe().then((status) => console.log(status)).catch((error) => console.log(error.message))
' "${OPENCLAW_E2E_GATEWAY_PASSWORD_HELD}" 2>&1)
STATUS_EXIT=$?
if [[ ${STATUS_EXIT} -eq 0 && "${STATUS}" == 200 ]]; then
    _pass "gateway_password_taken_on_loopback"
else
    _fail "gateway_password_taken_on_loopback" "status ${STATUS}, probe ended with ${STATUS_EXIT}"
fi

# the websocket handshake of the browser suite opens the gateway's websocket
# on its loopback address, so the 404 below the path without sign-in is the
# answer of the relay and no wrong handshake
UPGRADE=$("${COMPOSE[@]}" exec -T openclaw-gateway node -e '
    const socket = require("node:net").connect(18789, "127.0.0.1", () => socket.write([
        "GET / HTTP/1.1", "Host: 127.0.0.1", "Upgrade: websocket", "Connection: Upgrade",
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Version: 13", "", ""].join("\r\n")))
    socket.setTimeout(30000, () => { console.log("no answer"); socket.destroy() })
    socket.once("data", (data) => { console.log(String(data).split("\r\n")[0]); socket.destroy() })
' 2>&1)
UPGRADE_EXIT=$?
if [[ ${UPGRADE_EXIT} -eq 0 && "${UPGRADE}" == "HTTP/1.1 101 "* ]]; then
    _pass "websocket_handshake_opens_on_loopback"
else
    _fail "websocket_handshake_opens_on_loopback" "${UPGRADE}, probe ended with ${UPGRADE_EXIT}"
fi

if "${COMPOSE[@]}" run --rm browser; then
    _pass "browser_suite"
else
    _fail "browser_suite" "see the pytest output above"
fi

echo ""
echo "==> OIDC sign-in end to end: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    "${COMPOSE[@]}" logs --tail 60 authentik authentik-worker openclaw-gateway openclaw-alert-relay reverse-proxy oauth2-proxy 2>&1
    exit 1
fi
