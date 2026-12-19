"""Receiver B, "store-first", step 2: apply queued requests to the database.

Rules that make redelivery and reordering safe:
  - a deleted publication stays deleted (tombstone), so a late retry cannot bring it back
  - a write only applies if it was accepted later than the version already held
  - a deletion removes the row (and with it the search copy), every raw request object in S3 for that
    publication, and writes a tombstone to S3 so a restored backup can be cleaned before it serves
"""
import base64
import json
import os

import boto3

import common

s3 = boto3.client("s3")
BUCKET = os.environ.get("RAW_BUCKET", "")


def handler(event, context=None):
    if "action" in event:
        return admin(event)
    failures = []
    for rec in event.get("Records", []):
        try:
            process(json.loads(rec["body"]))
        except Exception as e:
            print("ERROR worker", type(e).__name__, e)
            failures.append({"itemIdentifier": rec["messageId"]})
    return {"batchItemFailures": failures}


LEDGER = """INSERT INTO ledger (req_id, intake_ns, method, publication_id, outcome, removal_checked, copies_removed)
VALUES (%s, %s, %s, %s, %s, %s, %s) ON CONFLICT (req_id) DO NOTHING"""


def process(msg):
    key = msg["key"]
    try:
        record = json.loads(s3.get_object(Bucket=BUCKET, Key=key)["Body"].read())
    except s3.exceptions.NoSuchKey:
        # Removed by a withdrawal of its publication; the delivery that got there first wrote the ledger row.
        return
    conn = common.db()
    cur = conn.cursor()
    req, ns, method = record["req_id"], record["intake_ns"], record["method"]
    try:
        if method == "DELETE":
            pub = common.check_id(record["publication_id"])
            removed, checked = delete_publication(cur, pub, "deleted by source", req)
            cur.execute(LEDGER, (req, ns, method, pub, "withdrawn", checked, removed))
            conn.commit()
            return
        try:
            meta, payload, file = common.parse_multipart(record["content_type"], base64.b64decode(record["body_b64"]))
            if method == "PUT":
                meta["publicationId"] = common.check_id(record["publication_id"])
        except Exception as e:
            # Unreadable request: keep the object for a person to look at, do not retry forever.
            print("REJECTED", key, type(e).__name__, e)
            s3.copy_object(Bucket=BUCKET, Key="rejected/" + key.split("/")[-1], CopySource={"Bucket": BUCKET, "Key": key},
                           ServerSideEncryption="aws:kms")
            s3.delete_object(Bucket=BUCKET, Key=key)
            cur.execute(LEDGER, (req, ns, method, None, "rejected", None, None))
            conn.commit()
            return
        pub = str(meta["publicationId"])
        cur.execute("SELECT 1 FROM tombstones WHERE publication_id = %s", (pub,))
        if cur.fetchone():
            # A late retry of something already withdrawn: drop it, and check it is gone.
            removed = delete_object_versions([key])
            cur.execute(LEDGER, (req, ns, method, pub, "after_withdrawal", not versions_left([key]), removed))
            conn.commit()
            return
        cur.execute("INSERT INTO raw_objects (s3_key, publication_id) VALUES (%s, %s) ON CONFLICT DO NOTHING", (key, pub))
        cur.execute("SELECT intake_ns FROM publications WHERE publication_id = %s FOR UPDATE", (pub,))
        row = cur.fetchone()
        if row is None or row[0] < ns:
            file_key = None
            if file:
                file_key = f"files/{pub}/{ns}-{file[0]}"
                s3.put_object(Bucket=BUCKET, Key=file_key, Body=file[1], ServerSideEncryption="aws:kms")
                cur.execute("INSERT INTO raw_objects (s3_key, publication_id) VALUES (%s, %s) ON CONFLICT DO NOTHING",
                            (file_key, pub))
            cur.execute(common.UPSERT, common.upsert_params(meta, payload, file_key, ns, req))
            outcome = "applied"
        else:
            outcome = "superseded"  # a newer version is already held
        cur.execute(LEDGER, (req, ns, method, pub, outcome, None, None))
        conn.commit()
    except Exception:
        conn.rollback()
        raise


def delete_publication(cur, pub, reason, req_id=None):
    """Tombstone first, then every copy, then look for each copy again. Safe to run twice.
    Returns (object versions removed, True if none of them can be found any more)."""
    cur.execute("INSERT INTO tombstones (publication_id, reason, req_id) VALUES (%s, %s, %s) ON CONFLICT DO NOTHING",
                (pub, reason, req_id))
    s3.put_object(Bucket=BUCKET, Key=f"tombstones/{pub}.json", Body=json.dumps({"reason": reason}).encode(),
                  ServerSideEncryption="aws:kms")
    cur.execute("SELECT s3_key FROM raw_objects WHERE publication_id = %s", (pub,))
    keys = [r[0] for r in cur.fetchall()]
    removed = delete_object_versions(keys)
    cur.execute("DELETE FROM raw_objects WHERE publication_id = %s", (pub,))
    cur.execute("DELETE FROM publications WHERE publication_id = %s", (pub,))
    cur.execute("SELECT count(*) FROM publications WHERE publication_id = %s", (pub,))
    row_gone = cur.fetchone()[0] == 0
    return removed, row_gone and not versions_left(keys)


