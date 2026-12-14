"""Shared settings of the suite of tests/forward-auth.sh: addresses, readiness
of the services, the sign-in through Authentik, the Control UI behind Traefik,
and the MCP clients.

The browser reaches Traefik as http://openclaw:8080 and Authentik as
http://authentik:9000 over the network front, and signs in through the login
flow of Authentik, to which the Authentik outpost behind Traefik sends it; over
the network direct it reaches the gateway without a proxy, as a caller the
gateway does not trust; over the network mcp-client it is the MCP client of
both MCP gateways."""
import json
import os
import re
import time
from urllib.parse import parse_qs, urlsplit

import pytest
import requests
from playwright.sync_api import Error as PlaywrightError, Page, expect, sync_playwright

OPENCLAW = "http://openclaw:8080"
AUTHENTIK = "http://authentik:9000"
GATEWAY_DIRECT = "http://openclaw-gateway:18789"
MCP = "http://openclaw-mcp-gateway:4000/"
MCP_REFUSED = "http://openclaw-mcp-gateway-refused:4000/"
USER_PASSWORD = os.environ["OPENCLAW_E2E_USER_PASSWORD"]
COMPOSER = ".agent-chat__composer-combobox textarea"
# an operator call of the HTTP API of the gateway
INVOKE = {"tool": "sessions_list", "args": {}}
# where Traefik sends a browser without a sign-in, with one of the redirect
# statuses: the start address of the outpost, or, from Authentik 2026.11 on,
# the authorization endpoint of Authentik with the callback of the outpost
SIGN_IN_START = f"{OPENCLAW}/outpost.goauthentik.io/start"
AUTHORIZE = f"{AUTHENTIK}/application/o/authorize/"
OUTPOST_CALLBACK = f"{OPENCLAW}/outpost.goauthentik.io/callback"
REDIRECTS = (302, 307)


def sends_to_the_sign_in(location):
    """whether a redirect to location starts the sign-in of the outpost"""
    if location.startswith(SIGN_IN_START):
        return True
    if not location.startswith(AUTHORIZE):
        return False
    callbacks = parse_qs(urlsplit(location).query).get("redirect_uri", [])
    return len(callbacks) == 1 and callbacks[0].startswith(OUTPOST_CALLBACK)


# Authentik migrates its database at the first start, the outpost loads its
# provider after it, the gateway imports the device pairing of the MCP gateway
# before it starts, and its plugin runtime answers 503 for minutes after
# /healthz turned healthy
STARTUP_BOUND = 900
# the bound for the hello of the Control UI after the sign-in, on a loaded machine
HELLO_BOUND_MS = 120_000


def wait_for(name, probe, deadline):
    """until probe() returns True; the services announce no readiness event,
    so the probe runs again every two seconds"""
    last = None
    while time.time() < deadline:
        try:
            outcome = probe()
            if outcome is True:
                return
            last = outcome
        except requests.RequestException as error:
            last = error
        time.sleep(2)
    raise TimeoutError(f"{name} was not ready within {STARTUP_BOUND}s: {last}")


def outpost_sends_to_the_sign_in():
    response = requests.get(f"{OPENCLAW}/", allow_redirects=False, timeout=30)
    location = response.headers.get("Location", "")
    return True if response.status_code in REDIRECTS and sends_to_the_sign_in(location) else f"status {response.status_code}, Location {location}"


def mcp_sessions_answer():
    result = mcp_call("openclaw_sessions_list")
    return True if result.get("isError") is not True else f"{result.get('content')}"


@pytest.fixture(scope="session", autouse=True)
def stack_ready():
    deadline = time.time() + STARTUP_BOUND
    wait_for("Authentik", lambda: requests.get(f"{AUTHENTIK}/-/health/ready/", timeout=10).ok or "not ready", deadline)
    wait_for("the gateway", lambda: requests.get(f"{GATEWAY_DIRECT}/healthz", timeout=10).ok or "not healthy", deadline)
    wait_for("the outpost behind Traefik", outpost_sends_to_the_sign_in, deadline)
    wait_for("the MCP gateway", lambda: requests.get(f"{MCP}healthz", timeout=10).json().get("status") == "ready" or "waiting", deadline)
    wait_for("the MCP gateway with a refused user", lambda: requests.get(f"{MCP_REFUSED}healthz", timeout=10).json().get("status") == "ready" or "waiting", deadline)
    # the HTTP API of the gateway answers once its plugin runtime is ready
    wait_for("the HTTP API of the gateway", mcp_sessions_answer, deadline)


# every test that opens a page runs once in each engine tests/forward-auth.sh
# names, both or one of them for a range of the pipeline
ENGINES = os.environ["OPENCLAW_E2E_ENGINES"].split(",")


@pytest.fixture(scope="session")
def playwright_driver():
    with sync_playwright() as driver:
        yield driver


@pytest.fixture(scope="session", params=ENGINES)
def browser(request, playwright_driver):
    engine = getattr(playwright_driver, request.param).launch()
    yield engine
    engine.close()


AT_AUTHENTIK = re.compile("^" + re.escape(AUTHENTIK) + "/")
BACK_AT_OPENCLAW = re.compile("^" + re.escape(OPENCLAW) + "/(?!outpost\\.goauthentik\\.io/)")


