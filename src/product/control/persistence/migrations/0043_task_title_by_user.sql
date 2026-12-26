-- Whether the user gave a Task its title in MetaWork: 1, or 0 where the model,
-- the first message or another application did. It decides whose title stays
-- while the shared copy has another one that both sides never agreed on. Null
-- is a Task an earlier version wrote, which did not say.
ALTER TABLE tasks ADD COLUMN title_by_user INTEGER;
ALTER TABLE tasks ADD CONSTRAINT tasks_title_by_user_domain CHECK(
    title_by_user IS NULL OR (typeof(title_by_user)='integer' AND title_by_user IN (0,1)));
