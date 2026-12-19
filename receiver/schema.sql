-- One row per live publication. "search" stands in for a search index: it is a second copy of the
-- content, so a deletion has to remove it too (it does, because it is a column of the same row).
CREATE TABLE IF NOT EXISTS publications (
    publication_id uuid PRIMARY KEY,
    list_type      text,
    location_name  text,
    content_date   timestamp,
    sensitivity    text,
    language       text,
    display_from   timestamp,
    display_to     timestamp,
    payload        jsonb,
    file_key       text,
    seq            bigint,          -- from the synthetic payload; lets the drill tell versions apart
    intake_ns      bigint NOT NULL, -- when the request was accepted; newer wins
    req_id         text NOT NULL,
    search         tsvector GENERATED ALWAYS AS (
        to_tsvector('english', coalesce(location_name, '') || ' ' || coalesce(payload::text, ''))) STORED
);
CREATE INDEX IF NOT EXISTS publications_search ON publications USING gin (search);
CREATE INDEX IF NOT EXISTS publications_display_to ON publications (display_to);

-- Every raw request object kept in S3 for a publication, so a deletion can find and remove them.
CREATE TABLE IF NOT EXISTS raw_objects (
    s3_key         text PRIMARY KEY,
    publication_id uuid NOT NULL
);
CREATE INDEX IF NOT EXISTS raw_objects_pub ON raw_objects (publication_id);

-- A publication that was deleted stays deleted: late retries and restored backups are checked against this.
-- Holds the id only, no court data.
CREATE TABLE IF NOT EXISTS tombstones (
    publication_id uuid PRIMARY KEY,
    deleted_at     timestamptz NOT NULL DEFAULT now(),
    reason         text NOT NULL,
    req_id         text
);

-- What the worker did with every accepted request, written in the same transaction as the change itself.
-- The daily report compares it with the API's access log. Ids and outcomes only, no court data.
CREATE TABLE IF NOT EXISTS ledger (
    req_id          text PRIMARY KEY,   -- the API's request id, also in its access log
    intake_ns       bigint NOT NULL,
    method          text NOT NULL,
    publication_id  uuid,
    outcome         text NOT NULL,      -- applied | superseded | after_withdrawal | withdrawn | rejected
    removal_checked boolean,            -- withdrawals: every stored copy was looked for again and is gone
    copies_removed  integer,
    processed_at    timestamptz NOT NULL DEFAULT now()
);
