"""The route /alerts of the plugin litellm-subscription: it takes an alert
only with the token OPENCLAW_ALERT_TOKEN, and puts it into the chat of the main
session without an agent run; Alertmanager and Grafana reach it over their
network with the token of their configuration."""
import uuid
from datetime import datetime, timedelta, timezone

import requests
from playwright.sync_api import Page, expect

from conftest import (ALERT_TOKEN, ALERT_URL, ALERTMANAGER_URL, CHAT_TIMEOUT_MS, GRAFANA_AUTH, GRAFANA_URL, LOGIN_URL,
                      OUTSIDE_LIVE_REGION_XPATH, chat_state, in_transcript, post_alert, transcript)


def unique(name):
    """the name with a mark of its own, e2e- and eight hexadecimal digits"""
    return f"{name}-e2e-{uuid.uuid4().hex[:8]}"


def test_an_alert_without_a_token_is_refused():
    response = post_alert({"text": "no token"}, token=None)
    assert response.status_code == 401, response.text
    assert response.headers["www-authenticate"].startswith("Bearer")
    assert response.json()["ok"] is False


def test_an_alert_with_a_wrong_token_is_refused():
    for token in ("wrong-token", ALERT_TOKEN + "x", ALERT_TOKEN[:-1]):
        response = post_alert({"text": "wrong token"}, token=token)
        assert response.status_code == 401, (token, response.text)


def test_an_alert_with_the_token_in_the_query_is_refused():
    response = requests.post(ALERT_URL, params={"token": ALERT_TOKEN}, json={"text": "query token"}, timeout=30)
    assert response.status_code == 401, response.text


def test_only_post_is_taken():
    response = requests.get(ALERT_URL, headers={"authorization": f"Bearer {ALERT_TOKEN}"}, timeout=30)
    assert response.status_code == 405, response.text
    assert response.headers["allow"] == "POST"


def test_a_body_that_is_no_json_is_refused():
    response = requests.post(ALERT_URL, data="text=x", timeout=30,
                             headers={"authorization": f"Bearer {ALERT_TOKEN}", "content-type": "application/x-www-form-urlencoded"})
    assert response.status_code == 415, response.text


def test_a_body_without_text_or_alerts_is_refused_with_the_reason():
    response = post_alert({"status": "firing"})
    assert response.status_code == 400, response.text
    assert 'must contain non-empty "text" or an "alerts" list' in response.json()["error"]


def test_an_alert_with_the_token_reaches_the_open_chat(main_chat: Page):
    # that no model is asked for it, tests/subscription.sh measures at the
    # simulated OpenAI (alert_runs_no_agent)
    text = unique("Disk full on swarm-01")
    response = post_alert({"text": text})
    assert response.status_code == 200, response.text
    assert response.json() == {"ok": True, "sessionKey": "agent:main:main"}
    expect(in_transcript(main_chat, text)).to_be_visible(timeout=CHAT_TIMEOUT_MS)


LINK_LINE = "You may need to sign in to the provider account for these models again"


def expect_login_link_in_its_note(page: Page, name):
    """The note of the alert «name» carries the login line and the link. The
    chat already holds the notes of the earlier tests, and it draws its history
    after the composer appears, so a count over the whole chat taken before
    the alert depends on how far the history was drawn. The deepest element
    that holds both the name and the login line is therefore measured: it is
    the note itself when the line belongs to it, and an element around several
    notes, each with a mark of its own, when the line belongs to another. Only
    the drawn chat counts: the live region repeats the newest note."""
    both = f'contains(., "{name}") and contains(., "{LINK_LINE}")'
    note = transcript(page).locator(
        f"xpath=.//*[{both}][not(.//*[{both}])]{OUTSIDE_LIVE_REGION_XPATH}")
    try:
        expect(note).to_have_count(1, timeout=CHAT_TIMEOUT_MS)
    except AssertionError as error:
        raise AssertionError(f"the note of {name} with its login line: {error}; {chat_state(page)}") from error
    marks = note.evaluate("element => [...new Set(element.textContent.match(/e2e-[0-9a-f]{8}/g))]")
    assert marks == [name[-12:]], f"the login line of {name} stands with the notes of {marks}"
    expect(note.locator(f'a[href="{LOGIN_URL}"]')).to_have_count(1)


def test_an_alertmanager_alert_of_a_subscription_model_reaches_the_chat_with_the_login_link(main_chat: Page):
    name = unique("SubscriptionModelFailing")
    # firing for an hour: a resolved note of the same name while the suite runs
    # would stand beside the firing one
    ends = (datetime.now(timezone.utc) + timedelta(hours=1)).isoformat()
    response = requests.post(ALERTMANAGER_URL + "/api/v2/alerts", timeout=30, json=[{
        "labels": {"alertname": name, "model_group": "mysubs/gpt-test", "severity": "warning"},
        "annotations": {"summary": "mysubs/gpt-test fails its requests"},
        "endsAt": ends,
    }])
    assert response.status_code == 200, response.text
    expect(in_transcript(main_chat, f"[FIRING] {name}: mysubs/gpt-test fails its requests")).to_be_visible(timeout=CHAT_TIMEOUT_MS)
    expect_login_link_in_its_note(main_chat, name)


# the contact point test of Grafana 13, the call its own form makes
# (public/app/features/alerting/unified/api/testReceiversApi.ts): a new webhook
# integration on the placeholder receiver "-", in the namespace of
# organisation 1; a new secret stands in the settings, as the form puts it there
GRAFANA_TEST_URL = GRAFANA_URL + "/apis/notifications.alerting.grafana.app/v1beta1/namespaces/default/receivers/-/test"


def grafana_test(token, alert):
    return requests.post(GRAFANA_TEST_URL, auth=GRAFANA_AUTH, timeout=60, json={
        "integration": {
            "type": "webhook",
            "settings": {"url": ALERT_URL, "httpMethod": "POST", "authorization_scheme": "Bearer", "authorization_credentials": token},
            "disableResolveMessage": False,
        },
        "alert": alert,
    })


def test_a_grafana_contact_point_reaches_the_chat_with_the_login_link(main_chat: Page):
    name = unique("GrafanaSubscriptionCheck")
    response = grafana_test(ALERT_TOKEN, {
        "labels": {"alertname": name, "model_group": "mysubs/gpt-test"},
        "annotations": {"summary": "Grafana reached the chat"},
    })
    assert response.status_code == 200, response.text
    assert response.json()["status"] == "success", response.text
    expect(in_transcript(main_chat, name).first).to_be_visible(timeout=CHAT_TIMEOUT_MS)
    expect_login_link_in_its_note(main_chat, name)


def test_a_grafana_contact_point_with_a_wrong_token_is_refused():
    response = grafana_test("wrong-token", {"labels": {"alertname": unique("GrafanaWrongToken")}, "annotations": {}})
    assert response.headers.get("content-type", "").startswith("application/json"), (response.status_code, response.text)
    assert response.json().get("status") == "failure", (response.status_code, response.text)
    assert "401" in response.json().get("error", ""), response.text