def _versions(key):
    out = []
    for page in s3.get_paginator("list_object_versions").paginate(Bucket=BUCKET, Prefix=key):
        out += [{"Key": v["Key"], "VersionId": v["VersionId"]}
                for v in page.get("Versions", []) + page.get("DeleteMarkers", []) if v["Key"] == key]
    return out


def delete_object_versions(keys):
    """The bucket is versioned, so a plain delete would leave the old version behind. Returns versions removed."""
    removed = 0
    for key in keys:
        objs = _versions(key)
        if objs:
            s3.delete_objects(Bucket=BUCKET, Delete={"Objects": objs})
            removed += len(objs)
    return removed


def versions_left(keys):
    return sum(len(_versions(k)) for k in keys)


def replay(event=None, context=None):
    """After a restore: queue every stored request again. The worker applies them newest-wins and never brings
    back a deleted publication, so order does not matter and running it twice is harmless. Needs S3 and SQS only,
    so on AWS it is its own function outside the private network (which has no route to SQS)."""
    sqs = boto3.client("sqs")
    queued = 0
    batch = []
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=BUCKET, Prefix="raw/"):
        for obj in page.get("Contents", []):
            ns = int(obj["Key"].split("/")[-1].split("-")[0])
            batch.append({"Id": str(len(batch)), "MessageBody": json.dumps({"key": obj["Key"], "intake_ns": ns})})
            if len(batch) == 10:
                sqs.send_message_batch(QueueUrl=os.environ["QUEUE_URL"], Entries=batch)
                queued += len(batch)
                batch = []
    if batch:
        sqs.send_message_batch(QueueUrl=os.environ["QUEUE_URL"], Entries=batch)
        queued += len(batch)
    return {"requeued": queued}


def admin_handler(event, context=None):
    """Entry point of the separate ops function (longer timeout, no queue trigger, not on the API)."""
    return admin(event)


def bootstrap(event):
    """One-off, run by an operator: connect once as the master user, create the IAM-authenticated roles and
    the schema. The password is passed in the invocation and never stored. After this, nothing uses it."""
    import ssl
    import pg8000.dbapi
    conn = pg8000.dbapi.connect(host=os.environ["DB_HOST"], port=int(os.environ.get("DB_PORT", "5432")),
                                user=event["master_user"], password=event["master_password"],
                                database=os.environ["DB_NAME"], timeout=10,
                                ssl_context=ssl.create_default_context(cafile=os.environ.get("DB_CA_FILE")))
    cur = conn.cursor()
    cur.execute(open(os.path.join(os.path.dirname(__file__), "schema.sql")).read())
    for role, grants in (("feed_worker", "SELECT, INSERT, UPDATE, DELETE, TRUNCATE ON publications, raw_objects, tombstones, ledger"),
                         ("feed_inapp", "SELECT, INSERT, UPDATE, DELETE ON publications")):
        cur.execute("SELECT 1 FROM pg_roles WHERE rolname = %s", (role,))
        if not cur.fetchone():
            cur.execute(f'CREATE ROLE "{role}" LOGIN')
        cur.execute(f'GRANT rds_iam TO "{role}"')
        cur.execute(f'GRANT {grants} TO "{role}"')
    conn.commit()
    conn.close()
    return {"ok": True}


def admin(event):
    """Operator actions, invoked directly (never through the public API). Never leaves a transaction open."""
    action = event["action"]
    if action == "bootstrap":
        return bootstrap(event)
    if action == "lock":
        return lock(float(event["seconds"]))
    conn = common.db()
    try:
        return _admin(action, conn, event)
    finally:
        try:
            conn.rollback()
        except Exception:
            pass


def lock(seconds):
    """Drill fault: what a schema migration that takes a table lock looks like. Own connection, no socket timeout."""
    conn = common.connect(timeout=None)
    try:
        cur = conn.cursor()
        cur.execute("SET statement_timeout = 0")
        cur.execute("LOCK TABLE publications IN ACCESS EXCLUSIVE MODE")
        cur.execute("SELECT pg_sleep(%s)", (seconds,))
        cur.fetchall()
        conn.commit()
    finally:
        conn.close()
    return {"locked_seconds": seconds}


