"""Alarm notifier + auto-remediation Lambda.

Flow:  CloudWatch Alarm -> SNS topic -> this Lambda
  1. Parse the SNS-wrapped alarm event.
  2. Post a formatted Slack message (webhook URL kept in Secrets Manager).
  3. If the alarm is tagged for remediation and it just moved to ALARM,
     trigger the Jenkins "orders-api-rollback" job through Jenkins' remote API.
  4. De-duplicate with a DynamoDB conditional write so a flapping alarm
     does not trigger many rollbacks inside the cooldown window.
"""
import base64
import json
import logging
import os
import time
import urllib.error
import urllib.parse
import urllib.request

import boto3
from botocore.exceptions import ClientError

log = logging.getLogger()
log.setLevel(os.getenv("LOG_LEVEL", "INFO"))

SECRET_ID = os.getenv("SECRET_ID", "orders-api/alerting")
DEDUP_TABLE = os.getenv("DEDUP_TABLE", "orders-api-remediation-locks")
COOLDOWN_SECONDS = int(os.getenv("COOLDOWN_SECONDS", "900"))
REMEDIATION_TAG = "remediation"

_secrets_cache = {}
_clients = {}


def client(name):
    if name not in _clients:
        _clients[name] = boto3.client(name)
    return _clients[name]


def get_secret():
    """Cached across warm invocations to save Secrets Manager calls."""
    if "value" not in _secrets_cache:
        raw = client("secretsmanager").get_secret_value(SecretId=SECRET_ID)["SecretString"]
        _secrets_cache["value"] = json.loads(raw)
    return _secrets_cache["value"]


def parse_alarm(record):
    message = json.loads(record["Sns"]["Message"])
    trigger = message.get("Trigger", {})
    return {
        "name": message["AlarmName"],
        "arn": message.get("AlarmArn", ""),
        "description": message.get("AlarmDescription") or "",
        "new_state": message["NewStateValue"],
        "old_state": message.get("OldStateValue", "UNKNOWN"),
        "reason": message.get("NewStateReason", ""),
        "region": message.get("Region", ""),
        "metric": trigger.get("MetricName", "n/a"),
        "threshold": trigger.get("Threshold"),
        "time": message.get("StateChangeTime", ""),
    }


def alarm_tags(alarm_arn):
    if not alarm_arn:
        return {}
    try:
        tags = client("cloudwatch").list_tags_for_resource(ResourceARN=alarm_arn)["Tags"]
        return {t["Key"]: t["Value"] for t in tags}
    except ClientError as exc:
        log.warning("could not read alarm tags: %s", exc)
        return {}


def build_slack_message(alarm, action_note=None):
    emoji = {"ALARM": ":red_circle:", "OK": ":large_green_circle:"}.get(alarm["new_state"], ":warning:")
    fields = [
        {"type": "mrkdwn", "text": f"*State:*\n{alarm['old_state']} → {alarm['new_state']}"},
        {"type": "mrkdwn", "text": f"*Metric:*\n{alarm['metric']} (threshold {alarm['threshold']})"},
        {"type": "mrkdwn", "text": f"*Region:*\n{alarm['region']}"},
        {"type": "mrkdwn", "text": f"*Time:*\n{alarm['time']}"},
    ]
    blocks = [
        {"type": "header",
         "text": {"type": "plain_text", "text": f"{alarm['new_state']}: {alarm['name']}"[:150]}},
        {"type": "section", "text": {"type": "mrkdwn", "text": f"{emoji} {alarm['description']}"}},
        {"type": "section", "fields": fields},
        {"type": "context", "elements": [{"type": "mrkdwn", "text": alarm["reason"][:2000]}]},
    ]
    if action_note:
        blocks.append({"type": "section", "text": {"type": "mrkdwn", "text": f":robot_face: {action_note}"}})
    return {"text": f"{alarm['new_state']}: {alarm['name']}", "blocks": blocks}


def http_post(url, body=None, headers=None, timeout=10):
    data = json.dumps(body).encode() if isinstance(body, dict) else body
    req = urllib.request.Request(url, data=data or b"", headers=headers or {}, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as resp:  # nosec - URLs come from our secret
        return resp.status


def post_to_slack(webhook_url, payload, retries=3):
    for attempt in range(1, retries + 1):
        try:
            return http_post(webhook_url, payload, {"Content-Type": "application/json"})
        except urllib.error.URLError as exc:
            log.warning("slack post failed (attempt %s/%s): %s", attempt, retries, exc)
            if attempt == retries:
                raise
            time.sleep(2 ** attempt * 0.25)


def acquire_lock(alarm_name, now=None):
    """Return True if we may remediate (no remediation for this alarm in the cooldown window)."""
    now = int(now or time.time())
    try:
        client("dynamodb").put_item(
            TableName=DEDUP_TABLE,
            Item={"alarm_name": {"S": alarm_name}, "expires_at": {"N": str(now + COOLDOWN_SECONDS)}},
            ConditionExpression="attribute_not_exists(alarm_name) OR expires_at < :now",
            ExpressionAttributeValues={":now": {"N": str(now)}},
        )
        return True
    except ClientError as exc:
        if exc.response["Error"]["Code"] == "ConditionalCheckFailedException":
            return False
        raise


def trigger_jenkins_rollback(secret, alarm):
    base = secret["jenkins_url"].rstrip("/")
    job = secret.get("jenkins_rollback_job", "orders-api-rollback")
    auth = base64.b64encode(f"{secret['jenkins_user']}:{secret['jenkins_api_token']}".encode()).decode()
    query = urllib.parse.urlencode({"REASON": f"auto-rollback: {alarm['name']}", "ENVIRONMENT": "prod"})
    url = f"{base}/job/{job}/buildWithParameters?{query}"
    # API tokens do not need a CSRF crumb, so a single authenticated POST is enough.
    return http_post(url, headers={"Authorization": f"Basic {auth}"})


def handle_alarm(alarm, secret):
    action_note = None
    if alarm["new_state"] == "ALARM":
        tags = alarm_tags(alarm["arn"])
        if tags.get(REMEDIATION_TAG) == "rollback":
            if acquire_lock(alarm["name"]):
                status = trigger_jenkins_rollback(secret, alarm)
                action_note = f"Auto-remediation: triggered Jenkins rollback job (HTTP {status})."
            else:
                action_note = "Auto-remediation skipped: a rollback already ran inside the cooldown window."
    post_to_slack(secret["slack_webhook_url"], build_slack_message(alarm, action_note))
    return action_note


def lambda_handler(event, _context):
    secret = get_secret()
    results = []
    for record in event.get("Records", []):
        alarm = parse_alarm(record)
        log.info(json.dumps({"event": "alarm_received", **alarm}))
        results.append({"alarm": alarm["name"], "action": handle_alarm(alarm, secret)})
    return {"processed": len(results), "results": results}
