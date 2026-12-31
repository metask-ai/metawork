-- Version one more kind of output in runs.outputs_json: `audio`, beside
-- `image`, `video` and `file`. The kind lives inside typed JSON, so this adds
-- no column and changes no constraint; an older binary refuses this database
-- before decoding it. Records written before stay as they are: an audio file
-- recorded then reads as the `file` it was recorded as.
SELECT 1;
