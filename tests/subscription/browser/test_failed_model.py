"""The login link in the chat when a subscription model fails: the operator
writes in the Control UI chat, the primary model litellm/mysubs/gpt-test fails
at LiteLLM because the simulated OpenAI refuses the request, and the chat shows
the notice of the plugin litellm-subscription once after that message, with
the login link. The same without the prefix, for the expired login and for a
run outside the browser, is measured in tests/subscription.sh."""
import uuid

from playwright.sync_api import Page, expect

from conftest import (CHAT_TIMEOUT_MS, COMPOSER, LOGIN_URL, NOTICE, OUTSIDE_LIVE_REGION, chat_state, in_transcript,
                      open_control_ui, take_frames, transcript)

NOTICE_TEXT = "The model mysubs/gpt-test failed. " + NOTICE


def notices_after(page: Page, message):
    """The notices the drawn chat shows after the message. The chat holds the
    notices of the earlier runs, so only the position after this run's own
    message counts; the live region, which repeats the newest note, and
    everything outside the chat are left out."""
    sent = in_transcript(page, message)
    try:
        expect(sent).to_have_count(1, timeout=CHAT_TIMEOUT_MS)
    except AssertionError as error:
        raise AssertionError(f"the sent message {message!r} in the chat: {error}; {chat_state(page)}") from error
    return sent.locator(
        f'xpath=following::*[contains(., "{NOTICE_TEXT}")][not(.//*[contains(., "{NOTICE_TEXT}")])]'
    ).and_(page.locator(OUTSIDE_LIVE_REGION)).and_(transcript(page).locator("*"))


def expect_one_notice_after(page: Page, message):
    notices = notices_after(page, message)
    try:
        expect(notices).to_have_count(1, timeout=CHAT_TIMEOUT_MS)
    except AssertionError as error:
        raise AssertionError(f"one notice after {message!r}: {error}; {chat_state(page)}") from error
    expect(notices.locator(f'a[href="{LOGIN_URL}"]')).to_have_count(1)


def test_a_failed_subscription_model_shows_the_login_link_once(main_chat: Page):
    message = f"Hello from the subscription test e2e-{uuid.uuid4().hex[:8]}"
    composer = main_chat.locator(COMPOSER)
    # typed key by key, as an operator types: fill() in Firefox commits the text
    # as an IME composition, and the Control UI ignores an Enter that follows a
    # composition within 100 ms
    composer.press_sequentially(message)
    expect(composer).to_have_value(message)
    composer.press("Enter")
    expect_one_notice_after(main_chat, message)
    # the transcript holds the notice once for the one run
    open_control_ui(main_chat)
    expect(main_chat.locator(COMPOSER)).to_be_visible(timeout=60_000)
    expect_one_notice_after(main_chat, message)
    # the notice as the README shows it, once it stands exactly once after the message
    take_frames(main_chat, "failed-subscription-notice", notices_after(main_chat, message))
