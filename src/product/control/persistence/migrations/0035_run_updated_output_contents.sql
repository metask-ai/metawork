-- What a Run left in each file `updated_output_ids_json` names, in the same
-- order: its size and SHA-256. NULL when the Run updated none, and for every
-- Run recorded before this migration: what those files held was not kept.
ALTER TABLE runs ADD COLUMN updated_output_contents_json TEXT;
