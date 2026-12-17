"""Sign-in through Traefik with forward auth to an Authentik outpost in front of
the gateway in trusted-proxy mode.

The browser signs in through Authentik's login flow. Traefik forwards
X-authentik-username, X-authentik-groups and X-OpenClaw-Scopes, which a scope
mapping of the proxy provider fills with OpenClaw's default operator scopes
for every member of openclaw-users and adds operator.admin for the members of
openclaw-admins, and sends no such header for anybody else. oc-admin is in
both groups, oc-user and oc-guest in openclaw-users, oc-unmapped in
openclaw-unmapped, which may use the application, and oc-other in none, so
Authentik refuses oc-other the application. The gateway trusts Traefik and
both MCP gateways by their addresses, takes the user from
X-authentik-username, allows oc-admin, oc-user, oc-unmapped and the MCP
gateway's own user, requires X-OpenClaw-Scopes, and approves new
devices with every scope a group may get, which the cap of each request
narrows. A second gateway with the same settings and no allow list, as
production runs, gets the requests with the header X-E2E-Gateway: open."""
import json

import requests
from playwright.sync_api import expect

from conftest import (
    AT_AUTHENTIK, COMPOSER, GATEWAY_DIRECT, INVOKE, MCP_REFUSED, OPENCLAW, REDIRECTS,
    granted_scopes, mcp_call, mcp_text, paired_devices, result_text, sends_to_the_sign_in, sign_in_at_authentik,
)

ADMIN = "operator.admin"
FORGED = {
    "X-authentik-username": "oc-admin",
    "X-authentik-groups": "openclaw-admins",
    "X-OpenClaw-Scopes": "operator.admin",
    "X-Forwarded-For": "203.0.113.7",
}
# the header Traefik routes to the gateway without an allow list by
OPEN_GATEWAY = {"X-E2E-Gateway": "open"}
# a call of the HTTP API that needs operator.admin: the kill of a session that
# does not exist answers 404 to an administrator and 403 to everybody else
ADMIN_PATH = "/sessions/agent:main:forward-auth-e2e-missing/kill"
ADMIN_CALL = f"{OPENCLAW}{ADMIN_PATH}"


def test_the_control_ui_opens_without_a_token_prompt(control_ui):
    ui = control_ui("oc-user")
    ui.open()
    # a user without operator.admin gets the chat
    expect(ui.page.locator(COMPOSER)).to_be_visible(timeout=120_000)
    expect(ui.page.locator("#login-gate-credential")).to_have_count(0)


def test_the_browser_pairs_its_device_over_plain_http(control_ui):
    paired_before = paired_devices()
    ui = control_ui("oc-user")
    hello = ui.open()
    # plain http is no secure context
    assert ui.page.evaluate("window.isSecureContext") is False
    # a session without a device identity gets no scopes here, since the
    # gateway grants no identityScopes; the scopes come from the paired device
    assert hello["auth"]["scopes"], hello
    paired_after = paired_devices()
    assert len(paired_after) == len(paired_before) + 1, paired_after


def test_a_member_of_the_admin_group_gets_operator_admin(control_ui):
    hello = control_ui("oc-admin").open()
    assert ADMIN in hello["auth"]["scopes"], hello


def test_a_user_outside_the_admin_group_gets_no_operator_admin(control_ui):
    hello = control_ui("oc-user").open()
    scopes = hello["auth"]["scopes"]
    assert scopes and ADMIN not in scopes, hello
    assert "operator.write" in scopes, hello


def test_the_grant_of_an_automatically_approved_device_follows_the_groups(control_ui):
    # the grant automatic approval writes for a new device is narrowed by the
    # scope cap of the request that paired it: the plain user's device holds
    # no operator.admin, the administrator's device does
    for username, admin in (("oc-user", False), ("oc-admin", True)):
        before = paired_devices()
        control_ui(username).open()
        after = paired_devices()
        new = [device for device_id, device in after.items() if device_id not in before]
        assert len(new) == 1, f"{username}: {new}"
        scopes = granted_scopes(new[0])
        assert scopes, f"{username}: {new[0]}"
        # the operator token of the device, as the token summary lists it
        operator = [token for token in new[0]["tokens"] if token.get("role") == "operator"]
        assert len(operator) == 1, f"{username}: {new[0]}"
        assert (ADMIN in (operator[0].get("scopes") or [])) is admin, f"{username}: {new[0]}"
        assert (ADMIN in scopes) is admin, f"{username}: {new[0]}"


