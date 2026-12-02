"""The webhooks of OpenClaw, switched on by OPENCLAW_HOOKS_TOKEN alone, with
the token from the Docker secret openclaw_hooks_token; the internal hooks of
the template stay switched on beside them (tests/subscription.sh,
internal_hooks_kept)."""
import requests

from conftest import HOOKS_TOKEN, HOOKS_URL

# the mode "now", the default of OpenClaw, starts a turn of the main session;
# "next-heartbeat" needs a scheduled automation of that session, which the
# stack has not
WAKE = {"text": "Webhook check of the subscription test", "mode": "now", "agentId": "main"}


def wake(headers):
    return requests.post(HOOKS_URL + "/wake", json=WAKE, headers=headers, timeout=30)


def test_a_wake_with_the_hooks_token_is_taken():
    response = wake({"authorization": f"Bearer {HOOKS_TOKEN}"})
    assert response.status_code == 200, response.text
    assert response.json()["eventOutcome"] in ("queued", "coalesced"), response.text


def test_a_wake_without_or_with_a_wrong_hooks_token_is_refused():
    # two refusals only: OpenClaw throttles repeated failures with 429
    for headers in ({}, {"authorization": f"Bearer {HOOKS_TOKEN}x"}):
        response = wake(headers)
        assert response.status_code == 401, (headers, response.text)
