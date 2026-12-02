"""The Control UI tab "Subscription login" of the plugin litellm-subscription:
it stands in the Pages menu of the sidebar, its page shows the link of
LITELLM_SUBSCRIPTION_LOGIN_URL, and the link opens that address in a new tab."""
from urllib.parse import parse_qs, urlparse

from playwright.sync_api import Page, expect

from conftest import LOGIN_URL, take_frames

PAGE = "section.litellm-subscription-login"
# the binding inventory of the page, top to bottom: element and text
INVENTORY = [
    ("h1", "Subscription login"),
    ("p", "LiteLLM subscription models use a provider account. "
          "If a model fails because that sign-in has expired, use the link below to sign in again."),
    ("p", "Sign in at LiteLLM"),
    ("p", LOGIN_URL),
]


def open_tab(page: Page):
    """the entry of the tab in the Pages menu, which the button «Pages» of the
    sidebar opens"""
    sidebar = page.locator("openclaw-app-sidebar:visible")
    pages_button = sidebar.get_by_role("button", name="Pages", exact=True)
    expect(pages_button).to_be_visible(timeout=60_000)
    if pages_button.get_attribute("aria-expanded") != "true":
        pages_button.click()
    sidebar.locator(".sidebar-pages-menu").get_by_role("link", name="Subscription login", exact=True).click()
    expect(page.locator(PAGE + " a")).to_be_visible(timeout=60_000)


def test_the_tab_stands_in_the_sidebar_and_opens_its_page(control_ui: Page):
    open_tab(control_ui)
    # a tab without a slug lives at /plugin?plugin=<plugin>&id=<tab>
    url = urlparse(control_ui.url)
    query = parse_qs(url.query)
    assert url.path == "/plugin" and query.get("plugin") == ["litellm-subscription"] and query.get("id") == ["login"], control_ui.url


def test_the_page_shows_every_element_in_its_order(control_ui: Page):
    open_tab(control_ui)
    found = control_ui.locator(PAGE + " > *").evaluate_all(
        "nodes => nodes.map(node => [node.tagName.toLowerCase(), node.textContent.trim()])")
    assert [tuple(item) for item in found] == INVENTORY
    # the page as the README shows it, once its inventory is established
    take_frames(control_ui, "subscription-login", control_ui.locator(PAGE + " a"))


def test_the_link_names_the_login_url_and_opens_a_new_tab(control_ui: Page):
    # the login page of LiteLLM lies outside the stack, which has no internet:
    # the browser gets a page of the test in its place
    control_ui.context.route(LOGIN_URL + "**", lambda route: route.fulfill(
        status=200, content_type="text/html", body="<title>LiteLLM login</title><p>LiteLLM login page of the test</p>"))
    open_tab(control_ui)
    link = control_ui.locator(PAGE + " a")
    expect(link).to_have_attribute("href", LOGIN_URL)
    expect(link).to_have_attribute("target", "_blank")
    expect(link).to_have_attribute("rel", "noopener noreferrer")
    with control_ui.expect_popup() as opened:
        link.click()
    popup = opened.value
    popup.wait_for_load_state()
    assert popup.url == LOGIN_URL
    expect(popup.get_by_text("LiteLLM login page of the test")).to_be_visible()
    # the Control UI stays where it was
    expect(control_ui.locator(PAGE)).to_be_visible()
