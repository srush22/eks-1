from datetime import datetime, timedelta, timezone

import boto3
from botocore.stub import ANY, Stubber

from ecr_cleanup import handler

NOW = datetime(2026, 12, 1, tzinfo=timezone.utc)


def img(digest, tags, days_old):
    return {"imageDigest": digest, "imageTags": tags, "imagePushedAt": NOW - timedelta(days=days_old)}


def test_keeps_newest_and_protects_deployed():
    images = [img(f"sha256:{i}", [f"v{i}"], days_old=i) for i in range(1, 6)]
    doomed = handler.select_for_deletion(images, protected_tags={"v5"}, keep_last=2, now=NOW)
    # v1,v2 kept (newest); v5 deployed so protected; v3,v4 deleted
    assert sorted(i["imageTags"][0] for i in doomed) == ["v3", "v4"]


def test_untagged_only_deleted_when_old():
    images = [img("sha256:a", [], days_old=1), img("sha256:b", [], days_old=10)]
    doomed = handler.select_for_deletion(images, set(), keep_last=5,
                                         untagged_max_age=timedelta(days=3), now=NOW)
    assert [i["imageDigest"] for i in doomed] == ["sha256:b"]


def test_delete_batches_over_100():
    ecr = boto3.client("ecr", region_name="us-east-1")
    images = [img(f"sha256:{i}", [], 30) for i in range(150)]
    with Stubber(ecr) as stub:
        stub.add_response("batch_delete_image", {"imageIds": [{}] * 100, "failures": []},
                          {"repositoryName": "orders-api", "imageIds": ANY})
        stub.add_response("batch_delete_image", {"imageIds": [{}] * 50, "failures": []},
                          {"repositoryName": "orders-api", "imageIds": ANY})
        deleted, failures = handler.delete_images(ecr, "orders-api", images)
    assert deleted == 150 and failures == []


def test_handler_dry_run_deletes_nothing(monkeypatch):
    monkeypatch.setattr(handler, "REPOSITORIES", ["orders-api"])
    ecr = boto3.client("ecr", region_name="us-east-1")
    ssm = boto3.client("ssm", region_name="us-east-1")
    cw = boto3.client("cloudwatch", region_name="us-east-1")
    old = [img(f"sha256:{i}", [f"v{i}"], days_old=i + 1) for i in range(30)]
    with Stubber(ecr) as e, Stubber(ssm) as s, Stubber(cw) as c:
        s.add_response("get_parameters_by_path", {"Parameters": [
            {"Name": "/orders-api/prod/deployed-tag", "Value": "v29"}]}, {"Path": ANY, "Recursive": True})
        e.add_response("describe_images", {"imageDetails": old}, {"repositoryName": "orders-api"})
        c.add_response("put_metric_data", {}, {"Namespace": ANY, "MetricData": ANY})
        out = handler.lambda_handler({"dry_run": True}, None, ecr=ecr, ssm=ssm, cloudwatch=cw)
    assert out["repositories"]["orders-api"]["candidates"] == 30 - handler.KEEP_LAST - 1
    assert out["repositories"]["orders-api"]["deleted"] == 0