def sign_in_at_authentik(page: Page, username: str):
    """open the Control UI, which the outpost sends to Authentik, and sign in
    there as username through the identification and the password stage"""
    page.goto(f"{OPENCLAW}/")
    expect(page).to_have_url(AT_AUTHENTIK)
    uid = page.locator('input[name="uidField"]')
    uid.fill(username)
    uid.press("Enter")
    password = page.locator('ak-stage-password input[type="password"]')
    password.fill(USER_PASSWORD)
    password.press("Enter")


def hello_payload(frame):
    """the payload of a hello-ok frame of the gateway, or None"""
    try:
        message = json.loads(frame)
    except (TypeError, ValueError):
        return None
    if not isinstance(message, dict):
        return None
    payload = message.get("payload")
    if message.get("type") == "res" and message.get("ok") is True and isinstance(payload, dict) and payload.get("type") == "hello-ok":
        return payload
    return None


class ControlUi:
    """a browser context of one user, which records the frames the gateway
    sends on the websockets of the Control UI; headers are further headers the
    browser sends with every request"""

    def __init__(self, browser, username, headers=None):
        self.username = username
        options = {"extra_http_headers": headers} if headers else {}
        self.context = browser.new_context(**options)
        self.page: Page = self.context.new_page()
        # an Authentik page renders its flow with several API calls
        self.page.set_default_timeout(60_000)
        self.frames = []
        self.sockets = []
        self.page.on("websocket", self.record)

    def record(self, socket):
        self.sockets.append(socket)
        # Playwright stores its wrapper as an attribute of the handler, which a
        # built-in method such as list.append cannot take
        socket.on("framereceived", self.record_frame)

    def record_frame(self, frame):
        self.frames.append(frame)

    def sign_in(self):
        """sign in through Authentik and wait until the browser is back at the
        Control UI"""
        sign_in_at_authentik(self.page, self.username)
        self.page.wait_for_url(BACK_AT_OPENCLAW)

    def open(self):
        """sign in and return the payload of the hello-ok the gateway sent. The
        page it shows depends on the scopes: OpenClaw 2026.12.10 sends an
        administrator of a gateway without a model to Settings › Models instead
        of the chat, so the hello is awaited, never the chat"""
        self.sign_in()
        deadline = time.monotonic() + HELLO_BOUND_MS / 1000
        while self.hello() is None:
            remaining = (deadline - time.monotonic()) * 1000
            assert remaining > 0, f"no hello-ok within {HELLO_BOUND_MS}ms; websockets: {len(self.sockets)}; frames: {self.frames[:5]}"
            open_sockets = [socket for socket in self.sockets if not socket.is_closed()]
            try:
                if open_sockets:
                    # record_frame has stored the frame when this wait returns
                    open_sockets[-1].wait_for_event("framereceived", timeout=remaining)
                else:
                    self.page.wait_for_event("websocket", timeout=remaining)
            except PlaywrightError:
                # the socket closed or the bound passed; the loop reads both
                pass
        return self.hello()

    def hello(self):
        for frame in reversed(self.frames):
            payload = hello_payload(frame)
            if payload is not None:
                return payload
        return None

    def close(self):
        self.context.close()


@pytest.fixture
def control_ui(browser):
    opened = []

    def signed_in_as(username, headers=None):
        ui = ControlUi(browser, username, headers)
        opened.append(ui)
        return ui

    yield signed_in_as
    for ui in opened:
        ui.close()


def mcp_call(tool, arguments=None, server=MCP):
    """one tools/call at an MCP gateway; returns the result object"""
    body = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tool, "arguments": arguments or {}}}
    response = requests.post(server, json=body, headers={"Accept": "application/json, text/event-stream"}, timeout=180)
    assert response.status_code == 200, f"{tool}: status {response.status_code}: {response.text[:500]}"
    messages = []
    if response.headers.get("content-type", "").startswith("text/event-stream"):
        for line in response.text.splitlines():
            if line.startswith("data:"):
                messages.append(json.loads(line[len("data:"):].strip()))
    else:
        messages.append(response.json())
    answer = next((message for message in messages if message.get("id") == 1), None)
    assert answer is not None and "result" in answer, f"{tool}: {response.text[:500]}"
    return answer["result"]


def result_text(result):
    return "".join(part.get("text", "") for part in result.get("content", []) if part.get("type") == "text")


def mcp_text(tool, arguments=None):
    """the text of a successful tools/call"""
    result = mcp_call(tool, arguments)
    text = result_text(result)
    assert result.get("isError") is not True, f"{tool} failed: {text[:500]}"
    return text


def paired_devices():
    """the paired devices of the gateway by their id, from the MCP tool openclaw_devices_list"""
    return {device["deviceId"]: device for device in json.loads(mcp_text("openclaw_devices_list")).get("paired", [])}


def granted_scopes(device):
    """every scope the grant of a paired device holds: its approved scopes,
    which OpenClaw lists as `scopes`, and those of its device tokens, which it
    lists in the summary `tokens` with role and scopes; MCP gateway 1.1.10 and
    older replaced that summary with one string"""
    tokens = device.get("tokens") or []
    assert isinstance(tokens, list) and all(isinstance(token, dict) for token in tokens), \
        f"the MCP gateway hides the token summary of the device, it needs 1.1.11 or later: {device}"
    scopes = set(device.get("scopes") or [])
    for token in tokens:
        scopes.update(token.get("scopes") or [])
    return scopes
