ALTER TABLE public.moderation_flagged_notes
  ADD COLUMN flagged_count integer
  GENERATED ALWAYS AS (cardinality(flagged_terms)) STORED;

CREATE INDEX moderation_flagged_notes_top_idx
  ON public.moderation_flagged_notes (flagged_count DESC, scanned_at DESC);
