-- Keep community reads anonymous and compact, expose private contribution
-- records only to their owner, and narrow client write permissions.

ALTER TABLE public.category_votes
  ADD CONSTRAINT category_votes_category_check
    CHECK (category IN ('violence', 'sex', 'profanity', 'substances', 'intense')),
  ADD CONSTRAINT category_votes_severity_check
    CHECK (severity IN ('None', 'Mild', 'Moderate', 'Severe'));

ALTER TABLE public.context_notes
  ADD CONSTRAINT context_notes_category_check
    CHECK (category IN ('violence', 'sex', 'profanity', 'substances', 'intense')),
  ADD CONSTRAINT context_notes_text_check
    CHECK (length(btrim(note_text)) BETWEEN 1 AND 1000);

CREATE TABLE private.book_genre_vote_seeds (
  book_id text PRIMARY KEY REFERENCES public.books(id) ON DELETE CASCADE,
  legacy_votes jsonb NOT NULL DEFAULT '{}'::jsonb
);
REVOKE ALL ON private.book_genre_vote_seeds FROM PUBLIC, anon, authenticated, service_role;
INSERT INTO private.book_genre_vote_seeds (book_id, legacy_votes)
SELECT id, coalesce(genre_votes, '{}'::jsonb) FROM public.books;

CREATE TABLE public.book_genre_votes (
  book_id text NOT NULL REFERENCES public.books(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  genre text NOT NULL CHECK (length(btrim(genre)) BETWEEN 1 AND 80),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (book_id, user_id)
);
CREATE INDEX book_genre_votes_user_created_idx ON public.book_genre_votes (user_id, created_at DESC);
ALTER TABLE public.book_genre_votes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.book_genre_votes FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.book_genre_votes TO service_role;

CREATE OR REPLACE FUNCTION public.get_public_rating_summary()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  WITH grouped AS (
    SELECT book_id, category, rating_lens, severity, count(*)::integer AS vote_count
    FROM public.category_votes
    GROUP BY book_id, category, rating_lens, severity
  ), readers AS (
    SELECT book_id, rating_lens, count(DISTINCT user_id)::integer AS reader_count
    FROM public.category_votes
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

CREATE OR REPLACE FUNCTION public.get_my_contribution_rows()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  owner_id uuid := (SELECT auth.uid());
BEGIN
  IF owner_id IS NULL THEN
    RAISE EXCEPTION 'Sign in to view your contributions' USING ERRCODE = '42501';
  END IF;

  RETURN jsonb_build_object(
    'votes', coalesce((SELECT jsonb_agg(to_jsonb(v) - 'user_id') FROM public.category_votes v WHERE v.user_id = owner_id), '[]'::jsonb),
    'context_notes', coalesce((SELECT jsonb_agg(to_jsonb(n) - 'user_id') FROM public.context_notes n WHERE n.user_id = owner_id), '[]'::jsonb),
    'series_notes', coalesce((SELECT jsonb_agg(to_jsonb(n) - 'user_id') FROM public.series_notes n WHERE n.user_id = owner_id), '[]'::jsonb),
    'book_recommendations', coalesce((SELECT jsonb_agg(to_jsonb(r) - 'user_id') FROM public.book_recommendations r WHERE r.user_id = owner_id), '[]'::jsonb),
    'genre_votes', coalesce((SELECT jsonb_agg(to_jsonb(g) - 'user_id') FROM public.book_genre_votes g WHERE g.user_id = owner_id), '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_public_rating_summary() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_rating_summary() TO anon, authenticated;
REVOKE ALL ON FUNCTION public.get_my_contribution_rows() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_contribution_rows() TO authenticated;

-- Ratings and note authors are not publicly identifiable. The public can read
-- the content needed for book pages; private owner data comes through the RPC.
REVOKE SELECT ON public.category_votes FROM anon, authenticated;
REVOKE SELECT ON public.context_notes FROM anon, authenticated;
REVOKE SELECT ON public.series_notes FROM anon, authenticated;
REVOKE SELECT ON public.book_recommendations FROM anon, authenticated;
GRANT SELECT (id, book_id, category, note_text, spoiler, upvotes, created_at) ON public.context_notes TO anon, authenticated;
GRANT SELECT (id, book_id, note_text, spoiler, upvotes, created_at) ON public.series_notes TO anon, authenticated;
GRANT SELECT (id, book_id, recommended_book_id, recommended_title, recommended_author, recommended_cover_url, reason, reader_lens, upvotes, created_at) ON public.book_recommendations TO anon, authenticated;

-- Keep vote and note upvote identities private while allowing signed-in users
-- to retrieve only their own selections.
REVOKE SELECT ON public.note_upvotes FROM anon, authenticated;
REVOKE SELECT ON public.series_note_upvotes FROM anon, authenticated;
REVOKE SELECT ON public.recommendation_upvotes FROM anon, authenticated;
GRANT SELECT (note_id) ON public.note_upvotes TO authenticated;
GRANT SELECT (series_note_id) ON public.series_note_upvotes TO authenticated;
GRANT SELECT (recommendation_id) ON public.recommendation_upvotes TO authenticated;
GRANT SELECT (user_id) ON public.note_upvotes, public.series_note_upvotes, public.recommendation_upvotes TO authenticated;
DROP POLICY IF EXISTS "note_upvotes_select_public" ON public.note_upvotes;
DROP POLICY IF EXISTS "Anyone can read note upvotes" ON public.note_upvotes;
CREATE POLICY note_upvotes_select_own ON public.note_upvotes
  FOR SELECT TO authenticated USING (user_id = (SELECT auth.uid()));
DROP POLICY IF EXISTS "series_note_upvotes_select_public" ON public.series_note_upvotes;
DROP POLICY IF EXISTS "Anyone can read series note upvotes" ON public.series_note_upvotes;
CREATE POLICY series_note_upvotes_select_own ON public.series_note_upvotes
  FOR SELECT TO authenticated USING (user_id = (SELECT auth.uid()));
DROP POLICY IF EXISTS "recommendation_upvotes_select_public" ON public.recommendation_upvotes;
DROP POLICY IF EXISTS "Anyone can read recommendation upvotes" ON public.recommendation_upvotes;
CREATE POLICY recommendation_upvotes_select_own ON public.recommendation_upvotes
  FOR SELECT TO authenticated USING (user_id = (SELECT auth.uid()));

-- Browsers may edit only the synopsis and genre tally. Catalog identity and
-- derived rating state are no longer editable through the public API.
REVOKE INSERT, UPDATE ON public.books FROM anon, authenticated;
GRANT UPDATE (description) ON public.books TO authenticated;

CREATE OR REPLACE FUNCTION private.can_contribute_to_book(p_book_id text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN (SELECT auth.uid()) IS NULL THEN false
    WHEN (SELECT private.is_current_user_restricted()) THEN false
    WHEN (SELECT private.is_verified_user()) THEN true
    WHEN EXISTS (SELECT 1 FROM public.category_votes WHERE user_id = (SELECT auth.uid()) AND book_id = p_book_id) THEN true
    WHEN EXISTS (SELECT 1 FROM public.context_notes WHERE user_id = (SELECT auth.uid()) AND book_id = p_book_id) THEN true
    WHEN EXISTS (SELECT 1 FROM public.series_notes WHERE user_id = (SELECT auth.uid()) AND book_id = p_book_id) THEN true
    WHEN EXISTS (SELECT 1 FROM public.book_recommendations WHERE user_id = (SELECT auth.uid()) AND book_id = p_book_id) THEN true
    WHEN EXISTS (SELECT 1 FROM public.book_genre_votes WHERE user_id = (SELECT auth.uid()) AND book_id = p_book_id) THEN true
    ELSE (
      SELECT count(DISTINCT recent.book_id) < 2 FROM (
        SELECT book_id FROM public.category_votes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
        UNION SELECT book_id FROM public.context_notes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
        UNION SELECT book_id FROM public.series_notes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
        UNION SELECT book_id FROM public.book_recommendations WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
        UNION SELECT book_id FROM public.book_genre_votes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
      ) recent
    )
  END;
$$;
REVOKE ALL ON FUNCTION private.can_contribute_to_book(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.can_contribute_to_book(text) TO authenticated;

CREATE OR REPLACE FUNCTION public.submit_rating(
  p_book jsonb,
  p_votes jsonb DEFAULT '[]'::jsonb,
  p_notes jsonb DEFAULT '[]'::jsonb,
  p_updated_notes jsonb DEFAULT '[]'::jsonb,
  p_deleted_note_ids jsonb DEFAULT '[]'::jsonb,
  p_series_note jsonb DEFAULT NULL,
  p_recommendation jsonb DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_user_id uuid := (SELECT auth.uid());
  v_book_id text := p_book ->> 'id';
  book_isbn text := NULLIF(p_book ->> 'isbn', '');
  item jsonb;
  inserted_id uuid;
  inserted_note_ids jsonb := '[]'::jsonb;
  inserted_series_id uuid := NULL;
  inserted_recommendation_id uuid := NULL;
  book_exists boolean;
BEGIN
  IF current_user_id IS NULL OR jsonb_typeof(p_book) <> 'object'
     OR v_book_id IS NULL OR length(v_book_id) > 200
     OR length(btrim(coalesce(p_book ->> 'title', ''))) NOT BETWEEN 1 AND 500
     OR length(btrim(coalesce(p_book ->> 'author', ''))) NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION 'A reader session and valid book details are required' USING ERRCODE = '22023';
  END IF;
  IF (SELECT private.is_current_user_restricted()) THEN
    RAISE EXCEPTION 'This account cannot submit contributions' USING ERRCODE = '42501';
  END IF;
  IF jsonb_typeof(coalesce(p_votes, '[]'::jsonb)) <> 'array'
     OR jsonb_typeof(coalesce(p_notes, '[]'::jsonb)) <> 'array'
     OR jsonb_typeof(coalesce(p_updated_notes, '[]'::jsonb)) <> 'array'
     OR jsonb_typeof(coalesce(p_deleted_note_ids, '[]'::jsonb)) <> 'array' THEN
    RAISE EXCEPTION 'Contribution data is invalid' USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(coalesce(p_votes, '[]'::jsonb)) = 0
     AND jsonb_array_length(coalesce(p_notes, '[]'::jsonb)) = 0
     AND coalesce(p_series_note, 'null'::jsonb) = 'null'::jsonb
     AND coalesce(p_recommendation, 'null'::jsonb) = 'null'::jsonb
     AND nullif(btrim(coalesce(p_book ->> 'genre_vote', '')), '') IS NULL
     AND jsonb_array_length(coalesce(p_updated_notes, '[]'::jsonb)) = 0
     AND jsonb_array_length(coalesce(p_deleted_note_ids, '[]'::jsonb)) = 0 THEN
    RAISE EXCEPTION 'Add a rating or note before submitting' USING ERRCODE = '22023';
  END IF;

  FOR item IN SELECT value FROM jsonb_array_elements(coalesce(p_votes, '[]'::jsonb)) LOOP
    IF item ->> 'category' NOT IN ('violence', 'sex', 'profanity', 'substances', 'intense')
       OR item ->> 'severity' NOT IN ('None', 'Mild', 'Moderate', 'Severe')
       OR coalesce(nullif(item ->> 'rating_lens', ''), 'general') NOT IN ('general', 'under_12') THEN
      RAISE EXCEPTION 'A rating category or level is invalid' USING ERRCODE = '22023';
    END IF;
  END LOOP;
  FOR item IN SELECT value FROM jsonb_array_elements(coalesce(p_notes, '[]'::jsonb)) LOOP
    IF item ->> 'category' NOT IN ('violence', 'sex', 'profanity', 'substances', 'intense')
       OR length(btrim(coalesce(item ->> 'note_text', ''))) NOT BETWEEN 1 AND 1000 THEN
      RAISE EXCEPTION 'A context note is invalid or too long' USING ERRCODE = '22023';
    END IF;
  END LOOP;
  IF p_series_note IS NOT NULL AND p_series_note <> 'null'::jsonb
     AND length(btrim(coalesce(p_series_note ->> 'note_text', ''))) NOT BETWEEN 1 AND 1000 THEN
    RAISE EXCEPTION 'A series note is invalid or too long' USING ERRCODE = '22023';
  END IF;
  IF p_recommendation IS NOT NULL AND p_recommendation <> 'null'::jsonb
     AND (length(btrim(coalesce(p_recommendation ->> 'recommended_title', ''))) NOT BETWEEN 1 AND 500
       OR length(coalesce(p_recommendation ->> 'reason', '')) > 1000
       OR coalesce(nullif(p_recommendation ->> 'reader_lens', ''), 'general') NOT IN ('general', 'under_12')) THEN
    RAISE EXCEPTION 'A book suggestion is invalid' USING ERRCODE = '22023';
  END IF;
  IF nullif(btrim(coalesce(p_book ->> 'genre_vote', '')), '') IS NOT NULL
     AND btrim(p_book ->> 'genre_vote') NOT IN (
       'Fantasy', 'Science Fiction', 'Mystery & Thriller', 'Romance', 'Horror',
       'Historical Fiction', 'Literary & General Fiction', 'Young Adult',
       'Middle Grade & Children''s', 'Biography & Memoir', 'History & Nonfiction',
       'Self-Help & Business', 'Graphic Novels & Comics', 'Poetry & Drama'
     ) THEN
    RAISE EXCEPTION 'A genre selection is invalid' USING ERRCODE = '22023';
  END IF;

  IF NOT (SELECT private.is_verified_user()) THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(current_user_id::text, 0));
    IF NOT private.can_contribute_to_book(v_book_id) THEN
      RAISE EXCEPTION 'Guest readers may contribute to two books per rolling 24 hours' USING ERRCODE = '42501';
    END IF;
  END IF;

  SELECT EXISTS (SELECT 1 FROM public.books WHERE id = v_book_id) INTO book_exists;
  IF NOT book_exists THEN
    IF jsonb_array_length(coalesce(p_votes, '[]'::jsonb)) = 0
       AND jsonb_array_length(coalesce(p_notes, '[]'::jsonb)) = 0
       AND coalesce(p_series_note, 'null'::jsonb) = 'null'::jsonb
       AND coalesce(p_recommendation, 'null'::jsonb) = 'null'::jsonb THEN
      RAISE EXCEPTION 'A new book needs a rating or note' USING ERRCODE = '22023';
    END IF;
    IF NOT private.can_contribute_to_book(v_book_id) THEN
      RAISE EXCEPTION 'Guest readers may contribute to two books per rolling 24 hours' USING ERRCODE = '42501';
    END IF;

    BEGIN
      INSERT INTO public.books (
        id, title, author, year, isbn, genre, genre_votes, audience, pages,
        cover_url, description, subjects, status, contributor_count
      ) VALUES (
        v_book_id, btrim(p_book ->> 'title'), btrim(p_book ->> 'author'), p_book ->> 'year', book_isbn,
        p_book ->> 'genre', '{}'::jsonb, p_book ->> 'audience', nullif(p_book ->> 'pages', '')::integer,
        p_book ->> 'cover_url', p_book ->> 'description',
        ARRAY(SELECT jsonb_array_elements_text(coalesce(p_book -> 'subjects', '[]'::jsonb))),
        'unrated', 0
      );
    EXCEPTION WHEN unique_violation THEN
      INSERT INTO public.books (
        id, title, author, year, isbn, genre, genre_votes, audience, pages,
        cover_url, description, subjects, status, contributor_count
      ) VALUES (
        v_book_id, btrim(p_book ->> 'title'), btrim(p_book ->> 'author'), p_book ->> 'year', NULL,
        p_book ->> 'genre', '{}'::jsonb, p_book ->> 'audience', nullif(p_book ->> 'pages', '')::integer,
        p_book ->> 'cover_url', p_book ->> 'description',
        ARRAY(SELECT jsonb_array_elements_text(coalesce(p_book -> 'subjects', '[]'::jsonb))),
        'unrated', 0
      );
    END;
  END IF;

  FOR item IN SELECT value FROM jsonb_array_elements(coalesce(p_votes, '[]'::jsonb)) LOOP
    INSERT INTO public.category_votes (book_id, user_id, category, severity, rating_lens)
    VALUES (v_book_id, current_user_id, item ->> 'category', item ->> 'severity', coalesce(nullif(item ->> 'rating_lens', ''), 'general'))
    ON CONFLICT (book_id, user_id, category, rating_lens) DO UPDATE SET severity = EXCLUDED.severity;
  END LOOP;

  FOR item IN SELECT value FROM jsonb_array_elements(coalesce(p_deleted_note_ids, '[]'::jsonb)) LOOP
    DELETE FROM public.context_notes WHERE id = (item #>> '{}')::uuid AND user_id = current_user_id AND book_id = v_book_id;
  END LOOP;
  FOR item IN SELECT value FROM jsonb_array_elements(coalesce(p_updated_notes, '[]'::jsonb)) LOOP
    UPDATE public.context_notes
    SET note_text = btrim(item ->> 'text'), spoiler = coalesce((item ->> 'spoiler')::boolean, false)
    WHERE id = (item ->> 'noteId')::uuid AND user_id = current_user_id AND book_id = v_book_id
      AND length(btrim(coalesce(item ->> 'text', ''))) BETWEEN 1 AND 1000;
  END LOOP;
  FOR item IN SELECT value FROM jsonb_array_elements(coalesce(p_notes, '[]'::jsonb)) LOOP
    INSERT INTO public.context_notes (book_id, user_id, category, note_text, spoiler)
    VALUES (v_book_id, current_user_id, item ->> 'category', btrim(item ->> 'note_text'), coalesce((item ->> 'spoiler')::boolean, false))
    RETURNING id INTO inserted_id;
    inserted_note_ids := inserted_note_ids || jsonb_build_array(inserted_id);
  END LOOP;

  IF p_series_note IS NOT NULL AND p_series_note <> 'null'::jsonb THEN
    INSERT INTO public.series_notes (book_id, user_id, note_text, spoiler)
    VALUES (v_book_id, current_user_id, btrim(p_series_note ->> 'note_text'), coalesce((p_series_note ->> 'spoiler')::boolean, false))
    RETURNING id INTO inserted_series_id;
  END IF;
  IF p_recommendation IS NOT NULL AND p_recommendation <> 'null'::jsonb THEN
    INSERT INTO public.book_recommendations (
      book_id, user_id, recommended_book_id, recommended_title,
      recommended_author, recommended_cover_url, reason, reader_lens
    ) VALUES (
      v_book_id, current_user_id, p_recommendation ->> 'recommended_book_id',
      btrim(p_recommendation ->> 'recommended_title'), p_recommendation ->> 'recommended_author',
      p_recommendation ->> 'recommended_cover_url', nullif(p_recommendation ->> 'reason', ''),
      coalesce(nullif(p_recommendation ->> 'reader_lens', ''), 'general')
    ) RETURNING id INTO inserted_recommendation_id;
  END IF;

  IF nullif(btrim(coalesce(p_book ->> 'genre_vote', '')), '') IS NOT NULL THEN
    INSERT INTO public.book_genre_votes (book_id, user_id, genre)
    VALUES (v_book_id, current_user_id, btrim(p_book ->> 'genre_vote'))
    ON CONFLICT (book_id, user_id) DO UPDATE
      SET genre = EXCLUDED.genre, updated_at = now();

    WITH combined_votes AS (
      SELECT seed.key AS genre, seed.value::integer AS vote_count
      FROM private.book_genre_vote_seeds legacy, jsonb_each_text(coalesce(legacy.legacy_votes, '{}'::jsonb)) seed
      WHERE legacy.book_id = v_book_id
      UNION ALL
      SELECT gv.genre, count(*)::integer
      FROM public.book_genre_votes gv WHERE gv.book_id = v_book_id GROUP BY gv.genre
    ), totals AS (
      SELECT genre, sum(vote_count)::integer AS vote_count FROM combined_votes GROUP BY genre
    )
    UPDATE public.books b SET
      genre_votes = coalesce((SELECT jsonb_object_agg(t.genre, t.vote_count) FROM totals t), '{}'::jsonb),
      genre = coalesce((SELECT t.genre FROM totals t ORDER BY t.vote_count DESC, t.genre LIMIT 1), b.genre)
    WHERE b.id = v_book_id;
  END IF;

  RETURN jsonb_build_object('note_ids', inserted_note_ids, 'series_note_id', inserted_series_id, 'recommendation_id', inserted_recommendation_id);
END;
$$;

REVOKE EXECUTE ON FUNCTION public.submit_rating(jsonb, jsonb, jsonb, jsonb, jsonb, jsonb, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_rating(jsonb, jsonb, jsonb, jsonb, jsonb, jsonb, jsonb) TO authenticated;

CREATE INDEX IF NOT EXISTS book_reports_assigned_to_idx ON public.book_reports (assigned_to);
CREATE INDEX IF NOT EXISTS book_reports_reporter_id_idx ON public.book_reports (reporter_id);
CREATE INDEX IF NOT EXISTS moderation_actions_moderator_id_idx ON public.moderation_actions (moderator_id);
CREATE INDEX IF NOT EXISTS moderation_actions_report_id_idx ON public.moderation_actions (report_id);
CREATE INDEX IF NOT EXISTS moderation_actions_target_user_id_idx ON public.moderation_actions (target_user_id);
CREATE INDEX IF NOT EXISTS user_restrictions_created_by_idx ON public.user_restrictions (created_by);
CREATE INDEX IF NOT EXISTS user_restrictions_revoked_by_idx ON public.user_restrictions (revoked_by);
CREATE INDEX IF NOT EXISTS category_votes_public_summary_idx ON public.category_votes (book_id, category, rating_lens, severity);