def _admin(action, conn, event):
    cur = conn.cursor()
    if action == "migrate":  # local rig only (superuser); on AWS the schema comes from bootstrap
        cur.execute(open(os.path.join(os.path.dirname(__file__), "schema.sql")).read())
        conn.commit()
        return {"ok": True}
    if action == "dump":  # ids and versions only, for the drill's checker
        cur.execute("SELECT publication_id::text, seq FROM publications")
        rows = cur.fetchall()
        cur.execute("SELECT count(*) FROM tombstones")
        return {"publications": {r[0]: r[1] for r in rows}, "tombstones": cur.fetchone()[0]}
    if action == "truncate":  # drill reset: empty the tables and every object version in the bucket
        cur.execute("TRUNCATE publications, raw_objects, tombstones, ledger")
        conn.commit()
        for page in s3.get_paginator("list_object_versions").paginate(Bucket=BUCKET):
            objs = [{"Key": v["Key"], "VersionId": v["VersionId"]} for v in page.get("Versions", []) + page.get("DeleteMarkers", [])]
            for i in range(0, len(objs), 1000):
                s3.delete_objects(Bucket=BUCKET, Delete={"Objects": objs[i:i + 1000]})
        return {"ok": True}
    if action == "sweep":
        # HMCTS does not notify when a publication expires, so the receiver has to expire it itself.
        days = int(os.environ.get("RETENTION_DAYS_AFTER_DISPLAY_TO", "0"))
        cur.execute("SELECT publication_id::text FROM publications WHERE display_to < now() - make_interval(days => %s)", (days,))
        ids = [r[0] for r in cur.fetchall()]
        for pub in ids:
            delete_publication(cur, pub, "retention period ended")
        conn.commit()
        return {"expired": len(ids)}
    if action == "reconcile":
        # Run after restoring a backup: remove anything that was deleted after the backup was taken.
        removed = 0
        for page in s3.get_paginator("list_objects_v2").paginate(Bucket=BUCKET, Prefix="tombstones/"):
            for obj in page.get("Contents", []):
                pub = obj["Key"].split("/")[-1][:-5]
                cur.execute("SELECT 1 FROM publications WHERE publication_id = %s", (pub,))
                if cur.fetchone():
                    removed += 1
                delete_publication(cur, pub, "replayed after restore")
        conn.commit()
        return {"removed_after_restore": removed}
    if action == "ledger":  # for the daily report: what happened to each accepted request
        ids = list(event.get("req_ids", []))
        rows = {}
        for i in range(0, len(ids), 5000):
            cur.execute("SELECT req_id, outcome, publication_id::text, removal_checked, copies_removed "
                        "FROM ledger WHERE req_id = ANY(%s)", (ids[i:i + 5000],))
            for r in cur.fetchall():
                rows[r[0]] = {"outcome": r[1], "publication_id": r[2], "removal_checked": r[3], "copies_removed": r[4]}
        cur.execute("SELECT count(*) FROM publications")
        held = cur.fetchone()[0]
        in_window = None
        if event.get("from_ns") is not None:  # requests processed for this period, whatever the access log says
            cur.execute("SELECT count(*) FROM ledger WHERE intake_ns >= %s AND intake_ns < %s",
                        (int(event["from_ns"]), int(event["to_ns"])))
            in_window = cur.fetchone()[0]
        return {"rows": rows, "held": held, "ledger_in_period": in_window}
    if action == "replay":  # local rig; on AWS the replay function runs this outside the private network
        return replay()
    if action == "audit":
        # Proof that deletions reached S3: read every object version still stored and report any that
        # carries content for a publication that has been deleted. DELETE requests carry only an id.
        cur.execute("SELECT publication_id::text FROM tombstones")
        gone = {r[0] for r in cur.fetchall()}
        conn.rollback()
        report = {"tombstones": len(gone), "object_versions": 0, "content_versions": 0,
                  "content_left_for_deleted": 0, "examples": []}
        for page in s3.get_paginator("list_object_versions").paginate(Bucket=BUCKET):
            for v in page.get("Versions", []):
                key = v["Key"]
                report["object_versions"] += 1
                if key.startswith("files/"):
                    pub = key.split("/")[1]
                elif key.startswith(("raw/", "rejected/")):
                    rec = json.loads(s3.get_object(Bucket=BUCKET, Key=key, VersionId=v["VersionId"])["Body"].read())
                    if rec["method"] == "DELETE":
                        continue
                    pub = rec.get("publication_id")
                    if not pub:
                        try:
                            meta, _p, _f = common.parse_multipart(rec["content_type"], base64.b64decode(rec["body_b64"]))
                            pub = str(meta["publicationId"])
                        except Exception:
                            continue
                else:
                    continue
                report["content_versions"] += 1
                if pub in gone:
                    report["content_left_for_deleted"] += 1
                    if len(report["examples"]) < 5:
                        report["examples"].append(key)
        return report
    raise ValueError(action)
