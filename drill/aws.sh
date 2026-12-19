#!/bin/bash
# AWS drill. Usage: drill/aws.sh up | bootstrap | run <inapp|storefirst> <none|db-restart|migration-lock|bad-release|intake-down> | ops '<json>' | replay | report <from> <to> | down
# Region: London by default. In an account that cannot use London, set REGION and ALLOW_NON_UK=1 (synthetic data only).
set -euo pipefail
cd "$(dirname "$0")/.."
REGION=${REGION:-eu-west-2}; ALLOW=${ALLOW_NON_UK:-0}
TFV=(-var "region=$REGION" -var "allow_non_uk_region=$([ "$ALLOW" = 1 ] && echo true || echo false)")
export AWS_REGION=$REGION AWS_DEFAULT_REGION=$REGION
o() { terraform -chdir=infra output -raw "$1"; }
fn() { terraform -chdir=infra output -json functions | python3 -c "import json,sys;print(json.load(sys.stdin)['$1'])"; }
ops() { # invoke the ops function synchronously, print its JSON result
  local f; f=$(mktemp); aws lambda invoke --function-name "$(fn ops)" --cli-binary-format raw-in-base64-out \
    --cli-read-timeout 310 --payload "$1" "$f" >/dev/null; cat "$f"; rm -f "$f"; }
report() { local f; f=$(mktemp); aws lambda invoke --function-name "$(fn report)" --cli-binary-format raw-in-base64-out \
    --cli-read-timeout 910 --payload "{\"from\":$1,\"to\":$2}" "$f" >/dev/null
  python3 -c "import json,sys;sys.path.insert(0,'receiver');import report as r;x=json.load(open(sys.argv[1]));print(json.dumps({'report':x,'text':r.text(x)}))" "$f"; rm -f "$f"; }
queue_depth() { aws sqs get-queue-attributes --queue-url "$(o queue_url)" \
  --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
  --query 'Attributes.[ApproximateNumberOfMessages,ApproximateNumberOfMessagesNotVisible]' --output text | awk '{print $1+$2}'; }

case "$1" in
up)
  bash infra/build.sh
  terraform -chdir=infra init -input=false >/dev/null
  terraform -chdir=infra apply -input=false -auto-approve "${TFV[@]}" ;;
bootstrap)
  SECRET=$(aws secretsmanager get-secret-value --secret-id "$(o db_master_secret_arn)" --query SecretString --output text)
  P=$(mktemp); chmod 600 "$P"
  python3 -c "import json,sys;s=json.loads(sys.argv[1]);print(json.dumps({'action':'bootstrap','master_user':s['username'],'master_password':s['password']}))" "$SECRET" > "$P"
  f=$(mktemp); aws lambda invoke --function-name "$(fn ops)" --cli-binary-format raw-in-base64-out --payload "fileb://$P" "$f" >/dev/null
  rm -f "$P"; cat "$f"; echo; rm -f "$f" ;;
