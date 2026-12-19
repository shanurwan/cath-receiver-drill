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
```

Rules that make it safe to retry, reorder and replay:

- **Store first.** The intake only writes the raw request to S3 and queues a pointer. A broken worker or a
  down database delays processing; it does not turn the source away.
- **Newest wins.** A write applies only if it was accepted later than the version already held.
- **Withdrawn stays withdrawn.** A deletion writes a tombstone (the id only) to the database and to S3,
  then removes the row, its search copy, and *every version* of every raw object for that publication
  (the bucket is versioned, so a plain delete would leave the old version behind).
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
| **total** | **$23.03** |

At ten times the volume it is about $55. The database is most of the cost at any volume this feed reaches.

## Run it

Local, needs Docker (the first sender build takes a few minutes):

```bash
bash sender/build.sh               # HMCTS's sender at a pinned commit + the harness
bash drill/local.sh up
bash drill/local.sh run inapp db-restart
bash drill/local.sh run storefirst db-restart
DRILL_SECONDS=240 FAULT_AT=60 bash drill/local.sh run storefirst restore-backup
bash drill/local.sh down
```

AWS (about $1 for an hour of drills; `down` removes everything):

```bash
bash drill/aws.sh up && bash drill/aws.sh bootstrap
bash drill/aws.sh run storefirst db-restart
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