def test_the_device_token_of_a_browser_signed_in_through_traefik_stays_inside_the_scope_cap(control_ui):
    # OpenClaw 2026.12.10 issued no device token to a browser that signed in
    # through the trusted proxy. OpenClaw 2026.12.12 returns a personal device
    # credential (docs/gateway/protocol/auth.md of the image). The browser's
    # bearer must grant nothing the scope cap of the proxy does not: outside the
    # proxy, for another signed-in user, or for a user without a scope header.
    # The session kill, which needs operator.admin, takes no device token at
    # all: OpenClaw 2026.12.14 refuses a personal device token with 401 on every
    # HTTP route that does not allow device tokens, before it looks at the user
    # or the scopes (src/gateway/http-auth-utils.ts:649-659, reason
    # device_token_not_allowed; src/gateway/session-kill-http.ts:54 allows
    # none). The grant of the device is measured by the test before
    signed_in = {}
    for username in ("oc-user", "oc-admin"):
        ui = control_ui(username)
        hello = ui.open()
        auth = hello["auth"]
        assert auth.get("method") == "trusted-proxy", f"{username}: {auth}"
        # extra tokens are the bootstrap handoff of a setup code, never a browser's
        assert "deviceTokens" not in auth, f"{username}: {auth}"
        signed_in[username] = (ui, auth.get("deviceToken"))

    def bearer(token):
        return {"Authorization": f"Bearer {token}"}

    # a browser without a device token holds no bearer that could reach past
    # the scope cap; the checks below run for every token the gateway issued
    for username, (_, token) in signed_in.items():
        if token:
            # outside the trusted proxies the bearer alone signs nobody in,
            # also with the scope header of an administrator
            response = requests.post(f"{GATEWAY_DIRECT}{ADMIN_PATH}", json=INVOKE,
                                     headers={**bearer(token), "X-OpenClaw-Scopes": ADMIN}, timeout=60)
            assert response.status_code == 401, f"{username}: {response.status_code}: {response.text[:500]}"

    user_ui, user_token = signed_in["oc-user"]
    admin_ui, admin_token = signed_in["oc-admin"]
    if user_token:
        # oc-user's own bearer with the scope header of an administrator: Traefik
        # sets the header of the outpost, and the gateway refuses the bearer
        status, body = status_with_the_sign_in_of(user_ui, ADMIN_CALL, {**bearer(user_token), "X-OpenClaw-Scopes": ADMIN})
        assert status == 401, f"oc-user with its own bearer: {status}: {body}"
    if admin_token:
        # the administrator's bearer grants no administration in the session of
        # oc-user, of oc-unmapped, for whom the outpost sends no scope header,
        # of oc-guest at the gateway without an allow list, nor in the
        # administrator's own session
        unmapped = control_ui("oc-unmapped")
        unmapped.sign_in()
        guest = control_ui("oc-guest")
        guest.sign_in()
        for name, ui, headers in (("oc-user", user_ui, {}), ("oc-unmapped", unmapped, {}),
                                  ("oc-guest at the open gateway", guest, OPEN_GATEWAY), ("oc-admin", admin_ui, {})):
            status, body = status_with_the_sign_in_of(ui, ADMIN_CALL, {**bearer(admin_token), **headers})
            assert status == 401, f"{name} with the bearer of oc-admin: {status}: {body}"
    # the controls: without a bearer the same call passes the sign-in and
    # reaches the scope check, which refuses oc-user with 403 and lets oc-admin
    # through to the 404 of the session that does not exist; so the 401 above
    # is the refusal of the bearer
    for username, ui, expected in (("oc-user", user_ui, 403), ("oc-admin", admin_ui, 404)):
        status, body = status_with_the_sign_in_of(ui, ADMIN_CALL, {"X-OpenClaw-Scopes": ADMIN})
        assert status == expected, f"{username} without a bearer: {status}: {body}"


