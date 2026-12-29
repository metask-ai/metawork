-- Version the output record in runs.outputs_json: an output a later turn
-- renamed keeps the name it had until then, and which Run took it away. The
-- key lives inside typed JSON, so this adds no column; an older binary refuses
-- this database before decoding it. Records written before have no such key
-- and read as never renamed; none is rewritten.
SELECT 1;
