#!/bin/bash
# Local drill: HMCTS's sender against both receivers, with faults. Usage: drill/local.sh up|down|run <receiver> <fault>
#   receiver: inapp | storefirst        fault: none | db-restart | migration-lock | bad-release | intake-down | restore-backup
set -euo pipefail
cd "$(dirname "$0")/.."
C="docker compose -f drill/local-compose.yml -p cathdrill"
B=http://127.0.0.1:58080
AWSL="docker run --rm --network host -e AWS_ACCESS_KEY_ID=test -e AWS_SECRET_ACCESS_KEY=test -e AWS_DEFAULT_REGION=eu-west-2 amazon/aws-cli --endpoint-url http://127.0.0.1:55000"
admin() { curl -fsS -X POST $B/admin -d "$1"; }
case "$1" in
up)
  $C up -d --build
  sleep 4
  $AWSL s3api create-bucket --bucket drill-raw --create-bucket-configuration LocationConstraint=eu-west-2 >/dev/null
  $AWSL s3api put-bucket-versioning --bucket drill-raw --versioning-configuration Status=Enabled
  $AWSL sqs create-queue --queue-name drill-intake --attributes VisibilityTimeout=10 >/dev/null
  until admin '{"action":"migrate"}' >/dev/null 2>&1; do sleep 1; done; echo up ;;
down) $C down -v ;;
run)
  R=$2; F=$3; SECONDS_=${DRILL_SECONDS:-180}; AT=${FAULT_AT:-40}; LEN=${FAULT_SECONDS:-60}
  OUT=results-raw/local/$R-$F; rm -rf "$OUT"; mkdir -p "$OUT"
  python3 drill/gen_schedule.py --seconds "$SECONDS_" --rate "${RATE:-2}" > "$OUT/schedule"
  $AWSL sqs purge-queue --queue-url http://127.0.0.1:55000/000000000000/drill-intake 2>/dev/null || true
  admin '{"action":"truncate"}' >/dev/null
  [ "$F" = none ] || ( sleep "$AT"
    case "$F" in
      db-restart) $C stop db >/dev/null 2>&1; sleep "$LEN"; $C start db >/dev/null 2>&1 ;;
      migration-lock) admin "{\"action\":\"lock\",\"seconds\":$LEN}" >/dev/null ;;
      restore-backup) # back up the database now; after the run, restore it over the live one
                   docker exec cathdrill-db-1 pg_dump -U postgres -Fc -t publications -t raw_objects -t tombstones feed > "$OUT/backup.dump" ;;
      bad-release) curl -fsS -X POST $B/fault -d '{"bad_release":true}' >/dev/null; sleep "$LEN"
                   curl -fsS -X POST $B/fault -d '{"bad_release":false}' >/dev/null ;;
      intake-down) # the store-first intake itself fails: nothing is stored, so the sender's retries are all that is left
                   curl -fsS -X POST $B/fault -d '{"intake_down":true}' >/dev/null; sleep "$LEN"
                   curl -fsS -X POST $B/fault -d '{"intake_down":false}' >/dev/null ;;
    esac ) &
  DESTINATION_URL=$B/$R/publications TOKEN_URL=$B/oauth2/token CLIENT_ID=drill-client CLIENT_SECRET=drill-secret \
    SCOPE=feed/write THREADS=${THREADS:-512} SCHEDULE=$OUT/schedule RESULTS=$OUT/sender bash sender/run.sh | tail -2
  wait
  if [ "$R" = storefirst ]; then  # wait for the queue to drain
    for _ in $(seq 120); do
      n=$($AWSL sqs get-queue-attributes --queue-url http://127.0.0.1:55000/000000000000/drill-intake \
          --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
          --query 'Attributes.[ApproximateNumberOfMessages,ApproximateNumberOfMessagesNotVisible]' --output text | awk '{print $1+$2}')
      [ "$n" = 0 ] && break; sleep 5; done
  fi
  sleep "${SETTLE:-10}"
  admin '{"action":"dump"}' > "$OUT/dump.json"
  python3 drill/verify.py "$OUT/schedule" "$OUT/dump.json" "$OUT/sender" | tee "$OUT/result.json"
  if [ "$F" = restore-backup ]; then
    docker exec -i cathdrill-db-1 pg_restore -U postgres -d feed --clean --if-exists < "$OUT/backup.dump"
    admin '{"action":"dump"}' > "$OUT/dump-restored.json"
    echo -n "after restore:   "; python3 drill/verify.py "$OUT/schedule" "$OUT/dump-restored.json" | tee "$OUT/result-restored.json"
    echo -n "reconcile:       "; admin '{"action":"reconcile"}' | tee "$OUT/reconcile.json"; echo
    admin '{"action":"dump"}' > "$OUT/dump-reconciled.json"
    echo -n "after reconcile: "; python3 drill/verify.py "$OUT/schedule" "$OUT/dump-reconciled.json" | tee "$OUT/result-reconciled.json"
    echo -n "replay:          "; admin '{"action":"replay"}' | tee "$OUT/replay.json"; echo
    for _ in $(seq 120); do
      n=$($AWSL sqs get-queue-attributes --queue-url http://127.0.0.1:55000/000000000000/drill-intake \
          --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
          --query 'Attributes.[ApproximateNumberOfMessages,ApproximateNumberOfMessagesNotVisible]' --output text | awk '{print $1+$2}')
      [ "$n" = 0 ] && break; sleep 3; done; sleep 5
    admin '{"action":"dump"}' > "$OUT/dump-replayed.json"
    echo -n "after replay:    "; python3 drill/verify.py "$OUT/schedule" "$OUT/dump-replayed.json" | tee "$OUT/result-replayed.json"
  fi
  if [ "$R" = storefirst ]; then echo -n "audit: "; admin '{"action":"audit"}' | tee "$OUT/audit.json"; echo
    curl -fsS -X POST $B/report > "$OUT/report.json"
    python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['text'],end='')" "$OUT/report.json" | tee "$OUT/report.txt"
    echo -n "report vs truth: "; python3 drill/check_report.py "$OUT/schedule" "$OUT/dump.json" "$OUT/sender" "$OUT/report.json" | tee "$OUT/report-check.json"
  fi ;;
esac
