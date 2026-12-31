-- Version one more field of an answered permission request:
-- task_ui_history.payload gains `tool_order`, the order of the call it asked
-- about, once that call was reported. It lives inside typed JSON, so this
-- adds no column and changes no constraint; an older binary refuses this
-- database before decoding it. Records written before name no call.
SELECT 1;
