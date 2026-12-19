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
