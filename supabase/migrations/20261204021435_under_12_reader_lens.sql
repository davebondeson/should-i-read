-- Keep general ratings intact while allowing a separate under-12 perspective.
ALTER TABLE public.category_votes
  ADD COLUMN IF NOT EXISTS rating_lens text NOT NULL DEFAULT 'general';

ALTER TABLE public.category_votes
  DROP CONSTRAINT IF EXISTS category_votes_book_id_user_id_category_key;

ALTER TABLE public.category_votes
  ADD CONSTRAINT category_votes_rating_lens_check
  CHECK (rating_lens IN ('general', 'under_12'));

ALTER TABLE public.category_votes
  ADD CONSTRAINT category_votes_book_user_category_lens_key
  UNIQUE (book_id, user_id, category, rating_lens);

CREATE INDEX IF NOT EXISTS category_votes_book_lens_category_severity_idx
  ON public.category_votes (book_id, rating_lens, category, severity);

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
SECURITY INVOKER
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
BEGIN
  IF current_user_id IS NULL OR v_book_id IS NULL THEN
    RAISE EXCEPTION 'A reader session and book are required' USING ERRCODE = '42501';
  END IF;

  -- New rows are inserted only once; verified users may then update catalog
  -- metadata. Guests update only genre_votes after their contribution exists.
  BEGIN
    INSERT INTO public.books (
      id, title, author, year, isbn, genre, genre_votes, audience, pages,
      cover_url, description, subjects, status, contributor_count
    ) VALUES (
      v_book_id, p_book ->> 'title', p_book ->> 'author', p_book ->> 'year', book_isbn,
      p_book ->> 'genre', COALESCE(p_book -> 'genre_votes', '{}'::jsonb),
      p_book ->> 'audience', NULLIF(p_book ->> 'pages', '')::integer,
      p_book ->> 'cover_url', p_book ->> 'description',
      ARRAY(SELECT jsonb_array_elements_text(COALESCE(p_book -> 'subjects', '[]'::jsonb))),
      COALESCE(p_book ->> 'status', 'unrated'),
      COALESCE(NULLIF(p_book ->> 'contributor_count', '')::integer, 0)
    ) ON CONFLICT (id) DO NOTHING;
  EXCEPTION WHEN unique_violation THEN
    book_isbn := NULL;
    INSERT INTO public.books (
      id, title, author, year, isbn, genre, genre_votes, audience, pages,
      cover_url, description, subjects, status, contributor_count
    ) VALUES (
      v_book_id, p_book ->> 'title', p_book ->> 'author', p_book ->> 'year', NULL,
      p_book ->> 'genre', COALESCE(p_book -> 'genre_votes', '{}'::jsonb),
      p_book ->> 'audience', NULLIF(p_book ->> 'pages', '')::integer,
      p_book ->> 'cover_url', p_book ->> 'description',
      ARRAY(SELECT jsonb_array_elements_text(COALESCE(p_book -> 'subjects', '[]'::jsonb))),
      COALESCE(p_book ->> 'status', 'unrated'),
      COALESCE(NULLIF(p_book ->> 'contributor_count', '')::integer, 0)
    ) ON CONFLICT (id) DO NOTHING;
  END;

  IF book_isbn IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.books b WHERE b.isbn = book_isbn AND b.id <> v_book_id
  ) THEN
    book_isbn := NULL;
  END IF;

  IF (SELECT private.is_verified_user()) THEN
    UPDATE public.books SET
      title = p_book ->> 'title', author = p_book ->> 'author', year = p_book ->> 'year',
      isbn = book_isbn, genre = p_book ->> 'genre',
      genre_votes = COALESCE(p_book -> 'genre_votes', '{}'::jsonb),
      audience = p_book ->> 'audience', pages = NULLIF(p_book ->> 'pages', '')::integer,
      cover_url = p_book ->> 'cover_url', description = p_book ->> 'description',
      subjects = ARRAY(SELECT jsonb_array_elements_text(COALESCE(p_book -> 'subjects', '[]'::jsonb))),
      status = COALESCE(p_book ->> 'status', 'unrated'),
      contributor_count = COALESCE(NULLIF(p_book ->> 'contributor_count', '')::integer, 0)
    WHERE id = v_book_id;
  END IF;

  FOR item IN SELECT value FROM jsonb_array_elements(COALESCE(p_votes, '[]'::jsonb)) LOOP
    INSERT INTO public.category_votes (book_id, user_id, category, severity, rating_lens)
    VALUES (
      v_book_id, current_user_id, item ->> 'category', item ->> 'severity',
      COALESCE(NULLIF(item ->> 'rating_lens', ''), 'general')
    )
    ON CONFLICT (book_id, user_id, category, rating_lens)
    DO UPDATE SET severity = EXCLUDED.severity;
  END LOOP;

  FOR item IN SELECT value FROM jsonb_array_elements(COALESCE(p_deleted_note_ids, '[]'::jsonb)) LOOP
    DELETE FROM public.context_notes WHERE id = (item #>> '{}')::uuid;
  END LOOP;

  FOR item IN SELECT value FROM jsonb_array_elements(COALESCE(p_updated_notes, '[]'::jsonb)) LOOP
    UPDATE public.context_notes
    SET note_text = item ->> 'text', spoiler = COALESCE((item ->> 'spoiler')::boolean, false)
    WHERE id = (item ->> 'noteId')::uuid;
  END LOOP;

  FOR item IN SELECT value FROM jsonb_array_elements(COALESCE(p_notes, '[]'::jsonb)) LOOP
    INSERT INTO public.context_notes (book_id, user_id, category, note_text, spoiler)
    VALUES (v_book_id, current_user_id, item ->> 'category', item ->> 'note_text',
            COALESCE((item ->> 'spoiler')::boolean, false))
    RETURNING id INTO inserted_id;
    inserted_note_ids := inserted_note_ids || jsonb_build_array(inserted_id);
  END LOOP;

  IF p_series_note IS NOT NULL AND p_series_note <> 'null'::jsonb THEN
    INSERT INTO public.series_notes (book_id, user_id, note_text, spoiler)
    VALUES (v_book_id, current_user_id, p_series_note ->> 'note_text',
            COALESCE((p_series_note ->> 'spoiler')::boolean, false))
    RETURNING id INTO inserted_series_id;
  END IF;

  IF p_recommendation IS NOT NULL AND p_recommendation <> 'null'::jsonb THEN
    INSERT INTO public.book_recommendations (
      book_id, user_id, recommended_book_id, recommended_title,
      recommended_author, recommended_cover_url, reason
    ) VALUES (
      v_book_id, current_user_id, p_recommendation ->> 'recommended_book_id',
      p_recommendation ->> 'recommended_title', p_recommendation ->> 'recommended_author',
      p_recommendation ->> 'recommended_cover_url', p_recommendation ->> 'reason'
    ) RETURNING id INTO inserted_recommendation_id;
  END IF;

  IF NOT (SELECT private.is_verified_user()) THEN
    UPDATE public.books SET
      genre = p_book ->> 'genre',
      genre_votes = COALESCE(p_book -> 'genre_votes', '{}'::jsonb)
    WHERE id = v_book_id;
  END IF;

  RETURN jsonb_build_object(
    'note_ids', inserted_note_ids,
    'series_note_id', inserted_series_id,
    'recommendation_id', inserted_recommendation_id
  );
END;
$$;

