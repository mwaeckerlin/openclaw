#!/usr/bin/env bash
# Gateway image contract: the built image runs the OpenClaw release it ships,
# and that release accepts the configuration the entrypoint renders.
#
#   - the image builds on the official openclaw/openclaw:latest the build pulled
#   - for every group of environment variables the template reacts to, the
#     entrypoint renders a configuration that `openclaw config validate`
#     accepts — a key the current OpenClaw schema no longer knows fails here
#   - the gateway starts with the rendered configuration and answers /healthz
#   - openclaw.json keeps the ${VAR} placeholders, and the gateway accepts the
#     token it resolves from them
#   - with LITELLM_BASE_URL alone, a model call reaches the endpoint without
#     an Authorization header
#
# The containers run without network: model discovery then fails fast with a
# warning, exactly as it does when a provider is unreachable. The LiteLLM check
# runs on a network of its own with a recording endpoint.
#
# Tests the gateway built from this checkout under the private tag of its
# stack, or the image given as the argument.
# Usage: tests/gateway-image.sh [<image>]

set -uo pipefail
cd "$(dirname "$0")/.."

source tests/stack.sh
stack_use openclaw-gateway-image-test
SOURCE="${1:-the gateway of this checkout}"
# the tag of this run, built from this checkout or from the argument
IMAGE="${OPENCLAW_E2E_GATEWAY_IMAGE}"
# the base the build pulls; `pull: true` in docker-compose.yml keeps it current
BASE_IMAGE="openclaw/openclaw:latest"
NAME="${COMPOSE_PROJECT_NAME}-healthz"
NETWORK="${COMPOSE_PROJECT_NAME}-network"
STUB="${COMPOSE_PROJECT_NAME}-stub"
VOLUME="${COMPOSE_PROJECT_NAME}-config"
SECRETS="${COMPOSE_PROJECT_NAME}-secrets"
PAIRED="${COMPOSE_PROJECT_NAME}-paired"
BIND_LAN="${COMPOSE_PROJECT_NAME}-lan"
BIND_LOOPBACK="${COMPOSE_PROJECT_NAME}-loopback"
PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

stack_down || exit 1
SECRETS_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "${SECRETS_DIR}"
    stack_cleanup
}
stack_trap cleanup

# the recording OpenAI-compatible endpoint shared by the tests
STUB_SERVER="$(cat tests/openai-stub.cjs)"

# the gateway with a device pairing runs without a network, so its doctor
# cannot install DuckDuckGo from npm and would wait for three attempts
BASE_ENV=(
    -e OPENCLAW_GATEWAY_TOKEN=test-token
    -e "OPENCLAW_SANDBOX_SSH_PRIVATE_KEY=-----BEGIN OPENSSH PRIVATE KEY-----\ntest\n-----END OPENSSH PRIVATE KEY-----"
    -e OPENCLAW_DUCKDUCKGO_ENABLED=false
)

# wait_healthy: <container> — until the gateway answers /healthz or stops
wait_healthy() {
    for _ in $(seq 1 150); do
        if docker exec "$1" node -e "fetch('http://127.0.0.1:18789/healthz').then((r)=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" 2>/dev/null; then
            return 0
        fi
        if [[ "$(docker inspect --format '{{.State.Running}}' "$1" 2>/dev/null)" != "true" ]]; then
            return 1
        fi
        sleep 2
    done
    return 1
}

echo "==> Gateway image contract: ${SOURCE}"

