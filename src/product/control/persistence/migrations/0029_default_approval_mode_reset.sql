-- New Tasks start in automatic review again, once.
--
-- Every data directory first published since the SQL history wrote no
-- default mode; read back, it became manual approval, which the next commit
-- wrote out. A person's own choice of manual approval looks the same, so
-- both become automatic review here, with a mode an earlier version left
-- absent. Full access stays, and so does every Task's own mode. A migration
-- runs once: manual approval chosen after it stays.
UPDATE history_state
SET default_approval_mode = 'auto_review'
WHERE singleton = 1
  AND default_permission_profile = 'approval_required'
  AND (default_approval_mode IS NULL OR default_approval_mode = 'manual');
