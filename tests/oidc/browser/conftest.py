"""Shared settings of the suite of tests/oidc.sh: addresses, readiness of the
services, and the sign-in at Authentik.

The browser reaches the reverse proxy as http://openclaw:8080 and Authentik as
http://authentik:9000 over the network front; over the network direct it
reaches the gateway without the proxy, as a caller the gateway does not
trust."""
import os
import re
import time

import pytest
import requests
from playwright.sync_api import Page, expect, sync_playwright

OPENCLAW = "http://openclaw:8080"
AUTHENTIK = "http://authentik:9000"
ISSUER = f"{AUTHENTIK}/application/o/openclaw/"
GATEWAY_DIRECT = "http://openclaw-gateway:18789"
ALERT_URL = f"{OPENCLAW}/monitoring/alerts"
USER_PASSWORD = os.environ["OPENCLAW_E2E_USER_PASSWORD"]
ALERT_TOKEN = os.environ["OPENCLAW_E2E_ALERT_TOKEN"]
# the gateway password as the gateway holds it, which tests/oidc.sh proves
# on the gateway's loopback address
GATEWAY_PASSWORD = os.environ["OPENCLAW_E2E_GATEWAY_PASSWORD_HELD"]
COMPOSER = ".agent-chat__composer-combobox textarea"
# Authentik migrates its database at the first start and the worker applies
# the blueprint after it; the oauth2-proxy starts once the provider exists
STARTUP_BOUND = 900


def wait_for(url, ok, deadline):
    """until GET url answers so that ok(response) holds; the services announce
    no readiness event, so the address is asked again every two seconds"""
    last = None
    while time.time() < deadline:
        try:
            response = requests.get(url, timeout=10, allow_redirects=False)
            if ok(response):
                return
            last = f"status {response.status_code}"
        except requests.RequestException as error:
            last = error
        time.sleep(2)
    raise TimeoutError(f"{url} was not ready within {STARTUP_BOUND}s: {last}")


@pytest.fixture(scope="session", autouse=True)
def stack_ready():
    deadline = time.time() + STARTUP_BOUND
    wait_for(f"{ISSUER}.well-known/openid-configuration", lambda response: response.status_code == 200, deadline)
    wait_for("http://oauth2-proxy:4180/ping", lambda response: response.status_code == 200, deadline)
    wait_for(f"{GATEWAY_DIRECT}/healthz", lambda response: response.ok, deadline)
    wait_for(f"{OPENCLAW}/", lambda response: response.status_code == 302, deadline)


# every test that opens a page runs once in each engine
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
def page(browser):
    context = browser.new_context()
    fresh = context.new_page()
    # an Authentik page renders its flow with several API calls
    fresh.set_default_timeout(60_000)
    yield fresh
    context.close()


AT_AUTHENTIK = re.compile("^" + re.escape(AUTHENTIK) + "/")
BACK_AT_OPENCLAW = re.compile("^" + re.escape(OPENCLAW) + "/(?!oauth2/)")


def sign_in(page: Page, username: str):
    """open the Control UI, sign in at Authentik as username and wait until the
    browser is back at the Control UI"""
    page.goto(f"{OPENCLAW}/")
    expect(page).to_have_url(AT_AUTHENTIK)
    uid = page.locator('input[name="uidField"]')
    uid.fill(username)
    uid.press("Enter")
    password = page.locator('ak-stage-password input[type="password"]')
    password.fill(USER_PASSWORD)
    password.press("Enter")
    page.wait_for_url(BACK_AT_OPENCLAW)


# the hidden live region for screen readers repeats a new note inside the chat;
# the drawn chat is the region «Chat» without it
LIVE_REGION_CLASS = "chat-transcript-announcement"
OUTSIDE_LIVE_REGION = f":not(.{LIVE_REGION_CLASS}):not(.{LIVE_REGION_CLASS} *)"


def in_transcript(page: Page, text):
    return page.get_by_role("region", name="Chat").get_by_text(text).and_(page.locator(OUTSIDE_LIVE_REGION))
