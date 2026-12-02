"""Shared settings of the browser suite of tests/subscription.sh: addresses,
tokens, readiness of the services, and the login to the Control UI.

The suite runs in the network namespace of the gateway: 127.0.0.1:18789 is the
gateway as an operator on its host opens it, a secure context in which the
Control UI loads the native page of a plugin and pairs the browser without an
approval. The alert route is called through its relay, as Grafana and
Alertmanager call it."""
import os
import time

import pytest
import requests
from playwright.sync_api import Page, expect, sync_playwright

GATEWAY_URL = os.environ.get("GATEWAY_URL", "http://127.0.0.1:18789").rstrip("/")
ALERT_URL = os.environ.get("ALERT_URL", "http://openclaw-alert-relay:8080/alerts")
HOOKS_URL = os.environ.get("HOOKS_URL", "http://openclaw-gateway:18789/hooks").rstrip("/")
ALERTMANAGER_URL = os.environ.get("ALERTMANAGER_URL", "http://alertmanager:9093").rstrip("/")
GRAFANA_URL = os.environ.get("GRAFANA_URL", "http://grafana:3000").rstrip("/")
LOGIN_URL = os.environ.get("LOGIN_URL", "https://litellm.example.org/mysubs")
GATEWAY_TOKEN = os.environ["OPENCLAW_E2E_GATEWAY_TOKEN"]
ALERT_TOKEN = os.environ["OPENCLAW_E2E_ALERT_TOKEN"]
HOOKS_TOKEN = os.environ["OPENCLAW_E2E_HOOKS_TOKEN"]
GRAFANA_AUTH = ("admin", os.environ["OPENCLAW_E2E_GRAFANA_PASSWORD"])
NOTICE = "You may need to sign in to its provider account again: " + LOGIN_URL
# an agent turn reaches LiteLLM, which asks the simulated OpenAI once
# (num_retries 0); a loaded machine answers within a minute
CHAT_TIMEOUT_MS = 120_000
COMPOSER = ".agent-chat__composer-combobox textarea"


def wait_for(url, ok, timeout=300, **request):
    """until GET url answers so that ok(response) holds; services announce no
    readiness event, so the address is asked again every two seconds"""
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        try:
            response = requests.get(url, timeout=5, **request)
            if ok(response):
                return
            last = f"status {response.status_code}: {response.text[:200]}"
        except requests.RequestException as error:
            last = error
        time.sleep(2)
    raise TimeoutError(f"{url} was not ready within {timeout}s: {last}")


@pytest.hookimpl(trylast=True)
def pytest_collection_modifyitems(items):
    """the tests of test_hooks.py last, after pytest grouped the others by
    engine: a wake starts a turn of the main session, whose failing model posts
    a notice into the chat where the browser tests count notices"""
    items.sort(key=lambda item: item.module.__name__ == "test_hooks")


@pytest.fixture(scope="session", autouse=True)
def services_ready():
    wait_for(GATEWAY_URL + "/healthz", lambda response: response.ok)
    wait_for(ALERTMANAGER_URL + "/-/ready", lambda response: response.ok)
    wait_for(GRAFANA_URL + "/api/health", lambda response: response.ok and response.json().get("database") == "ok")


# every test that opens a page runs once in each engine: a layout can differ
# between them
ENGINES = ["chromium", "firefox"]


@pytest.fixture(scope="session")
def playwright_driver():
    with sync_playwright() as driver:
        yield driver


@pytest.fixture(scope="session", params=ENGINES)
def browser(request, playwright_driver):
    engine = getattr(playwright_driver, request.param).launch()
    yield engine
    engine.close()


@pytest.fixture
def context(browser):
    fresh = browser.new_context()
    yield fresh
    fresh.close()


@pytest.fixture
def page(context):
    return context.new_page()


def gate_state(page: Page):
    """the address, the text of the login gate and the number of characters in
    its secret field, for the report of a failing test"""
    try:
        card = page.locator(".login-gate__card").first.inner_text(timeout=5_000)
        held = len(page.locator("#login-gate-credential").input_value(timeout=5_000))
    except Exception as error:  # the report must not hide the original failure
        return f"page {page.url}; the login gate could not be read: {error}"
    return f"page {page.url}; secret field holds {held} characters; card: {card[-1500:]!r}"