if [[ $# -gt 0 ]] && ! docker image inspect "$1" >/dev/null 2>&1; then
    _fail "image_present" "$1 is not built — run npm run build first"
else
    stack_product openclaw-gateway "$@" || exit 1
    _pass "image_present"

    # the layers of the official image the build pulled must open the layer
    # list of the gateway image; a source label proves nothing, a copy built
    # from the upstream Dockerfile carries the same one. BuildKit keeps the
    # base it pulled in its own cache, so the image store holds none or an
    # older release under the same tag; it is pulled here for the comparison.
    # A published image (OPENCLAW_E2E_PUBLISHED_IMAGES, tests/stack.sh) is
    # tested after its build, when latest can name a newer release, so it is
    # compared with the release of the official image it records as its version
    COMPARED_BASE="${BASE_IMAGE}"
    if [[ "${OPENCLAW_E2E_PUBLISHED_IMAGES:-false}" == true ]]; then
        COMPARED_BASE="openclaw/openclaw:$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "${IMAGE}" 2>/dev/null)"
    fi
    docker pull --quiet "${COMPARED_BASE}" >/dev/null
    BASE_LAYERS=$(docker image inspect --format '{{join .RootFS.Layers " "}}' "${COMPARED_BASE}" 2>/dev/null)
    BASE_LAYERS_STATUS=$?
    IMAGE_LAYERS=$(docker image inspect --format '{{join .RootFS.Layers " "}}' "${IMAGE}")
    IMAGE_LAYERS_STATUS=$?
    if [[ ${BASE_LAYERS_STATUS} -ne 0 || ${IMAGE_LAYERS_STATUS} -ne 0 ]]; then
        _fail "official_openclaw_base" "the layers of ${COMPARED_BASE} (exit ${BASE_LAYERS_STATUS}) or of ${IMAGE} (exit ${IMAGE_LAYERS_STATUS}) could not be read"
    elif [[ -n "${BASE_LAYERS}" && "${IMAGE_LAYERS}" == "${BASE_LAYERS}"* ]]; then
        _pass "official_openclaw_base"
    else
        _fail "official_openclaw_base" "${IMAGE} is not built on the layers of ${COMPARED_BASE}"
    fi

    # the skills of this image each in a directory of their own beside the
    # skills OpenClaw ships; a SKILL.md directly in /app/skills is one copied
    # over the other; the check prints what is wrong and ends with 0
    SKILLS=$(docker run --rm "${STACK_LABELS[@]}" --network none --entrypoint sh "${IMAGE}" -c \
        'for skill in ssh-sandbox opencode-delegation openclaw-mcp-gateway mcp-github; do [ -f "/app/skills/$skill/SKILL.md" ] || echo "missing $skill"; done; [ -e /app/skills/SKILL.md ] && echo "stray /app/skills/SKILL.md"; exit 0' 2>&1)
    SKILLS_STATUS=$?
    if [[ ${SKILLS_STATUS} -eq 0 && -z "${SKILLS}" ]]; then
        _pass "skills_in_image"
    else
        _fail "skills_in_image" "exit ${SKILLS_STATUS}: $(echo "${SKILLS}" | tr '\n' ' ')"
    fi

    VERSION=$(docker run --rm "${STACK_LABELS[@]}" --network none --entrypoint node "${IMAGE}" openclaw.mjs --version 2>&1)
    echo "        OpenClaw in the image: ${VERSION}"

    # validate: <name> <env…> — render with the entrypoint, validate with OpenClaw
    validate() {
        local name="$1"
        shift
        local out
        if out=$(docker run --rm "${STACK_LABELS[@]}" --network none "${BASE_ENV[@]}" "$@" "${IMAGE}" node openclaw.mjs config validate 2>&1); then
            _pass "config_valid_${name}"
        else
            _fail "config_valid_${name}" "$(echo "${out}" | tail -n 15)"
        fi
    }

    # the production default with DuckDuckGo on; a fresh container runs no doctor
    validate defaults -e OPENCLAW_DUCKDUCKGO_ENABLED=true
    validate model_providers \
        -e OPENAI_API_KEY=sk-test \
        -e OPENROUTER_API_KEY=or-test \
        -e ANTHROPIC_API_KEY=an-test \
        -e GOOGLE_API_KEY=gg-test
    validate litellm \
        -e LITELLM_MASTER_KEY=llm-test \
        -e LITELLM_BASE_URL=http://litellm:4000
    validate chat_channels \
        -e OPENCLAW_TELEGRAM_BOT_TOKEN=123:tg \
        -e OPENCLAW_DISCORD_BOT_TOKEN=dc-test \
        -e OPENCLAW_SLACK_BOT_TOKEN=xoxb-test \
        -e OPENCLAW_SLACK_APP_TOKEN=xapp-test \
        -e OPENCLAW_WHATSAPP_ENABLED=true
    validate more_chat_channels \
        -e OPENCLAW_MATTERMOST_BOT_TOKEN=mm-test \
        -e OPENCLAW_MATTERMOST_BASE_URL=https://mattermost.example \
        -e OPENCLAW_MATRIX_HOMESERVER=https://matrix.example \
        -e OPENCLAW_MATRIX_ACCESS_TOKEN=mx-test \
        -e OPENCLAW_MSTEAMS_APP_ID=ms-id \
        -e OPENCLAW_MSTEAMS_APP_PASSWORD=ms-test \
        -e OPENCLAW_MSTEAMS_TENANT_ID=ms-tenant \
        -e OPENCLAW_IRC_ENABLED=true \
        -e OPENCLAW_IRC_HOST=irc.example \
        -e OPENCLAW_IRC_PORT=6697 \
        -e OPENCLAW_IRC_TLS=true \
        -e OPENCLAW_SIGNAL_ACCOUNT=+41000000000 \
        -e OPENCLAW_IMESSAGE_ENABLED=true \
        -e OPENCLAW_GOOGLECHAT_SERVICE_ACCOUNT_FILE=/run/secrets/googlechat.json
    validate speech_and_scheduling \
        -e OPENCLAW_TTS_PROVIDER=openai \
        -e OPENCLAW_TTS_MODEL_OVERRIDES_ENABLED=false \
        -e OPENCLAW_CRON_ENABLED=true \
        -e OPENCLAW_BASE_PATH=/openclaw \
        -e 'OPENCLAW_ALLOWED_ORIGINS_JSON=["https://openclaw.example"]'
    validate tools_and_skills \
        -e OPENCLAW_BRAVE_API_KEY=br-test \
        -e OPENCLAW_GITHUB_TOKEN=gh-test \
        -e OPENCLAW_GITEA_HOST=https://gitea.example \
        -e OPENCLAW_GITEA_TOKEN=gt-test \
        -e OPENCLAW_NOTION_API_KEY=nt-test \
        -e OPENCLAW_TRELLO_API_KEY=tr-test \
        -e OPENCLAW_ELEVENLABS_API_KEY=el-test
    validate hindsight_and_litellm_without_key \
        -e OPENCLAW_HINDSIGHT_SHARED_URL=http://hindsight:8888/mcp/shared/ \
        -e OPENCLAW_HINDSIGHT_OWN_URL=http://hindsight:8888/mcp/openclaw/ \
        -e LITELLM_BASE_URL=http://litellm-proxy:4000
    validate hindsight_and_litellm_with_scoped_keys \
        -e OPENCLAW_HINDSIGHT_SHARED_URL=http://hindsight:8888/mcp/shared/ \
        -e OPENCLAW_HINDSIGHT_OWN_URL=http://hindsight:8888/mcp/openclaw/ \
        -e OPENCLAW_HINDSIGHT_API_KEY=hs-test \
        -e LITELLM_BASE_URL=http://litellm:4000 \
        -e LITELLM_API_KEY=sk-scoped-test
    # the plugin litellm-subscription from its load path, the native page of
    # the Control UI, and the webhooks beside the internal hooks
    validate subscription_login_alerts_and_webhooks \
        -e LITELLM_BASE_URL=http://litellm:4000 \
        -e LITELLM_SUBSCRIPTION_LOGIN_URL=https://litellm.example.org/mysubs \
        -e OPENCLAW_ALERT_TOKEN=alert-test \
        -e OPENCLAW_HOOKS_TOKEN=hooks-test \
        -e 'OPENCLAW_HOOKS_ALLOWED_AGENT_IDS_JSON=["main"]'

    # sign-in through a reverse proxy: trusted-proxy mode with every setting,
    # and without the gateway token, which that mode refuses
    TRUSTED_PROXY_ENV=(
        -e "OPENCLAW_SANDBOX_SSH_PRIVATE_KEY=-----BEGIN OPENSSH PRIVATE KEY-----\ntest\n-----END OPENSSH PRIVATE KEY-----"
        -e OPENCLAW_GATEWAY_AUTH_MODE=trusted-proxy
        -e 'OPENCLAW_TRUSTED_PROXIES_JSON=["10.231.57.10"]'
        -e OPENCLAW_ALERT_TOKEN=alert-test
    )
    TRUSTED_PROXY_SETTINGS=(
        -e OPENCLAW_GATEWAY_PASSWORD=password-test
        -e OPENCLAW_GATEWAY_TRUSTED_PROXY_USER_HEADER=X-Auth-Request-Name
        -e 'OPENCLAW_GATEWAY_TRUSTED_PROXY_REQUIRED_HEADERS_JSON=["X-Auth-Request-Groups"]'
        -e 'OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_USERS_JSON=["oc-user"]'
        -e OPENCLAW_GATEWAY_TRUSTED_PROXY_ALLOW_LOOPBACK=false
        -e OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE=true
        -e 'OPENCLAW_GATEWAY_TRUSTED_PROXY_DEVICE_AUTO_APPROVE_SCOPES_JSON=["operator.read","operator.write"]'
        -e 'OPENCLAW_GATEWAY_AUTH_IDENTITY_SCOPES_JSON={"oc-user":["operator.admin"]}'
    )
    # trusted_proxy_get: <key> — the value OpenClaw reads from the configuration the entrypoint rendered
    trusted_proxy_get() {
        docker run --rm "${STACK_LABELS[@]}" --network none "${TRUSTED_PROXY_ENV[@]}" "${TRUSTED_PROXY_SETTINGS[@]}" "${IMAGE}" node openclaw.mjs config get "$1" 2>&1 | tail -n 1
    }
    if ! out=$(docker run --rm "${STACK_LABELS[@]}" --network none "${TRUSTED_PROXY_ENV[@]}" "${TRUSTED_PROXY_SETTINGS[@]}" "${IMAGE}" node openclaw.mjs config validate 2>&1); then
        _fail "config_valid_trusted_proxy" "$(echo "${out}" | tail -n 15)"
    elif [[ "$(trusted_proxy_get gateway.auth.trustedProxy.userHeader)" != *X-Auth-Request-Name* \
        || "$(trusted_proxy_get gateway.auth.trustedProxy.deviceAutoApprove.enabled)" != *true* ]]; then
        _fail "config_valid_trusted_proxy" "OpenClaw reads userHeader $(trusted_proxy_get gateway.auth.trustedProxy.userHeader), deviceAutoApprove.enabled $(trusted_proxy_get gateway.auth.trustedProxy.deviceAutoApprove.enabled)"
    else
        _pass "config_valid_trusted_proxy"
    fi
    REFUSED=$(docker run --rm "${STACK_LABELS[@]}" --network none "${TRUSTED_PROXY_ENV[@]}" -e OPENCLAW_GATEWAY_TOKEN=test-token "${IMAGE}" node openclaw.mjs --version 2>&1)
    if [[ $? -ne 0 && "${REFUSED}" == *"OPENCLAW_GATEWAY_AUTH_MODE=trusted-proxy takes no OPENCLAW_GATEWAY_TOKEN"* ]]; then
        _pass "trusted_proxy_with_token_refused"
    else
        _fail "trusted_proxy_with_token_refused" "$(echo "${REFUSED}" | tail -n 5)"
    fi

    # the plugin as the build installs it: its files, and node_modules/openclaw
    # on the host package, which is where its SDK imports resolve
    PLUGIN=$(docker run --rm "${STACK_LABELS[@]}" --network none --entrypoint sh "${IMAGE}" -c '
        cd /app/plugins/litellm-subscription || exit 1
        for file in package.json openclaw.plugin.json index.js subscription.js dist/control-ui/index.js; do [ -f "$file" ] || echo "missing $file"; done
        [ "$(readlink node_modules/openclaw)" = /app ] || echo "node_modules/openclaw does not name /app"
        node --input-type=module -e "await import(\"/app/plugins/litellm-subscription/node_modules/openclaw/dist/plugin-sdk/plugin-entry.js\")" || echo "the SDK does not load"
        find . -perm -o+w ! -type l | grep . && echo "world-writable files"
        true' 2>&1)
    PLUGIN_STATUS=$?
    if [[ ${PLUGIN_STATUS} -eq 0 && -z "${PLUGIN}" ]]; then
        _pass "subscription_plugin_in_image"
    else
        _fail "subscription_plugin_in_image" "exit ${PLUGIN_STATUS}: $(echo "${PLUGIN}" | tr '\n' ' ')"
    fi

    # the address of a model discovery that fails stands in the log without
    # its user, password, query and fragment; the container has no network,
    # so both discoveries fail
    LEAK=$(docker run --rm "${STACK_LABELS[@]}" --network none "${BASE_ENV[@]}" \
        -e "LITELLM_BASE_URL=http://user:synthetic-token@litellm.invalid:4000/?key=synthetic-query#synthetic-fragment" \
        -e OPENAI_API_KEY=sk-test \
        -e "OPENCLAW_OPENAI_BASE_URL=http://user:synthetic-token@openai.invalid/v1" \
        "${IMAGE}" node openclaw.mjs --version 2>&1)
    if [[ "${LEAK}" == *"LiteLLM models from http://litellm.invalid:4000/ "* && "${LEAK}" == *"OpenAI models from http://openai.invalid/v1/models "* \
        && "${LEAK}" != *synthetic* && "${LEAK}" != *"user:"* ]]; then
        _pass "discovery_warning_hides_url_credentials"
    else
        _fail "discovery_warning_hides_url_credentials" "$(grep -i "could not discover" <<< "${LEAK}")"
    fi

    # a malformed login URL stops the gateway at its start and says why
    REFUSED=$(docker run --rm "${STACK_LABELS[@]}" --network none "${BASE_ENV[@]}" -e LITELLM_SUBSCRIPTION_LOGIN_URL=ftp://litellm.example.org/mysubs "${IMAGE}" node openclaw.mjs --version 2>&1)
    if [[ $? -ne 0 && "${REFUSED}" == *"LITELLM_SUBSCRIPTION_LOGIN_URL is"*"it must start with http:// or https://"* ]]; then
        _pass "invalid_login_url_refused"
    else
        _fail "invalid_login_url_refused" "$(echo "${REFUSED}" | tail -n 5)"
    fi

    # LiteLLM without a key: a model call through the local inference path
    # reaches the endpoint carrying only the public placeholder
    # "proxy-supplied" (OpenClaw sends no provider request without some key),
    # and model discovery carries no header at all; the real key is what the
    # proxy in front of LiteLLM puts into the Authorization header
    stack_network "${NETWORK}" || exit 1
    stack_container run -d "${STACK_LABELS[@]}" --name "${STUB}" --network "${NETWORK}" --entrypoint node "${IMAGE}" -e "${STUB_SERVER}" || exit 1
    STUB_ID="${STACK_CONTAINER}"
    INFER=$(docker run --rm "${STACK_LABELS[@]}" --network "${NETWORK}" "${BASE_ENV[@]}" \
        -e "LITELLM_BASE_URL=http://${STUB}:4000" \
        "${IMAGE}" node openclaw.mjs infer model run --local --model litellm/stub-model --prompt "Reply with exactly: pong" --json 2>&1)
    INFER_STATUS=$?
    STUB_LOG=$(docker logs "${STUB_ID}" 2>&1)
    STUB_LOG_STATUS=$?
    if [[ ${INFER_STATUS} -eq 0 && "${INFER}" == *pong* && ${STUB_LOG_STATUS} -eq 0 ]] \
        && echo "${STUB_LOG}" | grep -qE "REQUEST POST [^ ]*/chat/completions authorization=Bearer proxy-supplied$" \
        && echo "${STUB_LOG}" | grep -qE "REQUEST GET /v1/models authorization=none$" \
        && ! echo "${STUB_LOG}" | grep "REQUEST" | grep -qvE "authorization=(none|Bearer proxy-supplied)$"; then
        _pass "litellm_called_without_key"
    else
        _fail "litellm_called_without_key" "exit ${INFER_STATUS}; $(echo "${INFER}" | tail -n 15); endpoint log (exit ${STUB_LOG_STATUS}): ${STUB_LOG}"
    fi

    # the gateway runs on a fresh named volume, as in the stack, so the check
    # covers the ownership a new volume takes over from the image
    stack_volume "${VOLUME}" || exit 1
    HEALTHY=""
    NAME_ID=""
    if stack_container run -d "${STACK_LABELS[@]}" --name "${NAME}" --network none -v "${VOLUME}:/home/node/.openclaw" "${BASE_ENV[@]}" "${IMAGE}"; then
        NAME_ID="${STACK_CONTAINER}"
        wait_healthy "${NAME_ID}" && HEALTHY=yes
    fi
    # /healthz also answers after the gateway rejected keys of its
    # configuration or migrated retired ones away at startup (it then runs on
    # built-in defaults), so its log, read whole, must report neither
    HEALTH_LOG=""
    HEALTH_LOG_STATUS=1
    if [[ -n "${NAME_ID}" ]]; then
        HEALTH_LOG=$(docker logs "${NAME_ID}" 2>&1)
        HEALTH_LOG_STATUS=$?
    fi
    REJECTED=$(grep -iE 'config is invalid|unrecognized key|invalid config|legacy config keys' <<< "${HEALTH_LOG}")
    if [[ -n "${HEALTHY}" && ${HEALTH_LOG_STATUS} -eq 0 && -z "${REJECTED}" ]]; then
        _pass "gateway_answers_healthz"
    else
        _fail "gateway_answers_healthz" "log read with exit ${HEALTH_LOG_STATUS}: $(stack_logs "${NAME_ID}" 30)"
    fi

    if docker exec "${NAME_ID}" test -w /home/node/.openclaw/openclaw.json; then
        _pass "fresh_volume_writable"
    else
        _fail "fresh_volume_writable" "the gateway cannot write its configuration on a fresh volume"
    fi

    # the configuration on the volume carries the placeholder and never the
    # token, and the running gateway still accepts the token it resolved from
    # its environment — and refuses any other
    STORED=$(docker exec "${NAME_ID}" cat /home/node/.openclaw/openclaw.json 2>&1)
    STORED_STATUS=$?
    if [[ ${STORED_STATUS} -eq 0 && "${STORED}" != *test-token* && "${STORED}" == *'${OPENCLAW_GATEWAY_TOKEN}'* ]]; then
        _pass "no_token_in_stored_config"
    elif [[ ${STORED_STATUS} -ne 0 ]]; then
        _fail "no_token_in_stored_config" "openclaw.json could not be read (exit ${STORED_STATUS}): $(tail -n 3 <<< "${STORED}")"
    else
        _fail "no_token_in_stored_config" "openclaw.json holds the token or lacks its placeholder"
    fi
    if docker exec "${NAME_ID}" node openclaw.mjs gateway call health --url ws://127.0.0.1:18789 --token test-token --json >/dev/null 2>&1 \
        && ! docker exec "${NAME_ID}" node openclaw.mjs gateway call health --url ws://127.0.0.1:18789 --token wrong-token --json >/dev/null 2>&1; then
        _pass "placeholder_token_resolved"
    else
        _fail "placeholder_token_resolved" "$(docker exec "${NAME_ID}" node openclaw.mjs gateway call health --url ws://127.0.0.1:18789 --token test-token --json 2>&1 | tail -n 10)"
    fi

    # the bind mode the gateway really listens with: lan answers on the
    # container's network address, loopback only on 127.0.0.1
    # reachable: <container> <address> — 0 when /healthz answers on that
    # address, 3 when it does not; any other status is a failed observation
    reachable() {
        [[ -n "$2" ]] || return 2
        docker exec "$1" node -e "fetch('http://$2:18789/healthz').then((r)=>process.exit(r.ok?0:3)).catch(()=>process.exit(3))" 2>/dev/null
    }
    address() { docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; }
    LAN_ID=""
    LOOPBACK_ID=""
    stack_container run -d "${STACK_LABELS[@]}" --name "${BIND_LAN}" --network "${NETWORK}" "${BASE_ENV[@]}" "${IMAGE}" && LAN_ID="${STACK_CONTAINER}"
    stack_container run -d "${STACK_LABELS[@]}" --name "${BIND_LOOPBACK}" --network "${NETWORK}" "${BASE_ENV[@]}" -e OPENCLAW_GATEWAY_BIND=loopback "${IMAGE}" && LOOPBACK_ID="${STACK_CONTAINER}"
    if [[ -n "${LAN_ID}" ]] && wait_healthy "${LAN_ID}" && reachable "${LAN_ID}" "$(address "${LAN_ID}")"; then
        _pass "gateway_binds_lan_by_default"
    else
        _fail "gateway_binds_lan_by_default" "$(stack_logs "${LAN_ID}")"
    fi
    LOOPBACK_REACHED=""
    if [[ -n "${LOOPBACK_ID}" ]] && wait_healthy "${LOOPBACK_ID}"; then
        reachable "${LOOPBACK_ID}" "$(address "${LOOPBACK_ID}")"
        LOOPBACK_REACHED=$?
    fi
    if [[ "${LOOPBACK_REACHED}" == 3 ]]; then
        _pass "gateway_bind_from_environment"
    else
        _fail "gateway_bind_from_environment" "OPENCLAW_GATEWAY_BIND=loopback: the probe on the network address ended with ${LOOPBACK_REACHED:-no start} (0 answers, 3 refused): $(stack_logs "${LOOPBACK_ID}")"
    fi

    # the sandbox SSH target OpenClaw reads from the rendered configuration
    # ssh_target: <env…> — the target after the entrypoint rendered the configuration
    ssh_target() {
        docker run --rm "${STACK_LABELS[@]}" --network none "${BASE_ENV[@]}" "$@" "${IMAGE}" node openclaw.mjs config get agents.defaults.sandbox.ssh.target 2>&1 | tail -n 1
    }
    TARGET=$(ssh_target)
    if [[ "${TARGET}" == *"somebody@openclaw-sandbox:22"* ]]; then
        _pass "sandbox_ssh_target_default"
    else
        _fail "sandbox_ssh_target_default" "${TARGET}"
    fi
    TARGET=$(ssh_target -e OPENCLAW_SANDBOX_SSH_HOST=sandbox.internal -e OPENCLAW_SANDBOX_SSH_USER=agent -e OPENCLAW_SANDBOX_SSH_PORT=2222)
    if [[ "${TARGET}" == *"agent@sandbox.internal:2222"* ]]; then
        _pass "sandbox_ssh_target_from_environment"
    else
        _fail "sandbox_ssh_target_from_environment" "${TARGET}"
    fi
    if ! docker run --rm "${STACK_LABELS[@]}" --network none "${BASE_ENV[@]}" -e "OPENCLAW_SANDBOX_SSH_HOST=-oProxyCommand=id" "${IMAGE}" node openclaw.mjs --version >/dev/null 2>&1; then
        _pass "invalid_sandbox_ssh_host_refused"
    else
        _fail "invalid_sandbox_ssh_host_refused" "the gateway started with an SSH host that is an ssh option"
    fi

    # credentials as Docker secret files: the gateway takes its token and the
    # scoped LiteLLM key from /run/secrets, without any of them in the
    # environment the container was started with or in the stored config
    mkdir -p "${SECRETS_DIR}/secrets"
    printf 'secret-file-gateway-token' > "${SECRETS_DIR}/secrets/openclaw_gateway_token"
    printf 'secret-file-litellm-key' > "${SECRETS_DIR}/secrets/litellm_api_key"
    # the credentials go only into the container this run created, by its id
    SECRETS_ID=""
    SECRET_STORED=""
    if stack_container create "${STACK_LABELS[@]}" --name "${SECRETS}" --network none \
        -e "OPENCLAW_SANDBOX_SSH_PRIVATE_KEY=-----BEGIN OPENSSH PRIVATE KEY-----\ntest\n-----END OPENSSH PRIVATE KEY-----" \
        -e LITELLM_BASE_URL=http://litellm:4000 \
        "${IMAGE}"; then
        SECRETS_ID="${STACK_CONTAINER}"
        if docker cp "${SECRETS_DIR}/secrets" "${SECRETS_ID}:/run/secrets" >/dev/null \
            && docker start "${SECRETS_ID}" >/dev/null && wait_healthy "${SECRETS_ID}"; then
            SECRET_STORED=$(docker exec "${SECRETS_ID}" cat /home/node/.openclaw/openclaw.json 2>&1) || SECRET_STORED=""
        fi
    fi
    if [[ -n "${SECRET_STORED}" && "${SECRET_STORED}" != *secret-file-* && "${SECRET_STORED}" == *'${LITELLM_API_KEY}'* ]] \
        && docker exec "${SECRETS_ID}" node openclaw.mjs gateway call health --url ws://127.0.0.1:18789 --token secret-file-gateway-token --json >/dev/null 2>&1; then
        _pass "credentials_from_docker_secrets"
    else
        _fail "credentials_from_docker_secrets" "$(stack_logs "${SECRETS_ID}")"
    fi

    # the device pairing of the MCP gateway, as generate-device-pairing.mjs
    # writes it: the gateway lists the device as paired, also after a restart,
    # and the restart does not import it again; the device id is the sha256 the
    # generator derives from the key, 64 hex digits, and a listing counts only
    # from a devices list that ended with 0
    PAIRING=$(node generate-device-pairing.mjs --stdout | sed -n 's/^OPENCLAW_DEVICE_PAIRING=//p' \
        | node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(0, "utf8")))')
    PAIRING_STATUS=$?
    DEVICE_ID=""
    DEVICE_ID_STATUS=1
    if [[ ${PAIRING_STATUS} -eq 0 ]]; then
        DEVICE_ID=$(node -e 'process.stdout.write(Object.keys(JSON.parse(process.argv[1]))[0])' "${PAIRING}") && DEVICE_ID_STATUS=0 || DEVICE_ID_STATUS=$?
    fi
    if [[ ${PAIRING_STATUS} -ne 0 || ${DEVICE_ID_STATUS} -ne 0 || ! "${DEVICE_ID}" =~ ^[0-9a-f]{64}$ ]]; then
        _fail "device_pairing_preseeded" "the pairing could not be generated (exit ${PAIRING_STATUS}) or names no device id of 64 hex digits (exit ${DEVICE_ID_STATUS}, «${DEVICE_ID}»)"
        _fail "device_pairing_kept_after_restart" "there is no generated pairing to keep"
    else
        PAIRED_ID=""
        DEVICES=""
        DEVICES_STATUS=1
        stack_container run -d "${STACK_LABELS[@]}" --name "${PAIRED}" --network none "${BASE_ENV[@]}" -e "OPENCLAW_DEVICE_PAIRING=${PAIRING}" "${IMAGE}" \
            && PAIRED_ID="${STACK_CONTAINER}" && wait_healthy "${PAIRED_ID}" \
            && { DEVICES=$(docker exec "${PAIRED_ID}" node openclaw.mjs devices list --json --url ws://127.0.0.1:18789 --token test-token 2>&1); DEVICES_STATUS=$?; }
        if [[ ${DEVICES_STATUS} -eq 0 && "${DEVICES}" == *"${DEVICE_ID}"* ]]; then
            _pass "device_pairing_preseeded"
        else
            _fail "device_pairing_preseeded" "device ${DEVICE_ID} not listed by a devices list that ended with ${DEVICES_STATUS}: $(echo "${DEVICES}" | tail -n 10) $(stack_logs "${PAIRED_ID}" 15)"
        fi
        DEVICES=""
        DEVICES_STATUS=1
        PAIRED_LOG=""
        if [[ -n "${PAIRED_ID}" ]] && docker restart "${PAIRED_ID}" >/dev/null; then
            wait_healthy "${PAIRED_ID}" \
                && { DEVICES=$(docker exec "${PAIRED_ID}" node openclaw.mjs devices list --json --url ws://127.0.0.1:18789 --token test-token 2>&1); DEVICES_STATUS=$?; }
            # the log is read whole before it is searched: under pipefail, a grep
            # that stops at its first hit fails the docker logs that still writes
            PAIRED_LOG=$(docker logs "${PAIRED_ID}" 2>&1) || PAIRED_LOG=""
        fi
        if [[ ${DEVICES_STATUS} -eq 0 && "${DEVICES}" == *"${DEVICE_ID}"* && "${PAIRED_LOG}" == *"state already migrated"* ]]; then
            _pass "device_pairing_kept_after_restart"
        else
            _fail "device_pairing_kept_after_restart" "devices list ended with ${DEVICES_STATUS}: $(echo "${DEVICES}" | tail -n 5) $(grep -A3 'Migrating OpenClaw State' <<<"${PAIRED_LOG}")"
        fi
    fi
fi

echo ""
echo "==> Gateway image contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
