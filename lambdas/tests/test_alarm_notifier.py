import json

import pytest
from botocore.exceptions import ClientError

from alarm_notifier import handler

SECRET = {"slack_webhook_url": "https://hooks.slack.test/x", "jenkins_url": "https://jenkins.test",
          "jenkins_user": "bot", "jenkins_api_token": "t"}


def sns_event(state="ALARM", name="orders-api-prod-5xx-rate"):
    msg = {"AlarmName": name, "AlarmArn": f"arn:aws:cloudwatch:us-east-1:1:alarm:{name}",
           "AlarmDescription": "5xx > 5%", "NewStateValue": state, "OldStateValue": "OK",
           "NewStateReason": "Threshold crossed", "Region": "US East (N. Virginia)",
           "StateChangeTime": "2026-12-01T10:00:00Z",
           "Trigger": {"MetricName": "5xxErrorRate", "Threshold": 5.0}}
    return {"Records": [{"Sns": {"Message": json.dumps(msg)}}]}


@pytest.fixture
def calls(monkeypatch):
    sent = []
    monkeypatch.setattr(handler, "get_secret", lambda: SECRET)
    monkeypatch.setattr(handler, "http_post", lambda url, body=None, headers=None, timeout=10:
                        sent.append((url, body)) or 201)
    return sent


def test_parse_alarm():
    alarm = handler.parse_alarm(sns_event()["Records"][0])
    assert alarm["name"] == "orders-api-prod-5xx-rate"
    assert alarm["metric"] == "5xxErrorRate"


def test_alarm_with_rollback_tag_triggers_jenkins(monkeypatch, calls):
    monkeypatch.setattr(handler, "alarm_tags", lambda arn: {"remediation": "rollback"})
    monkeypatch.setattr(handler, "acquire_lock", lambda name: True)
    out = handler.lambda_handler(sns_event(), None)
    urls = [u for u, _ in calls]
    assert any("/job/orders-api-rollback/buildWithParameters" in u for u in urls)
    assert any("hooks.slack" in u for u in urls)
    assert "triggered Jenkins rollback" in out["results"][0]["action"]


def test_cooldown_prevents_second_rollback(monkeypatch, calls):
    monkeypatch.setattr(handler, "alarm_tags", lambda arn: {"remediation": "rollback"})
    monkeypatch.setattr(handler, "acquire_lock", lambda name: False)
    out = handler.lambda_handler(sns_event(), None)
    assert not any("jenkins" in u for u, _ in calls)
    assert "skipped" in out["results"][0]["action"]


def test_ok_state_only_notifies(monkeypatch, calls):
    monkeypatch.setattr(handler, "alarm_tags", lambda arn: pytest.fail("should not read tags"))
    handler.lambda_handler(sns_event(state="OK"), None)
    assert len(calls) == 1 and "hooks.slack" in calls[0][0]


def test_acquire_lock_conditional_failure(monkeypatch):
    class FakeDdb:
        def put_item(self, **_):
            raise ClientError({"Error": {"Code": "ConditionalCheckFailedException"}}, "PutItem")
    monkeypatch.setitem(handler._clients, "dynamodb", FakeDdb())
    assert handler.acquire_lock("a") is False


def test_slack_message_shape():
    alarm = handler.parse_alarm(sns_event()["Records"][0])
    msg = handler.build_slack_message(alarm, "did a thing")
    assert msg["blocks"][0]["type"] == "header"
    assert msg["blocks"][-1]["text"]["text"].endswith("did a thing")
