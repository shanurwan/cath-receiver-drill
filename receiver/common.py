"""Shared pieces for both receivers: request parsing and database access.

The request format follows HMCTS's published "CaTH API requirements" and their sender code:
  POST   <base>                  multipart/form-data: metadata (JSON), then payload (JSON) or file
  PUT    <base>/<publicationId>  same body, replaces the publication
  DELETE <base>/<publicationId>  no body
"""
import base64
import email.parser
import email.policy
import json
import os
import ssl
import threading
import time
import uuid

import pg8000.dbapi

META_FIELDS = ("listType", "locationName", "contentDate", "sensitivity", "language", "displayFrom", "displayTo")


class BadRequest(Exception):
    pass


def from_apigw(event):
    """API Gateway HTTP API (payload v2) event -> plain request dict."""
    http = event["requestContext"]["http"]
    body = event.get("body") or ""
    raw = base64.b64decode(body) if event.get("isBase64Encoded") else body.encode()
    return {
        "method": http["method"],
        "publication_id": (event.get("pathParameters") or {}).get("publicationId"),
        "content_type": (event.get("headers") or {}).get("content-type", ""),
        "body": raw,
        "req_id": event["requestContext"]["requestId"],
        "intake_ns": time.time_ns(),
    }


def parse_multipart(content_type, body):
    """Returns (metadata dict, payload dict or None, (filename, bytes) or None)."""
    if not content_type.lower().startswith("multipart/form-data"):
        raise BadRequest("expected multipart/form-data")
    msg = email.parser.BytesParser(policy=email.policy.HTTP).parsebytes(
        b"Content-Type: " + content_type.encode() + b"\r\nMIME-Version: 1.0\r\n\r\n" + body)
    if not msg.is_multipart():
        raise BadRequest("not multipart")
    meta = payload = file = None
    for part in msg.iter_parts():
        name = part.get_param("name", header="content-disposition")
        data = part.get_payload(decode=True) or b""
        if name == "metadata":
            meta = json.loads(data)
        elif name == "payload":
            payload = json.loads(data)
        elif name == "file":
            file = (part.get_filename() or "file", data)
    if meta is None or "publicationId" not in meta:
        raise BadRequest("metadata part with publicationId is required")
    uuid.UUID(str(meta["publicationId"]))
    return meta, payload, file


def check_id(value):
    try:
        return str(uuid.UUID(str(value)))
    except (ValueError, TypeError):
        raise BadRequest("publicationId must be a UUID")


def ts(value):
    """The sender serialises LocalDateTime either as an ISO string or as an array of numbers."""
    if value is None or isinstance(value, str):
        return value
    y, mo, d, *rest = value
    h, mi, s = (rest + [0, 0, 0])[:3]
    return f"{y:04d}-{mo:02d}-{d:02d}T{h:02d}:{mi:02d}:{s:02d}"


_local = threading.local()


def db():
    """One connection per thread (one per Lambda container in practice), reconnecting when it has gone away."""
    conn = getattr(_local, "conn", None)
    if conn is not None:
        try:
            cur = conn.cursor()
            cur.execute("SELECT 1")
            cur.fetchall()
            conn.rollback()
            return conn
        except Exception:
            try:
                conn.close()
            except Exception:
                pass
            _local.conn = None
    conn = connect(timeout=int(os.environ.get("DB_TIMEOUT", "5")))
    _local.conn = conn
    return conn


def close_thread_conn():
    conn = getattr(_local, "conn", None)
    if conn is not None:
        try:
            conn.close()
        except Exception:
            pass
        _local.conn = None


def connect(timeout=5):
    host, user, name = os.environ["DB_HOST"], os.environ["DB_USER"], os.environ["DB_NAME"]
    port = int(os.environ.get("DB_PORT", "5432"))
    kwargs = {}
    if os.environ.get("DB_IAM_AUTH") == "1":
        # A signed, 15-minute token made locally from the function's role: no stored database password.
        import boto3
        password = boto3.client("rds").generate_db_auth_token(DBHostname=host, Port=port, DBUsername=user)
        kwargs["ssl_context"] = ssl.create_default_context(cafile=os.environ.get("DB_CA_FILE"))
    else:
        password = os.environ["DB_PASSWORD"]
    conn = pg8000.dbapi.connect(host=host, port=port, user=user, password=password, database=name,
                                 timeout=timeout, **kwargs)
    cur = conn.cursor()
    cur.execute("SET statement_timeout = %s" % int(os.environ.get("DB_STATEMENT_TIMEOUT_MS", "5000")))
    conn.commit()
    return conn


UPSERT = """
INSERT INTO publications (publication_id, list_type, location_name, content_date, sensitivity, language,
                          display_from, display_to, payload, file_key, seq, intake_ns, req_id)
VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
ON CONFLICT (publication_id) DO UPDATE SET
    list_type = EXCLUDED.list_type, location_name = EXCLUDED.location_name, content_date = EXCLUDED.content_date,
    sensitivity = EXCLUDED.sensitivity, language = EXCLUDED.language, display_from = EXCLUDED.display_from,
    display_to = EXCLUDED.display_to, payload = EXCLUDED.payload, file_key = EXCLUDED.file_key, seq = EXCLUDED.seq,
    intake_ns = EXCLUDED.intake_ns, req_id = EXCLUDED.req_id
"""


def upsert_params(meta, payload, file_key, intake_ns, req_id):
    seq = payload.get("seq") if isinstance(payload, dict) else None
    return (str(meta["publicationId"]), meta.get("listType"), meta.get("locationName"), ts(meta.get("contentDate")),
            meta.get("sensitivity"), meta.get("language"), ts(meta.get("displayFrom")), ts(meta.get("displayTo")),
            json.dumps(payload) if payload is not None else None, file_key, seq, intake_ns, req_id)


def respond(status, body=None):
    return {"statusCode": status, "headers": {"content-type": "application/json"},
            "body": json.dumps(body or {})}
