-- Allow moderation actions to record the removal of a context note.
ALTER TABLE public.moderation_actions
  DROP CONSTRAINT IF EXISTS moderation_actions_action_check;

ALTER TABLE public.moderation_actions
  ADD CONSTRAINT moderation_actions_action_check
  CHECK (action IN ('report_status', 'restrict_user', 'unrestrict_user', 'remove_context_note'));

-- The moderation feed is ordered by creation time across these contribution tables.
CREATE INDEX IF NOT EXISTS context_notes_created_at_idx
  ON public.context_notes (created_at DESC);
CREATE INDEX IF NOT EXISTS series_notes_created_at_idx
  ON public.series_notes (created_at DESC);
CREATE INDEX IF NOT EXISTS book_recommendations_created_at_idx
  ON public.book_recommendations (created_at DESC);
CREATE INDEX IF NOT EXISTS category_votes_created_at_idx
  ON public.category_votes (created_at DESC);

-- The moderation service can remove notes after a human review.
GRANT DELETE ON TABLE public.context_notes TO service_role;
