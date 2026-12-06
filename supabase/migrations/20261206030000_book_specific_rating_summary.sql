-- Keep server-rendered book pages limited to one book's public rating aggregates.
-- Cover the foreign keys currently reported by the database advisor.
CREATE INDEX IF NOT EXISTS book_series_contributions_book_id_idx
  ON private.book_series_contributions (book_id);
CREATE INDEX IF NOT EXISTS book_series_confirmations_user_id_idx
  ON public.book_series_confirmations (user_id);
CREATE INDEX IF NOT EXISTS context_notes_moderation_hidden_by_idx
  ON public.context_notes (moderation_hidden_by);
CREATE INDEX IF NOT EXISTS reporter_email_outbox_moderator_id_idx
  ON public.reporter_email_outbox (moderator_id);
CREATE INDEX IF NOT EXISTS reporter_email_outbox_reporter_user_id_idx
  ON public.reporter_email_outbox (reporter_user_id);
CREATE INDEX IF NOT EXISTS series_notes_moderation_hidden_by_idx
  ON public.series_notes (moderation_hidden_by);

CREATE OR REPLACE FUNCTION public.get_public_rating_summary(p_book_id text)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  WITH grouped AS (
    SELECT book_id, category, rating_lens, severity, count(*)::integer AS vote_count
    FROM public.category_votes
    WHERE book_id = p_book_id
    GROUP BY book_id, category, rating_lens, severity
  ), readers AS (
    SELECT book_id, rating_lens, count(DISTINCT user_id)::integer AS reader_count
    FROM public.category_votes
    WHERE book_id = p_book_id
    GROUP BY book_id, rating_lens
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'book_id', g.book_id,
    'category', g.category,
    'rating_lens', g.rating_lens,
    'severity', g.severity,
    'vote_count', g.vote_count,
    'reader_count', r.reader_count,
    'my_severity', own.severity
  )), '[]'::jsonb)
  FROM grouped g
  JOIN readers r USING (book_id, rating_lens)
  LEFT JOIN public.category_votes own
    ON own.book_id = g.book_id
   AND own.category = g.category
   AND own.rating_lens = g.rating_lens
   AND own.user_id = (SELECT auth.uid());
$$;

REVOKE ALL ON FUNCTION public.get_public_rating_summary(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_rating_summary(text) TO anon, authenticated;