run)
  R=$2; F=$3; SECONDS_=${DRILL_SECONDS:-600}; AT=${FAULT_AT:-120}; LEN=${FAULT_SECONDS:-60}
  OUT=results-raw/aws/$R-$F; rm -rf "$OUT"; mkdir -p "$OUT"; FAULT_PID=
  python3 drill/gen_schedule.py --seconds "$SECONDS_" --rate "${RATE:-2}" --seed "${SEED:-1}" > "$OUT/schedule"
  ops '{"action":"truncate"}' >/dev/null
  BASE=$(o base_url); RUN_START=$(date +%s)
  [ "$F" = none ] || ( sleep "$AT"; date -u +%FT%TZ > "$OUT/fault-start"
    case "$F" in
      db-restart)
        aws rds reboot-db-instance --db-instance-identifier "$(o db_identifier)" >/dev/null
        sleep 5; aws rds wait db-instance-available --db-instance-identifier "$(o db_identifier)" ;;
      migration-lock)
        aws lambda invoke --function-name "$(fn ops)" --invocation-type Event --cli-binary-format raw-in-base64-out \
          --payload "{\"action\":\"lock\",\"seconds\":$LEN}" /dev/null >/dev/null; sleep "$LEN" ;;
      bad-release)
        # A release that fails on import: the processing function for each design. The intake of the
        # store-first design is a separate, rarely changed function, so it is not part of this release.
        T=$([ "$R" = inapp ] && fn inapp || fn worker)
        B=$(mktemp -d); cp -r infra/.build/fn/. "$B/"; echo 'raise ImportError("bad release")' >> "$B/common.py"
        python3 -c "import shutil,sys;shutil.make_archive(sys.argv[1],'zip',sys.argv[2])" "$B.bad" "$B"
        aws lambda update-function-code --function-name "$T" --zip-file "fileb://$B.bad.zip" >/dev/null
        aws lambda wait function-updated-v2 --function-name "$T"; sleep "$LEN"
        aws lambda update-function-code --function-name "$T" --zip-file fileb://infra/.build/fn.zip >/dev/null
        aws lambda wait function-updated-v2 --function-name "$T"; rm -rf "$B" "$B.bad.zip" ;;
      intake-down)
        # The store-first intake cannot run (here: its concurrency set to zero, as when the account's Lambda
        # limit is used up). Nothing is stored, so the sender's retries are all that is left.
        aws lambda put-function-concurrency --function-name "$(fn intake)" --reserved-concurrent-executions 0 >/dev/null
        sleep "$LEN"
        aws lambda delete-function-concurrency --function-name "$(fn intake)" ;;
    esac; date -u +%FT%TZ > "$OUT/fault-end" ) &
  FAULT_PID=$!
  DESTINATION_URL=$BASE/$R/publications TOKEN_URL=$(o token_url) CLIENT_ID=$(o client_id) CLIENT_SECRET=$(o client_secret) \
    SCOPE=feed/write THREADS=${THREADS:-512} SCHEDULE=$OUT/schedule RESULTS=$OUT/sender bash sender/run.sh | tail -2
  if [ -n "${FAULT_PID:-}" ] && ! wait "$FAULT_PID"; then echo "FAULT STEP FAILED: this run is not valid" >&2; exit 1; fi
  wait
  if [ "$R" = storefirst ]; then  # wait for the queue to drain (up to 15 minutes)
    for _ in $(seq 180); do [ "$(queue_depth)" = 0 ] && break; sleep 5; done; sleep 10
  else sleep 10; fi
  ops '{"action":"dump"}' > "$OUT/dump.json"
  python3 drill/verify.py "$OUT/schedule" "$OUT/dump.json" "$OUT/sender" | tee "$OUT/result.json"
  if [ "$R" = storefirst ]; then echo -n "audit: "; ops '{"action":"audit"}' | tee "$OUT/audit.json"; echo
    sleep 300  # access log delivery to CloudWatch Logs (the report says so if it is still incomplete)
    report "$RUN_START" "$(date +%s)" > "$OUT/report.json"
    python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['text'],end='')" "$OUT/report.json" | tee "$OUT/report.txt"
    echo -n "report vs truth: "; python3 drill/check_report.py "$OUT/schedule" "$OUT/dump.json" "$OUT/sender" "$OUT/report.json" | tee "$OUT/report-check.json"
  fi ;;
report)  # the daily report for a time range (epoch seconds); the schedule runs it daily for the day before
  report "$2" "$3" ;;
ops)  # e.g. drill/aws.sh ops '{"action":"sweep"}'
  ops "$2"; echo ;;
replay)  # after a restore and a reconcile: re-queue every stored request
  f=$(mktemp); aws lambda invoke --function-name "$(fn replay)" --cli-read-timeout 310 "$f" >/dev/null; cat "$f"; echo; rm -f "$f" ;;
down)
  terraform -chdir=infra destroy -input=false -auto-approve "${TFV[@]}" ;;
esac