def open_control_ui(page: Page):
    """the Control UI at its root; where the login gate asks for the gateway
    token, the token goes into its secret field and «Connect» sends it, as an
    operator does; a tab that already holds the token connects by itself. An
    Enter right after fill() would be lost in Firefox, see test_failed_model.py"""
    page.goto(GATEWAY_URL + "/")
    asks = page.get_by_role("heading", name="This Gateway expects its token", exact=True)
    composer = page.locator(COMPOSER)
    card = page.locator(".login-gate__card")
    try:
        expect(asks.or_(composer).first).to_be_visible(timeout=60_000)
    except AssertionError as error:
        raise AssertionError(f"neither the token request nor the chat: {error}; {gate_state(page)}") from error
    # the request for the token stays until the operator answers it
    if asks.is_visible():
        secret = page.locator("#login-gate-credential")
        secret.fill(GATEWAY_TOKEN)
        expect(secret).to_have_value(GATEWAY_TOKEN)
        card.get_by_role("button", name="Connect", exact=True).click()
    try:
        expect(card).to_have_count(0, timeout=60_000)
    except AssertionError as error:
        raise AssertionError(f"the login gate stays open: {error}; {gate_state(page)}") from error


@pytest.fixture
def control_ui(page: Page):
    open_control_ui(page)
    return page


@pytest.fixture
def main_chat(control_ui: Page):
    """the chat of the main session agent:main:main, where the Control UI opens"""
    expect(control_ui.locator(COMPOSER)).to_be_visible(timeout=60_000)
    return control_ui


# neither the hidden live region for screen readers, where the Control UI
# repeats a new note inside the chat, nor anything in it; the region carries
# the class `chat-transcript-announcement` (with `sr-only`). Selecting by
# `aria-live` takes the whole chat: its log carries `aria-live` itself
LIVE_REGION_CLASS = "chat-transcript-announcement"
OUTSIDE_LIVE_REGION = f":not(.{LIVE_REGION_CLASS}):not(.{LIVE_REGION_CLASS} *)"
# the same for an XPath step
OUTSIDE_LIVE_REGION_XPATH = f"[not(ancestor-or-self::*[contains(concat(' ', normalize-space(@class), ' '), ' {LIVE_REGION_CLASS} ')])]"


def transcript(page: Page):
    """the chat as it is drawn: the region «Chat», without its live region"""
    return page.get_by_role("region", name="Chat")


def in_transcript(page: Page, text):
    """the drawn text in the chat; a copy in the live region or outside the
    chat, such as a preview in the session list, is left out"""
    return transcript(page).get_by_text(text).and_(page.locator(OUTSIDE_LIVE_REGION))


def chat_state(page: Page):
    """what the page shows when a wait in the chat ends: the address, and the
    end of the drawn chat, for the report of the failing test"""
    try:
        drawn = transcript(page).first.inner_text(timeout=5_000)
    except Exception as error:  # the report must not hide the original failure
        drawn = f"(the region Chat could not be read: {error})"
    return f"page {page.url}; end of the drawn chat: {drawn[-1500:]!r}"


# the frames of the README, which tests/subscription.sh copies out of this
# container after a green suite; Chromium alone takes them
FRAMES_DIR = "/tmp/screenshots"
FRAME_VIEWPORTS = {"desktop": (1280, 800), "phone": (400, 800)}


def take_frames(page: Page, name, shown):
    """the frames openclaw-<name>-desktop.png and openclaw-<name>-phone.png of
    the page, each once the element shown is visible in that viewport, the
    fonts are loaded and the layout of the new width is drawn"""
    if page.context.browser.browser_type.name != "chromium":
        return
    os.makedirs(FRAMES_DIR, exist_ok=True)
    for label, (width, height) in FRAME_VIEWPORTS.items():
        page.set_viewport_size({"width": width, "height": height})
        expect(shown).to_be_visible(timeout=60_000)
        shown.scroll_into_view_if_needed()
        page.evaluate("() => document.fonts.ready.then(() => true)")
        page.evaluate("() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(() => done(true))))")
        page.screenshot(path=f"{FRAMES_DIR}/openclaw-{name}-{label}.png")


def post_alert(body, token=ALERT_TOKEN, **request):
    headers = {"authorization": f"Bearer {token}"} if token is not None else {}
    return requests.post(ALERT_URL, json=body, headers=headers, timeout=60, **request)
