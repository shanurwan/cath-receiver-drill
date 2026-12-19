# cath-receiver-drill

A receiver for HMCTS's court list feed, and a drill that measures what a receiver loses when something
on its side breaks. The drill drives the receivers with **HMCTS's own sender code**, unmodified.

Licensed third parties get court and tribunal lists pushed to them by the Court and Tribunal Hearings
service (CaTH): `POST` for a new publication, `PUT` for a replacement, `DELETE` when one is withdrawn
([API requirements](https://www.gov.uk/government/publications/hmcts-third-party-courts-and-tribunals-data-licence/court-and-tribunal-hearings-service-application-programming-interface-api-requirements)).
The sender is open source ([hmcts/pip-publication-services](https://github.com/hmcts/pip-publication-services)).
Two facts from its code shape everything here:

1. **It gives up after about 14 seconds.** `ThirdPartyApiService` retries a failed request 3 times with
   exponential backoff from 2 s (`error-handling` in `application.yaml`), then logs the failure and moves on.
   Measured with the real classes: median 14 s from first attempt to giving up, 9–21 s with jitter.
2. **Nothing sends it again.** The caller, `PublicationService.sendThirdPartySubscription` in
   [hmcts/pip-account-management](https://github.com/hmcts/pip-account-management), makes one call and logs
   any error. There is no outbox or re-send job.

So if the receiver cannot take a request for more than about 14 seconds (a database restart, a migration
holding a lock, a bad release), the court lists sent in that window never arrive, updates are lost,
and withdrawn lists stay published. Nobody is told.

This repository measures that loss, shows a design that avoids it for every fault on the receiver's side
except the intake itself, and adds a [daily completeness report](#daily-completeness-report) that names
what was lost when even that fails.

## Results

Synthetic court lists, about 2 events a second (new, replaced, withdrawn), one 60-second fault per run.
"Lost" counts publications whose final state is wrong: never arrived, old version kept, or withdrawal missed.

**AWS** (API Gateway, Lambda, SQS, S3, RDS PostgreSQL; the sender ran in Malaysia, the receiver in Sydney):

| Fault (60 s) | In-app receiver | Store-first receiver |
|---|---|---|
| none (189 publications) | 0 lost | 0 lost |
| RDS reboot (435) | 0 lost: the database was down 15 s, inside the retry window; slowest request 20 s | 0 lost; slowest request 3 s |
| migration holding a table lock for 62 s (435) | **391 lost**; the feed was refused for 4 minutes | 0 lost |
| bad release, 60 s (435) | **57 lost** (37 never arrived, 17 old version, 3 withdrawals missed) | 0 lost |

**A one-minute lock, four minutes of lost court lists.** While the table was locked, each waiting request
held a Lambda container, so Lambda started more (up to 89 at once), each with its own database connection.
The `db.t4g.micro` ran out of connection slots (`53300 sorry, too many clients already`) and kept
refusing the feed for 3 minutes after the lock ended; of 483 requests sent in that time, 3 arrived.
The store-first worker is capped at 5 concurrent copies, so the database never sees more than 5 of its
connections. RDS Proxy would have stopped the connection storm, but not the loss during the lock itself.
How many sends HMCTS runs at once is not public: the harness sends each event on its own thread, which
feeds the storm; with one send at a time it would be smaller, and the lists sent during the lock would
still be lost.

The reboot result is the useful kind of good news: a 15-second outage fits inside the sender's
9–21 s retry window, with seconds to spare at best. Anything that takes the receiver away for longer
loses data, as the lock and the bad release show.

Replay was also run on the live AWS stack after the last run: 570 stored requests re-queued, drained in
about 10 seconds, and the data was still exact (435 of 435). So replay is safe to run at any time, not
only after a restore.

**Local rig** (Docker, same code, 270 publications per run, every fault a full 60 seconds):

| Fault (60 s) | In-app receiver | Store-first receiver |
|---|---|---|
| database restart | 62 lost (41 never arrived, 19 old version, 2 withdrawals missed) | 0 lost |
| migration holding a table lock | 42 lost | 0 lost |
| bad release | 62 lost | 0 lost |

**Restoring a backup** (local, 345 publications). A backup taken one minute into the run was restored
over the live database at the end:

| Step | Result |
|---|---|
| restore the backup | 8 withdrawn publications are back; 231 missing, 56 on an old version |
| reconcile against the deletion records | the 8 withdrawn publications are removed again |
| replay the 448 stored requests | 345 of 345 correct |

After every store-first run, an audit reads every object version left in S3 and checks none still
holds content for a withdrawn publication. Every run: 0.

The counts for every run, the sender's timings and each audit are in [results/](results/).

## Daily completeness report

Store-first protects everything after the intake. It cannot protect the intake itself: if that fails
(a bad release of it, the account's Lambda limit used up, S3 or SQS unavailable), the sender gives up
after 14 seconds and nothing upstream tells anyone. So every day the receiver checks itself, and says
in plain words what was lost and what to ask the source to resend.

It compares two records written independently:

- **the door:** the API's access log, one line for every request that reached the API, with its status;
- **the ledger:** one row for every accepted request, written by the worker in the same transaction as the
  change. Every withdrawal is checked as it happens: after removing every copy, the worker looks for each
  copy again and records whether any is left.

Every accepted request must have a ledger row (or still be queued). Every refused request may be lost.
Updates and withdrawals carry the publication id in the URL, so the report names them, unless a later
request for the same publication got through. A new list carries its id only in the body, which was never
stored, so for those the report gives the time window to ask the source to resend. On top of that it scans
every stored object version for content of withdrawn publications.

**Tested against the truth.** [drill/check_report.py](drill/check_report.py) scores each report against
the schedule, what the receiver holds, and the sender's own record of what it gave up on:

| Fault (60 s) | Publications wrong at the end | Named by id in the report | New lists inside the reported window | Missed by the report | False alarms |
|---|---|---|---|---|---|
| intake down, AWS (846 publications) | 57 (42 never arrived, 11 old version, 4 withdrawals missed) | 15 | 42 | 0 | 0 |
| intake down, local (345 publications) | 56 (34 never arrived, 19 old version, 3 withdrawals missed) | 22 | 34 | 0 | 0 |
| none, AWS (237) and local (345) | 0; report says COMPLETE | 0 | | 0 | 0 |
| database restart, migration lock, bad release of the worker (local, 270 each) | 0; report says COMPLETE | 0 | | 0 | 0 |

The report from the local intake-down run, as an operator would read it (ids shortened):

```
Court list feed: daily completeness report for local run

RESULT: ACTION NEEDED (3 items below)

From the source
  Requests that reached us                      783
  Accepted and stored                           379
  Turned away by us                             404   {'503': 404}

What happened to the accepted requests
  New or updated lists applied                  368
  Older versions ignored (newer one held)         0
  Withdrawals carried out                        11   every copy removed, checked again: 11
  Arrived after a withdrawal, discarded           0
  Unreadable, kept aside for a person             0
  Not processed yet                               0   (queue: 0 waiting, 0 failed)

Checks
  Content left for any withdrawn list             0   (scanned 383 stored object versions)
  Lists held now                                300

Action needed
  - 3 withdrawals were turned away and never sent again. Until the source resends them or someone
    removes them by hand, these lists stay published here: 237475e1…, 732902f4…, eacc110e…
  - 19 updates were turned away and never sent again, so an older version may be shown. Ask the source
    to resend: 0445d656…, 18ae013e…, 1d95389b…, …
  - 263 attempts to send new lists were turned away between 2026-12-19 20:46:40 UTC and 2026-12-19
    20:47:38 UTC. Some were retries that later got through; the rest are lost. Ask the source to resend
    what it published in that window.
```

On AWS the report is its own function, run daily for the day before. It reads the API Gateway access log
with CloudWatch Logs Insights and asks the ops function for the ledger, writes the report next to the data
in S3, and publishes the number of action items as a metric with an alarm on it.

On AWS the intake was taken away by setting its concurrency to zero for 60 seconds (20:16:27–20:17:30 UTC);
the window the report gave for lost new lists was 20:16:28–20:17:30. The report also checks the other
direction: if the ledger holds processed requests the access log does not show yet, it says the report is
incomplete. That matters: two minutes after a run, 10 of 297 access log lines had not yet reached
CloudWatch. The daily run starts 75 minutes after midnight.

What it cannot see: a request that never reached the API at all (DNS, the network, the source itself down).

## Design

```
CaTH sender ──OAuth token──▶ Cognito (client credentials, the flow the sender implements)
    │
    ▼ POST / PUT / DELETE
API Gateway (JWT, scope feed/write)
    ├─ /inapp/…       ▶ Lambda ─▶ PostgreSQL                 the obvious design, for comparison
    └─ /storefirst/…  ▶ intake Lambda ─▶ S3 (raw request, KMS) ─▶ SQS ─▶ worker Lambda ─▶ PostgreSQL
                         no database, no parsing,                  14-day queue, retries,
                         answers 202                               at most 5 at once, dead-letter after 100 tries

replay Lambda (outside the private network: S3 list + SQS send only) re-queues stored requests
report Lambda (daily): API access log + ledger (through the ops function) ─▶ report in S3, metric, alarm
```

Rules that make it safe to retry, reorder and replay:

- **Store first.** The intake only writes the raw request to S3 and queues a pointer. A broken worker or a
  down database delays processing; it does not turn the source away.
- **Newest wins.** A write applies only if it was accepted later than the version already held.
- **Withdrawn stays withdrawn.** A deletion writes a tombstone (the id only) to the database and to S3,
  then removes the row, its search copy, and *every version* of every raw object for that publication
  (the bucket is versioned, so a plain delete would leave the old version behind), then looks for each
  copy again and records the result in the ledger.
- **Restore, then reconcile, then replay.** After restoring a backup, `reconcile` removes anything
  withdrawn since the backup before the data is served; `replay` re-queues the stored requests.
- **Expiry is the receiver's job.** CaTH does not notify when a publication expires. A daily `sweep`
  removes publications past `display_to` plus the retention period.

## Data location and security

- **UK only.** Terraform refuses any region except London (`eu-west-2`). The escape hatch
  (`allow_non_uk_region`) exists only because the drill's AWS account is limited to Sydney; it was used
  with synthetic data only.
- **Checked on every plan.** CI plans the stack in London against an AWS emulator and runs
  [policy/plan.rego](policy/plan.rego) on the plan. The checks support four Cyber Essentials control areas:
  firewalls (no internet or NAT gateway, no open ingress, no function URLs), secure configuration
  (encryption with KMS, TLS forced, public access blocked, lifecycle on old versions), access control
  (a token on every route, no wildcard IAM actions, IAM database sign-in), patching (supported runtimes,
  automatic minor upgrades). A plan outside the UK must fail, and CI checks that it does.
  Cyber Essentials Plus certifies an organisation, not a Terraform plan; these checks cover only the
  technical part of the controls for this one service.
- **No stored database passwords.** The functions sign in to PostgreSQL with 15-minute IAM tokens. The
  master password stays in Secrets Manager and is used once, by an operator, to create the roles.
- **Private network.** The database and worker sit in private subnets with no route to the internet; S3
  is reached through a gateway endpoint limited to this bucket.

## Cost

London on-demand prices (AWS Price List API, December 2026), 12,000 updates a day, no free tiers
subtracted ([drill/cost.py](drill/cost.py)):

| | per month |
|---|---|
| RDS PostgreSQL db.t4g.micro + 20 GB gp3 | $15.80 |
| S3 requests and storage | $2.19 |
| Cognito tokens (one an hour, as the sender caches them) | $1.62 |
| KMS key | $1.00 |
| SQS, Lambda, API Gateway | $1.62 |
| Secrets Manager, CloudWatch alarms | $0.80 |
| API access log (about 0.1 GB a month into CloudWatch Logs) and the daily report that queries it | under $0.10 |
| **total** | **about $23.10** |

At ten times the volume it is about $55. The database is most of the cost at any volume this feed reaches.

## Run it

Local, needs Docker (the first sender build takes a few minutes):

```bash
bash sender/build.sh               # HMCTS's sender at a pinned commit + the harness
bash drill/local.sh up
bash drill/local.sh run inapp db-restart
bash drill/local.sh run storefirst db-restart
DRILL_SECONDS=240 FAULT_AT=60 bash drill/local.sh run storefirst restore-backup
DRILL_SECONDS=240 FAULT_AT=60 bash drill/local.sh run storefirst intake-down   # prints the report and its score
bash drill/local.sh down
```

AWS (about $1 for an hour of drills; `down` removes everything):

```bash
bash drill/aws.sh up && bash drill/aws.sh bootstrap
bash drill/aws.sh run storefirst db-restart
bash drill/aws.sh run storefirst intake-down
bash drill/aws.sh report "$(date -d '1 hour ago' +%s)" "$(date +%s)"
bash drill/aws.sh ops '{"action":"audit"}'
bash drill/aws.sh ops '{"action":"reconcile"}' && bash drill/aws.sh replay   # after restoring a backup
bash drill/aws.sh down
```

## What is real and what is not

- **Real:** HMCTS's `ThirdPartyApiService`, `ThirdPartyOauthService` and `ThirdPartyTokenCachingService`
  at commit `d00b3d0`, with their retry settings. [sender/harness/Harness.java](sender/harness/Harness.java)
  replaces only the edges: Azure Key Vault (secrets from the environment) and the Redis token cache
  (an in-memory map). The AWS faults are real: an RDS reboot, a table lock, a deployed broken package.
- **Not real:** the court lists are synthetic JSON, and the drill rate is far above the real feed's
  average to get enough events into each fault window. How often HMCTS calls the sender, and how many
  calls run at once, is not public; the harness sends each event on its own thread.
- **Not seen:** the Data Sharing Agreement that comes with a licence is not published. Retention periods
  and any extra conditions in it would change the settings here, not the design.
