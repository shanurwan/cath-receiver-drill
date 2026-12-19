"""Receiver A, "in-app": the obvious way. The request handler writes to the database before it answers.

If the database is restarting, locked by a migration, or the code has a bug, the request fails, and the
sender's short retry window is all the time there is.
"""
import common


def handler(event, context=None):
    try:
        req = common.from_apigw(event)
        method = req["method"]
        if method == "GET":
            return common.respond(200, {"status": "ok"})
        conn = common.db()
        cur = conn.cursor()
        if method == "DELETE":
            cur.execute("DELETE FROM publications WHERE publication_id = %s", (common.check_id(req["publication_id"]),))
        elif method in ("POST", "PUT"):
            meta, payload, _file = common.parse_multipart(req["content_type"], req["body"])
            if method == "PUT":
                meta["publicationId"] = common.check_id(req["publication_id"])
            cur.execute(common.UPSERT, common.upsert_params(meta, payload, None, req["intake_ns"], req["req_id"]))
        else:
            return common.respond(405)
        conn.commit()
        return common.respond(200)
    except common.BadRequest as e:
        return common.respond(400, {"error": str(e)})
    except Exception as e:  # database down, locked, or a bug: the sender sees a 5xx
        print("ERROR", type(e).__name__, e)
        try:
            common.db().rollback()
        except Exception:
            pass
        return common.respond(500, {"error": type(e).__name__})
