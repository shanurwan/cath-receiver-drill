"""Local stand-in for API Gateway, the OAuth token endpoint and the SQS trigger, for tests and CI.

Routes:  POST /oauth2/token            client-credentials token (checked on every request below)
         /inapp/publications[/<id>]    -> inapp.handler
         /storefirst/publications[/<id>] -> intake.handler ; a background thread feeds worker.handler from SQS
         POST /admin                   -> worker.admin (dump, truncate, lock, ...)
         POST /fault {"bad_release": true|false}   make processing code raise, as a broken deploy would
                     {"intake_down": true|false}   make the store-first intake answer 503, as a failed intake would
         POST /report                  the daily completeness report over the access log written below
Every store-first request is logged like API Gateway's access log (request id, time, method, path, status).
"""
import base64
import json
import os
import secrets
import threading
import time
import urllib.parse
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import boto3

import common
import report
import inapp
import intake
import worker

TOKENS = {}
TOKEN_TTL = int(os.environ.get("TOKEN_TTL", "3600"))
FAULT = {"bad_release": False, "intake_down": False}
DOOR_LOG = os.environ.get("ACCESS_LOG", "/tmp/door.jsonl")
DOOR_LOCK = threading.Lock()
sqs = boto3.client("sqs")


def door(request_id, method, path, status):
    with DOOR_LOCK, open(DOOR_LOG, "a") as f:
        f.write(json.dumps({"request_id": request_id, "t": time.time(), "method": method, "path": path, "status": status}) + "\n")


def read_door():
    try:
        return [json.loads(l) for l in open(DOOR_LOG) if l.strip()]
    except FileNotFoundError:
        return []


def queue_depths():
    out = {}
    for k, url in (("waiting", os.environ["QUEUE_URL"]), ("dead_letter", os.environ.get("DLQ_URL"))):
        if not url:
            out[k] = 0
            continue
        a = sqs.get_queue_attributes(QueueUrl=url, AttributeNames=["ApproximateNumberOfMessages",
                                                                    "ApproximateNumberOfMessagesNotVisible"])["Attributes"]
        out[k] = int(a["ApproximateNumberOfMessages"]) + int(a["ApproximateNumberOfMessagesNotVisible"])
    return out


def event_for(h, body, pub):
    return {"requestContext": {"http": {"method": h.command}, "requestId": str(uuid.uuid4())},
            "pathParameters": {"publicationId": pub} if pub else None,
            "headers": {"content-type": h.headers.get("content-type", "")},
            "body": base64.b64encode(body).decode(), "isBase64Encoded": True}


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, status, body=b"{}"):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        elif isinstance(body, str):
            body = body.encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def read_body(self):
        """HMCTS's sender streams multipart bodies with chunked transfer encoding (no Content-Length)."""
        if "chunked" in self.headers.get("transfer-encoding", "").lower():
            out = bytearray()
            while True:
                size = int(self.rfile.readline().split(b";")[0].strip() or b"0", 16)
                if size == 0:
                    while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                        pass
                    return bytes(out)
                out += self.rfile.read(size)
                self.rfile.readline()
        return self.rfile.read(int(self.headers.get("content-length") or 0))

    def handle_any(self):
        body = self.read_body()
        path = self.path.split("?")[0].rstrip("/")
        if path == "/oauth2/token":
            form = urllib.parse.parse_qs(body.decode())
            if (form.get("client_id", [""])[0] != os.environ["CLIENT_ID"]
                    or form.get("client_secret", [""])[0] != os.environ["CLIENT_SECRET"]
                    or form.get("grant_type", [""])[0] != "client_credentials"):
                return self.reply(401, {"error": "invalid_client"})
            tok = secrets.token_urlsafe(32)
            TOKENS[tok] = time.time() + TOKEN_TTL
            return self.reply(200, {"access_token": tok, "token_type": "Bearer", "expires_in": TOKEN_TTL})
        if path == "/admin":
            ev = json.loads(body)
            if ev.get("action") == "truncate":
                open(DOOR_LOG, "w").close()
            return self.reply(200, worker.admin(ev))
        if path == "/report":
            rep = report.run("local run", read_door(), worker.admin, queue_depths(), 0, time.time() + 1)
            return self.reply(200, {"report": rep, "text": report.text(rep)})
        if path == "/fault":
            FAULT.update(json.loads(body))
            return self.reply(200, FAULT)
        parts = path.strip("/").split("/")
        if len(parts) < 2 or parts[1] != "publications" or parts[0] not in ("inapp", "storefirst"):
            return self.reply(404)
        auth = self.headers.get("authorization", "")
        if TOKENS.get(auth[7:], 0) < time.time():
            return self.reply(401, {"message": "Unauthorized"})
        ev = event_for(self, body, parts[2] if len(parts) > 2 else None)
        if parts[0] == "inapp":
            if FAULT["bad_release"] and self.command != "GET":
                return self.reply(500, {"error": "bad release"})
            out = inapp.handler(ev)
        else:
            if FAULT["intake_down"] and self.command != "GET":
                out = {"statusCode": 503, "body": "{}"}
            else:
                out = intake.handler(ev)
            door(ev["requestContext"]["requestId"], self.command, self.path.split("?")[0], out["statusCode"])
        self.reply(out["statusCode"], out.get("body", "{}"))

    def handle_one(self):
        try:
            self.handle_any()
        except Exception as e:
            print("ERROR server", type(e).__name__, e, flush=True)
            try:
                self.reply(500, {"error": type(e).__name__})
            except Exception:
                pass
        finally:
            common.close_thread_conn()  # request threads are short-lived here; Lambda keeps one per container

    do_GET = do_POST = do_PUT = do_DELETE = handle_one


def poll():
    """What the SQS trigger does on AWS: hand messages to the worker, delete only the ones that succeeded."""
    url = os.environ["QUEUE_URL"]
    while True:
        try:
            msgs = sqs.receive_message(QueueUrl=url, MaxNumberOfMessages=10, WaitTimeSeconds=1).get("Messages", [])
            if not msgs:
                continue
            if FAULT["bad_release"]:
                time.sleep(1)  # leave them; they come back after the visibility timeout
                continue
            out = worker.handler({"Records": [{"messageId": m["MessageId"], "body": m["Body"]} for m in msgs]})
            failed = {f["itemIdentifier"] for f in out["batchItemFailures"]}
            for m in msgs:
                if m["MessageId"] not in failed:
                    sqs.delete_message(QueueUrl=url, ReceiptHandle=m["ReceiptHandle"])
        except Exception as e:
            print("poll error", type(e).__name__, e, flush=True)
            time.sleep(1)


if __name__ == "__main__":
    for _ in range(int(os.environ.get("POLLERS", "4"))):
        threading.Thread(target=poll, daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("PORT", "8080"))), H).serve_forever()