def test_a_user_outside_the_admin_group_cannot_forge_operator_admin(control_ui):
    # the path of a user with a scope mapping: the browser context sends the
    # scope header of an administrator with every request, and the session
    # keeps the scope cap of oc-user's groups. Whether the browser puts the
    # header on the websocket upgrade is up to the engine; the removal of a
    # forged header by Traefik is measured by the next test
    hello = control_ui("oc-user", {"X-OpenClaw-Scopes": ADMIN, "X-authentik-groups": "openclaw-admins"}).open()
    scopes = hello["auth"]["scopes"]
    assert scopes and ADMIN not in scopes, hello


def test_a_forged_scope_header_is_replaced_by_traefik(control_ui):
    # oc-user sends the scope header of an administrator on a call that needs
    # operator.admin; Traefik sets the header of the outpost's answer instead
    for username, expected in (("oc-user", 403), ("oc-admin", 404)):
        ui = control_ui(username)
        ui.sign_in()
        response = ui.context.request.post(ADMIN_CALL, headers={"X-OpenClaw-Scopes": ADMIN}, max_redirects=0)
        assert response.status == expected, f"{username}: {response.status}: {response.text()[:500]}"


def test_an_allowed_user_without_a_scope_header_is_refused_by_the_gateway(control_ui):
    # oc-unmapped is an allowed user for whom the outpost sends no scope
    # header, as for a provider without the scope mapping; the forged header of
    # the browser is removed by Traefik, and the gateway requires the header.
    # OpenClaw answers every such refusal with the same 401 body and no reason
    # (sendUnauthorized), so the allow list of the stack, which holds
    # oc-unmapped, leaves the missing header as the cause. The same holds for
    # the gateway without an allow list, as production runs it, which Traefik
    # sends the requests with OPEN_GATEWAY to
    for gateway in ({}, OPEN_GATEWAY):
        ui = control_ui("oc-unmapped")
        ui.sign_in()
        response = ui.context.request.post(f"{OPENCLAW}/tools/invoke", data=INVOKE, headers={"X-OpenClaw-Scopes": ADMIN, **gateway}, max_redirects=0)
        assert response.status == 401, f"{gateway}: {response.status}: {response.text()[:500]}"
        # the positive control: oc-user, whose groups the outpost sends, gets through
        ui = control_ui("oc-user")
        ui.sign_in()
        response = ui.context.request.post(f"{OPENCLAW}/tools/invoke", data=INVOKE, headers={"X-OpenClaw-Scopes": ADMIN, **gateway}, max_redirects=0)
        assert response.status == 200, f"{gateway}: {response.status}: {response.text()[:500]}"
    # the requests with OPEN_GATEWAY reached the gateway without an allow list:
    # oc-guest, whose groups the outpost sends and whom the allow list of the
    # other gateway leaves out, gets through there alone
    ui = control_ui("oc-guest")
    ui.sign_in()
    for gateway, expected in (({}, 401), (OPEN_GATEWAY, 200)):
        response = ui.context.request.post(f"{OPENCLAW}/tools/invoke", data=INVOKE, headers=gateway, max_redirects=0)
        assert response.status == expected, f"{gateway}: {response.status}: {response.text()[:500]}"


def test_a_user_outside_the_application_is_refused_by_authentik(control_ui):
    ui = control_ui("oc-other")
    sign_in_at_authentik(ui.page, "oc-other")
    # the access-denied stage of Authentik: an element of its own in earlier
    # releases, the heading «Permission denied» in 2026.11.0
    denied = ui.page.locator("ak-stage-access-denied").or_(ui.page.get_by_role("heading", name="Permission denied"))
    expect(denied.first).to_be_visible()
    expect(ui.page).to_have_url(AT_AUTHENTIK)
    # the outpost holds no sign-in for oc-other and sends it to the sign-in again
    response = ui.context.request.post(f"{OPENCLAW}/tools/invoke", data=INVOKE, max_redirects=0)
    assert response.status in REDIRECTS, f"{response.status}: {response.text()[:500]}"
    assert sends_to_the_sign_in(response.headers.get("location", "")), response.headers


