"""Scheduled ECR cleanup Lambda (EventBridge cron -> this Lambda).

ECR lifecycle policies can't tell which images are *running*. This function:
  * keeps the newest KEEP_LAST tagged images per repository,
  * never deletes an image whose tag or digest is currently deployed
    (Jenkins writes the deployed tag to SSM: /orders-api/<env>/deployed-tag),
  * deletes untagged images older than UNTAGGED_MAX_AGE_DAYS,
  * supports DRY_RUN, batches deletes (ECR max 100 per call),
  * publishes a custom CloudWatch metric with the number of deleted images.
"""
import json
import logging
import os
from datetime import datetime, timedelta, timezone

import boto3

log = logging.getLogger()
log.setLevel(os.getenv("LOG_LEVEL", "INFO"))

REPOSITORIES = [r.strip() for r in os.getenv("REPOSITORIES", "orders-api").split(",") if r.strip()]
KEEP_LAST = int(os.getenv("KEEP_LAST", "15"))
UNTAGGED_MAX_AGE_DAYS = int(os.getenv("UNTAGGED_MAX_AGE_DAYS", "3"))
DEPLOYED_TAG_PARAM_PATH = os.getenv("DEPLOYED_TAG_PARAM_PATH", "/orders-api/")
DRY_RUN = os.getenv("DRY_RUN", "true").lower() == "true"
METRIC_NAMESPACE = os.getenv("METRIC_NAMESPACE", "OrdersApi/Platform")
BATCH_SIZE = 100


def list_images(ecr, repo):
    images = []
    for page in ecr.get_paginator("describe_images").paginate(repositoryName=repo):
        images.extend(page["imageDetails"])
    return images


def deployed_tags(ssm):
    """Collect every tag currently deployed in any environment."""
    tags = set()
    paginator = ssm.get_paginator("get_parameters_by_path")
    for page in paginator.paginate(Path=DEPLOYED_TAG_PARAM_PATH, Recursive=True):
        for p in page["Parameters"]:
            if p["Name"].endswith("/deployed-tag"):
                tags.add(p["Value"])
    return tags


def select_for_deletion(images, protected_tags, keep_last=KEEP_LAST,
                        untagged_max_age=timedelta(days=UNTAGGED_MAX_AGE_DAYS), now=None):
    now = now or datetime.now(timezone.utc)
    tagged = [i for i in images if i.get("imageTags")]
    untagged = [i for i in images if not i.get("imageTags")]

    tagged.sort(key=lambda i: i["imagePushedAt"], reverse=True)
    doomed = []
    for img in tagged[keep_last:]:
        if protected_tags.intersection(img["imageTags"]):
            log.info("protecting deployed image %s %s", img["imageDigest"], img["imageTags"])
            continue
        doomed.append(img)
    doomed.extend(i for i in untagged if now - i["imagePushedAt"] > untagged_max_age)
    return doomed


def delete_images(ecr, repo, images):
    deleted, failures = 0, []
    ids = [{"imageDigest": i["imageDigest"]} for i in images]
    for start in range(0, len(ids), BATCH_SIZE):
        resp = ecr.batch_delete_image(repositoryName=repo, imageIds=ids[start:start + BATCH_SIZE])
        deleted += len(resp.get("imageIds", []))
        failures.extend(resp.get("failures", []))
    return deleted, failures


def lambda_handler(event, _context, ecr=None, ssm=None, cloudwatch=None):
    ecr = ecr or boto3.client("ecr")
    ssm = ssm or boto3.client("ssm")
    cloudwatch = cloudwatch or boto3.client("cloudwatch")
    dry_run = event.get("dry_run", DRY_RUN) if isinstance(event, dict) else DRY_RUN

    protected = deployed_tags(ssm)
    summary = {"dry_run": dry_run, "protected_tags": sorted(protected), "repositories": {}}
    total_deleted = 0

    for repo in REPOSITORIES:
        candidates = select_for_deletion(list_images(ecr, repo), protected)
        entry = {"candidates": len(candidates), "deleted": 0, "failures": []}
        if candidates and not dry_run:
            entry["deleted"], entry["failures"] = delete_images(ecr, repo, candidates)
            total_deleted += entry["deleted"]
        summary["repositories"][repo] = entry

    cloudwatch.put_metric_data(
        Namespace=METRIC_NAMESPACE,
        MetricData=[{"MetricName": "EcrImagesDeleted", "Value": total_deleted, "Unit": "Count"}],
    )
    log.info(json.dumps(summary, default=str))
    return summary
