-- The gateway's video and audio jobs a Run was not given the files of: which
-- tool's each is, the gateway's name for it, when it was submitted and whether
-- anything may still come of it. NULL when there is none, and for every Run
-- recorded before this migration: their jobs were not kept.
ALTER TABLE runs ADD COLUMN media_jobs_json TEXT;
