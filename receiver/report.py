"""Daily completeness report: did everything the source sent arrive, and was every withdrawal carried out?

It compares two records that are written independently:
  the door    the API's access log: one line for every request that reached the API, with its status
  the ledger  one row for every accepted request, written by the worker in the same transaction as the change

Every request the door accepted must have a ledger row, or still be in the queue. Every request the door
turned away may be lost: HMCTS's sender retries three times in about 14 seconds and then stops, and nothing
upstream sends it again. Updates and withdrawals carry the publication id in the URL, so the report names
them. A new list carries its id only in the body, which was never stored, so for those the report gives the
time window to ask the source to send again.

What it cannot see: a request that never reached the API at all (DNS, network, the source itself down).
"""
import datetime
import json
import os
import time
from collections import Counter

WRITE = ("POST", "PUT", "DELETE")
GAP = 120  # seconds: refused new-list attempts further apart than this are reported as separate windows


def publication_from_path(path):
    parts = path.rstrip("/").split("/")
    return parts[-1] if len(parts) >= 2 and parts[-2] == "publications" else None


def build(day, door, ledger, queue, audit, held, ledger_in_period=None):
    """door: [{request_id, t, method, path, status}]; ledger: {request_id: {...}}; queue: {waiting, dead_letter}."""
    door = sorted((r for r in door if r["method"] in WRITE), key=lambda r: r["t"])
    accepted = [r for r in door if 200 <= int(r["status"]) < 300]
    refused = [r for r in door if not 200 <= int(r["status"]) < 300]
    outcomes = Counter(ledger[r["request_id"]]["outcome"] for r in accepted if r["request_id"] in ledger)
    unrecorded = [r["request_id"] for r in accepted if r["request_id"] not in ledger]
    withdrawals = [ledger[r["request_id"]] for r in accepted if ledger.get(r["request_id"], {}).get("outcome") == "withdrawn"]
    unchecked = [w["publication_id"] for w in withdrawals if not w["removal_checked"]]

    # Refused updates and withdrawals: lost unless a later request for the same publication was accepted.
    last_ok = {}
    for r in accepted:
        pub = publication_from_path(r["path"])
        if pub:
            last_ok[pub] = r["t"]
    lost = {}
    for r in refused:
        pub = publication_from_path(r["path"])
        if pub and last_ok.get(pub, -1) < r["t"]:
            lost[pub] = {"publication_id": pub, "kind": "withdrawal" if r["method"] == "DELETE" else "update",
                         "last_refused": iso(r["t"]), "status": int(r["status"])}
    # Refused new lists: id unknown, so report the windows.
    windows = []
    for r in (r for r in refused if r["method"] == "POST"):
        if windows and r["t"] - windows[-1]["to_t"] <= GAP:
            windows[-1]["to_t"] = r["t"]; windows[-1]["attempts"] += 1
        else:
            windows.append({"from_t": r["t"], "to_t": r["t"], "attempts": 1})
    windows = [{"from": iso(w["from_t"]), "to": iso(w["to_t"]), "refused_attempts": w["attempts"]} for w in windows]

    actions = []
    wd = sorted(x["publication_id"] for x in lost.values() if x["kind"] == "withdrawal")
    up = sorted(x["publication_id"] for x in lost.values() if x["kind"] == "update")
    if wd:
        actions.append(f"{len(wd)} withdrawal{'s were' if len(wd) > 1 else ' was'} turned away and never sent again. "
                       f"Until the source resends {'them' if len(wd) > 1 else 'it'} or someone removes "
                       f"{'them' if len(wd) > 1 else 'it'} by hand, these lists stay published here: {', '.join(wd)}")
    if up:
        actions.append(f"{len(up)} update{'s were' if len(up) > 1 else ' was'} turned away and never sent again, so an "
                       f"older version may be shown. Ask the source to resend: {', '.join(up)}")
    for w in windows:
        actions.append(f"{w['refused_attempts']} attempts to send new lists were turned away between {w['from']} and "
                       f"{w['to']}. Some were retries that later got through; the rest are lost. Ask the source to "
                       f"resend what it published in that window.")
    if unchecked:
        actions.append(f"{len(unchecked)} withdrawals could not be confirmed removed from every copy: {', '.join(unchecked[:20])}")
    if unrecorded and not queue["waiting"]:
        actions.append(f"{len(unrecorded)} accepted requests have no record of being processed and the queue is empty: "
                       f"{', '.join(unrecorded[:20])}")
    if queue["dead_letter"]:
        actions.append(f"{queue['dead_letter']} requests failed 100 times and are in the dead-letter queue.")
    # The other direction: requests the worker processed in this period that the access log does not show.
    # Access logs reach CloudWatch minutes late; a gap here means this report is not yet complete.
    log_gap = max(0, (ledger_in_period or 0) - (len(accepted) - len(unrecorded)))
    if log_gap:
        actions.append(f"The access log is missing {log_gap} requests that were processed in this period, so this "
                       f"report is incomplete. Run it again later.")
    if audit.get("content_left_for_deleted"):
        actions.append(f"Storage still holds content for {audit['content_left_for_deleted']} withdrawn lists: "
                       f"{', '.join(audit.get('examples', []))}")

    return {
        "day": day,
        "result": "COMPLETE" if not actions else "ACTION NEEDED",
        "reached_api": len(door), "accepted": len(accepted), "refused": len(refused),
        "refused_by_status": dict(Counter(str(r["status"]) for r in refused)),
        "processed": sum(outcomes.values()), "outcomes": dict(outcomes),
        "withdrawals": len(withdrawals), "withdrawals_checked_removed": len(withdrawals) - len(unchecked),
        "accepted_not_yet_processed": len(unrecorded), "queue": queue,
        "processed_in_period_per_ledger": ledger_in_period, "missing_from_access_log": log_gap,
        "storage_scan": {k: audit.get(k) for k in ("object_versions", "content_left_for_deleted")},
        "lists_held": held,
        "lost_named": sorted(lost.values(), key=lambda x: x["last_refused"]),
        "lost_new_list_windows": windows,
        "actions": actions,
    }