def test_forged_headers_without_a_sign_in_are_sent_to_the_sign_in_by_the_outpost():
    # the wiring of the forward-auth middleware: without a sign-in no request
    # reaches the gateway, whatever headers it carries; the outpost answers with
    # a redirect to the start of the sign-in
    response = requests.post(f"{OPENCLAW}/tools/invoke", json=INVOKE, headers=FORGED, allow_redirects=False, timeout=60)
    assert response.status_code in REDIRECTS, f"{response.status_code}: {response.text[:500]}"
    assert sends_to_the_sign_in(response.headers.get("Location", "")), dict(response.headers)


def status_with_the_sign_in_of(ui, url, headers):
    """Status and body start of a POST with the outpost cookie of the browser.

    The status line decides the test. In the arm64 Firefox job of the 1.1.19
    pipeline, Playwright's request read the 401 status line and then raised
    «aborted» because the chunked body of the refusal broke off, so the body
    is read only for the message of a failed assertion."""
    cookies = {cookie["name"]: cookie["value"] for cookie in ui.context.cookies(OPENCLAW)}
    with requests.post(url, json=INVOKE, headers=headers, cookies=cookies,
                       allow_redirects=False, stream=True, timeout=60) as response:
        try:
            body = response.raw.read(500, decode_content=True).decode(errors="replace")
        except Exception as error:  # urllib3 raises ProtocolError for a broken chunk
            body = f"(body broke off: {error})"
        return response.status_code, body


def test_a_forged_user_header_through_traefik_is_replaced_by_the_signed_in_user(control_ui):
    # oc-guest signs in at Authentik and is no allowed user; the forged oc-admin would be
    ui = control_ui("oc-guest")
    ui.sign_in()
    status, body = status_with_the_sign_in_of(ui, f"{OPENCLAW}/tools/invoke", FORGED)
    assert status == 401, f"{status}: {body}"
    # the positive control: oc-user, an allowed user, gets through with the same headers
    ui = control_ui("oc-user")
    ui.sign_in()
    status, body = status_with_the_sign_in_of(ui, f"{OPENCLAW}/tools/invoke", FORGED)
    assert status == 200, f"{status}: {body}"


def test_headers_from_an_address_outside_the_trusted_proxies_are_refused():
    alone = {"X-authentik-username": "oc-admin", "X-OpenClaw-Scopes": "operator.admin"}
    response = requests.post(f"{GATEWAY_DIRECT}/tools/invoke", json=INVOKE, headers=alone, timeout=60)
    assert response.status_code == 401, f"{response.status_code}: {response.text[:500]}"
    response = requests.post(f"{GATEWAY_DIRECT}/tools/invoke", json=INVOKE, headers=FORGED, timeout=60)
    assert response.status_code == 403, f"{response.status_code}: {response.text[:500]}"
    assert response.json()["error"]["type"] == "proxy_attribution_required", response.text[:500]


def test_the_mcp_gateway_runs_openclaw_commands():
    # an HTTP call of the gateway API and a websocket RPC, both signed in as trusted proxy
    sessions = json.loads(mcp_text("openclaw_sessions_list"))
    assert isinstance(sessions, (dict, list)), sessions
    cron = json.loads(mcp_text("openclaw_cron_status"))
    assert "enabled" in cron, cron


def test_a_refusal_of_the_gateway_reaches_the_agent_as_the_error_of_its_command():
    # the second MCP gateway signs in as oc-refused, a user the gateway does
    # not allow: the gateway answers its call with 401, and the agent gets that
    # refusal as the error of the command
    result = mcp_call("openclaw_sessions_list", server=MCP_REFUSED)
    text = result_text(result)
    assert result.get("isError") is True, f"the refused call succeeded: {text[:500]}"
    assert "Gateway request failed (401" in text, text[:500]
