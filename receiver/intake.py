"""Receiver B, "store-first", step 1: keep the request, then answer.

This function touches no database and does no parsing beyond the URL. It writes the raw request to S3,
queues a pointer to it, and returns 202. Anything that can go wrong with processing happens later, in
the worker, where it can be retried for days instead of seconds.
"""
import base64
import json
import os
import time

import boto3

s3 = boto3.client("s3")
sqs = boto3.client("sqs")
BUCKET = os.environ.get("RAW_BUCKET", "")
QUEUE = os.environ.get("QUEUE_URL", "")


def handler(event, context=None):
    http = event["requestContext"]["http"]
    method = http["method"]
    if method == "GET":
        return {"statusCode": 200, "body": "{\"status\":\"ok\"}"}
    if method not in ("POST", "PUT", "DELETE"):
        return {"statusCode": 405, "body": "{}"}
    req_id = event["requestContext"]["requestId"]
    intake_ns = time.time_ns()
    pub = (event.get("pathParameters") or {}).get("publicationId")
    body = event.get("body") or ""
    record = {
        "method": method, "publication_id": pub, "req_id": req_id, "intake_ns": intake_ns,
        "content_type": (event.get("headers") or {}).get("content-type", ""),
        "body_b64": body if event.get("isBase64Encoded") else base64.b64encode(body.encode()).decode(),
    }
    key = f"raw/{time.strftime('%Y/%m/%d', time.gmtime())}/{intake_ns}-{req_id}.json"
    try:
        s3.put_object(Bucket=BUCKET, Key=key, Body=json.dumps(record).encode(), ServerSideEncryption="aws:kms")
        sqs.send_message(QueueUrl=QUEUE, MessageBody=json.dumps({"key": key, "method": method, "intake_ns": intake_ns}))
    except Exception as e:  # S3 or SQS unavailable: say so, and let the sender retry
        print("ERROR intake", type(e).__name__, e)
        return {"statusCode": 503, "body": "{}"}
    return {"statusCode": 202, "body": "{}"}
