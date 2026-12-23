"""Sign-in at Authentik in front of the gateway in trusted-proxy mode.

The reverse proxy forwards the user Authentik signed in as X-Auth-Request-User;
the gateway trusts only the address of the proxy and allows only oc-user.
oc-other signs in at Authentik as well and is refused by the gateway."""
import socket
import uuid

import requests
from playwright.sync_api import Page, expect

from conftest import ALERT_TOKEN, ALERT_URL, COMPOSER, GATEWAY_DIRECT, GATEWAY_PASSWORD, OPENCLAW, in_transcript, sign_in

# an operator call of the HTTP API of the gateway, which answers 401 to a
# caller it does not authenticate
INVOKE = {"tool": "sessions_list", "args": {}}
FORGED = {
    "X-Auth-Request-User": "oc-user",
    "X-Auth-Request-Email": "oc-user@example.org",
    "X-Forwarded-For": "203.0.113.7",
    "X-Forwarded-Proto": "https",
    "X-Forwarded-Host": "openclaw",
}


def test_the_signed_in_user_reaches_the_chat_without_a_token(page: Page):
    sign_in(page, "oc-user")
    expect(page.locator(COMPOSER)).to_be_visible(timeout=120_000)
    expect(page.locator("#login-gate-credential")).to_have_count(0)


def test_the_gateway_api_takes_the_signed_in_user(page: Page):
    sign_in(page, "oc-user")
    response = page.request.post(f"{OPENCLAW}/tools/invoke", data=INVOKE)
    assert response.status == 200, f"{response.status}: {response.text()[:500]}"


def test_a_signed_in_user_outside_the_allowed_users_is_refused(page: Page):
    sign_in(page, "oc-other")
    expect(page.get_by_role("heading", name="Proxy sign-in failed", exact=True)).to_be_visible(timeout=120_000)
    expect(page.locator(COMPOSER)).to_have_count(0)
    response = page.request.post(f"{OPENCLAW}/tools/invoke", data=INVOKE)
    assert response.status == 401, f"{response.status}: {response.text()[:500]}"


def test_a_forged_user_header_through_the_proxy_is_replaced_by_the_signed_in_user(page: Page):
    sign_in(page, "oc-other")
    response = page.request.post(f"{OPENCLAW}/tools/invoke", data=INVOKE, headers=FORGED)
    assert response.status == 401, f"{response.status}: {response.text()[:500]}"


def test_a_forged_user_header_from_an_untrusted_address_is_refused():
    # the user header alone: no proxy identity
    alone = {"X-Auth-Request-User": "oc-user"}
    response = requests.post(f"{GATEWAY_DIRECT}/tools/invoke", json=INVOKE, headers=alone, timeout=60)
    assert response.status_code == 401, f"{response.status_code}: {response.text[:500]}"
    # with forwarded client headers, which only a trusted proxy may send
    response = requests.post(f"{GATEWAY_DIRECT}/tools/invoke", json=INVOKE, headers=FORGED, timeout=60)
    assert response.status_code == 403, f"{response.status_code}: {response.text[:500]}"
    assert response.json()["error"]["type"] == "proxy_attribution_required", response.text[:500]


def test_the_gateway_password_is_refused_from_an_untrusted_address():
    headers = {"authorization": f"Bearer {GATEWAY_PASSWORD}"}
    response = requests.post(f"{GATEWAY_DIRECT}/tools/invoke", json=INVOKE, headers=headers, timeout=60)
    assert response.status_code == 401, f"{response.status_code}: {response.text[:500]}"


def test_no_gateway_websocket_opens_below_the_path_without_sign_in():
    # an upgrade with a forged loopback client address, where the proxy
    # forwards without a sign-in, reaches the relay of the alert route, which
    # answers every address but the alert route with 404; tests/oidc.sh proves
    # the same handshake opens the websocket of the gateway on its loopback
    # address
    request = (
        "GET /monitoring/socket HTTP/1.1\r\n"
        "Host: openclaw\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        "Sec-WebSocket-Version: 13\r\n"
        "X-Forwarded-For: 127.0.0.1\r\n"
        f"Authorization: Bearer {GATEWAY_PASSWORD}\r\n"
        "\r\n"
    )
    with socket.create_connection(("openclaw", 8080), timeout=60) as connection:
        connection.sendall(request.encode())
        status_line = connection.recv(4096).split(b"\r\n", 1)[0].decode()
    assert status_line.startswith("HTTP/1.1 404 "), status_line


def test_an_alert_through_the_path_without_sign_in_reaches_the_chat(page: Page):
    sign_in(page, "oc-user")
    expect(page.locator(COMPOSER)).to_be_visible(timeout=120_000)
    text = f"Alert of the OIDC stack {uuid.uuid4()}"
    response = requests.post(ALERT_URL, json={"text": text}, headers={"authorization": f"Bearer {ALERT_TOKEN}"}, timeout=60)
    assert response.status_code == 200, f"{response.status_code}: {response.text[:500]}"
    expect(in_transcript(page, text)).to_be_visible(timeout=60_000)


def test_an_alert_without_its_token_is_refused_on_the_path_without_sign_in():
    response = requests.post(ALERT_URL, json={"text": "no token"}, timeout=60)
    assert response.status_code == 401, f"{response.status_code}: {response.text[:500]}"