def iso(t):
    return datetime.datetime.fromtimestamp(t, datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")


def text(r):
    o = r["outcomes"]
    n = lambda k: f"{o.get(k, 0):>8,}"
    lines = [
        f"Court list feed: daily completeness report for {r['day']}",
        "",
        f"RESULT: {r['result']}" + (f" ({len(r['actions'])} item{'s' if len(r['actions']) != 1 else ''} below)" if r["actions"] else ""),
        "",
        "From the source",
        f"  Requests that reached us                 {r['reached_api']:>8,}",
        f"  Accepted and stored                      {r['accepted']:>8,}",
        f"  Turned away by us                        {r['refused']:>8,}" + (f"   {r['refused_by_status']}" if r["refused"] else ""),
        "",
        "What happened to the accepted requests",
        f"  New or updated lists applied             {n('applied')}",
        f"  Older versions ignored (newer one held)  {n('superseded')}",
        f"  Withdrawals carried out                  {n('withdrawn')}   every copy removed, checked again: {r['withdrawals_checked_removed']:,}",
        f"  Arrived after a withdrawal, discarded    {n('after_withdrawal')}",
        f"  Unreadable, kept aside for a person      {n('rejected')}",
        f"  Not processed yet                        {r['accepted_not_yet_processed']:>8,}   (queue: {r['queue']['waiting']:,} waiting, {r['queue']['dead_letter']:,} failed)",
        "",
        "Checks",
        f"  Content left for any withdrawn list      {r['storage_scan']['content_left_for_deleted'] or 0:>8,}   (scanned {r['storage_scan']['object_versions'] or 0:,} stored object versions)",
        f"  Lists held now                           {r['lists_held']:>8,}",
    ]
    if r["actions"]:
        lines += ["", "Action needed"] + [f"  - {a}" for a in r["actions"]]
    return "\n".join(lines) + "\n"


def run(day, door, ops, queue, start=None, end=None):
    ids = [r["request_id"] for r in door if r["method"] in WRITE and 200 <= int(r["status"]) < 300]
    ask = {"action": "ledger", "req_ids": ids}
    if start is not None:
        ask.update(from_ns=int(start * 1e9), to_ns=int(end * 1e9))
    led = ops(ask)
    audit = ops({"action": "audit"})
    return build(day, door, led["rows"], queue, audit, led["held"], led.get("ledger_in_period"))


# ---------- on AWS: the door is the API Gateway access log in CloudWatch Logs ----------
def door_from_logs(start, end):
    """Times are the log events' own (millisecond) timestamps; $context.requestTimeEpoch is whole seconds."""
    import boto3
    logs = boto3.client("logs")
    group = os.environ["API_LOG_GROUP"]
    created = next(g["creationTime"] for g in logs.describe_log_groups(logGroupNamePrefix=group)["logGroups"]
                   if g["logGroupName"] == group) / 1000
    start = max(start, created)  # a query may not start before the log group existed (first day after deploy)
    rows, step = [], 3600
    t = start
    while t < end:
        q = logs.start_query(logGroupName=os.environ["API_LOG_GROUP"], startTime=int(t), endTime=int(min(t + step, end)),
                             queryString="fields @timestamp, requestId, method, path, status "
                                         "| filter path like /\\/storefirst\\/publications/ | limit 10000")["queryId"]
        while True:
            res = logs.get_query_results(queryId=q)
            if res["status"] in ("Complete", "Failed", "Cancelled", "Timeout"):
                break
            time.sleep(1)
        if res["status"] != "Complete":
            raise RuntimeError(f"log query {res['status']}")
        if len(res["results"]) >= 10000:
            raise RuntimeError("more than 10,000 requests in an hour: shorten the step")
        for row in res["results"]:
            f = {c["field"]: c["value"] for c in row}
            when = datetime.datetime.strptime(f["@timestamp"], "%Y-%m-%d %H:%M:%S.%f").replace(tzinfo=datetime.timezone.utc)
            rows.append({"request_id": f["requestId"], "t": when.timestamp(), "method": f["method"],
                         "path": f["path"], "status": int(f["status"]) if f["status"].isdigit() else 0})
        t += step
    return rows, start


def handler(event, context=None):
    """Runs daily for the previous UTC day, or for {"from": epoch, "to": epoch}. Writes the report to S3 next
    to the data, logs it, and publishes the number of action items as a metric with an alarm on it."""
    import boto3
    if "from" in event:
        start, end = float(event["from"]), float(event["to"])
        day = f"{iso(start)} to {iso(end)}"
        name = time.strftime("%Y-%m-%dT%H%M", time.gmtime(start))
    else:
        d = datetime.datetime.now(datetime.timezone.utc).date() - datetime.timedelta(days=1)
        start = datetime.datetime(d.year, d.month, d.day, tzinfo=datetime.timezone.utc).timestamp()
        end, day, name = start + 86400, d.isoformat(), d.isoformat()
    lam, sqs = boto3.client("lambda"), boto3.client("sqs")

    def ops(payload):
        out = lam.invoke(FunctionName=os.environ["OPS_FUNCTION"], Payload=json.dumps(payload).encode())
        body = json.loads(out["Payload"].read())
        if out.get("FunctionError"):
            raise RuntimeError(f"ops {payload['action']}: {body}")
        return body

    def depth(url):
        a = sqs.get_queue_attributes(QueueUrl=url, AttributeNames=["ApproximateNumberOfMessages",
                                                                    "ApproximateNumberOfMessagesNotVisible"])["Attributes"]
        return int(a["ApproximateNumberOfMessages"]) + int(a["ApproximateNumberOfMessagesNotVisible"])

    door, log_start = door_from_logs(start, end)
    if log_start > start:
        day += f" (the access log starts at {iso(log_start)})"
    rep = run(day, door, ops,
              {"waiting": depth(os.environ["QUEUE_URL"]), "dead_letter": depth(os.environ["DLQ_URL"])}, log_start, end)
    s3 = boto3.client("s3")
    for ext, body in (("json", json.dumps(rep, indent=1)), ("txt", text(rep))):
        s3.put_object(Bucket=os.environ["RAW_BUCKET"], Key=f"reports/{name}.{ext}", Body=body.encode(),
                      ServerSideEncryption="aws:kms")
    boto3.client("cloudwatch").put_metric_data(Namespace="CourtListFeed", MetricData=[
        {"MetricName": "ReportActionItems", "Value": len(rep["actions"]), "Unit": "Count"}])
    print(text(rep))
    return rep
