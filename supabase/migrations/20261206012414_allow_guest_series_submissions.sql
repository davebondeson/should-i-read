-- Let anonymous readers add one series-book contribution at a time. Series-only
-- submissions count toward the same two distinct books per rolling 24 hours.

CREATE TABLE IF NOT EXISTS private.book_series_contributions (
  series_id text NOT NULL REFERENCES public.book_series(id) ON DELETE CASCADE,
  book_id text NOT NULL REFERENCES public.books(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (series_id, book_id, user_id)
);

ALTER TABLE private.book_series_contributions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.book_series_contributions FROM PUBLIC, anon, authenticated;

CREATE INDEX IF NOT EXISTS book_series_contributions_user_created_idx
  ON private.book_series_contributions (user_id, created_at DESC, book_id);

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
    WHEN EXISTS (SELECT 1 FROM private.book_series_contributions WHERE user_id = (SELECT auth.uid()) AND book_id = p_book_id) THEN true
    ELSE (
      SELECT count(DISTINCT recent.book_id) < 2 FROM (
        SELECT book_id FROM public.category_votes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
        UNION SELECT book_id FROM public.context_notes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
        UNION SELECT book_id FROM public.series_notes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
        UNION SELECT book_id FROM public.book_recommendations WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
        UNION SELECT book_id FROM public.book_genre_votes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
        UNION SELECT book_id FROM private.book_series_contributions WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
      ) recent
    )
  END;
$$;

REVOKE ALL ON FUNCTION private.can_contribute_to_book(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.can_contribute_to_book(text) TO authenticated;

CREATE OR REPLACE FUNCTION private.guest_contributed_book_count()
RETURNS integer
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT count(DISTINCT recent.book_id)::integer
  FROM (
    SELECT book_id FROM public.category_votes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
    UNION SELECT book_id FROM public.context_notes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
    UNION SELECT book_id FROM public.series_notes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
    UNION SELECT book_id FROM public.book_recommendations WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
    UNION SELECT book_id FROM public.book_genre_votes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
    UNION SELECT book_id FROM private.book_series_contributions WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
  ) recent;
$$;

REVOKE ALL ON FUNCTION private.guest_contributed_book_count() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.guest_contributed_book_count() TO authenticated;

CREATE OR REPLACE FUNCTION private.propose_book_series_with_current_book(
  p_series_name text,
  p_current_book jsonb,
  p_current_volume integer,
  p_next_book jsonb DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  caller_id uuid := (SELECT auth.uid());
  current_book_id text := trim(coalesce(p_current_book ->> 'id', ''));
  current_title text := trim(coalesce(p_current_book ->> 'title', ''));
  current_author text := trim(coalesce(p_current_book ->> 'author', ''));
  current_isbn text := nullif(trim(coalesce(p_current_book ->> 'isbn', '')), '');
  existing_contribution boolean := false;
  contribution_inserted integer := 0;
  proposal jsonb;
BEGIN
  IF caller_id IS NULL THEN
    RAISE EXCEPTION 'Complete reader verification to link series books';
  END IF;
  IF (SELECT private.is_current_user_restricted()) THEN
    RAISE EXCEPTION 'This account cannot submit contributions';
  END IF;
  IF jsonb_typeof(p_current_book) <> 'object'
     OR length(current_book_id) NOT BETWEEN 1 AND 200
     OR length(current_title) NOT BETWEEN 1 AND 500
     OR length(current_author) NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION 'Choose a valid current book';
  END IF;
  IF jsonb_typeof(coalesce(p_current_book -> 'subjects', '[]'::jsonb)) <> 'array'
     OR jsonb_array_length(coalesce(p_current_book -> 'subjects', '[]'::jsonb)) > 20
     OR EXISTS (
       SELECT 1 FROM jsonb_array_elements(coalesce(p_current_book -> 'subjects', '[]'::jsonb)) AS subject(value)
       WHERE jsonb_typeof(subject.value) <> 'string'
     ) THEN
    RAISE EXCEPTION 'Book metadata is invalid';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.category_votes WHERE user_id = caller_id AND book_id = current_book_id
    UNION ALL SELECT 1 FROM public.context_notes WHERE user_id = caller_id AND book_id = current_book_id
    UNION ALL SELECT 1 FROM public.series_notes WHERE user_id = caller_id AND book_id = current_book_id
    UNION ALL SELECT 1 FROM public.book_recommendations WHERE user_id = caller_id AND book_id = current_book_id
    UNION ALL SELECT 1 FROM public.book_genre_votes WHERE user_id = caller_id AND book_id = current_book_id
    UNION ALL SELECT 1 FROM private.book_series_contributions WHERE user_id = caller_id AND book_id = current_book_id
  ) INTO existing_contribution;

  IF NOT EXISTS (SELECT 1 FROM public.books b WHERE b.id = current_book_id) THEN
    BEGIN
      INSERT INTO public.books (
        id, title, author, year, isbn, genre, genre_votes, audience, pages,
        cover_url, description, subjects, status, contributor_count
      ) VALUES (
        current_book_id,
        current_title,
        current_author,
        nullif(nullif(p_current_book ->> 'year', ''), 'N/A'),
        current_isbn,
        nullif(p_current_book ->> 'genre', ''),
        '{}'::jsonb,
        coalesce(nullif(p_current_book ->> 'audience', ''), 'Adult'),
        CASE WHEN coalesce(p_current_book ->> 'pages', '') ~ '^[0-9]{1,5}$'
          THEN (p_current_book ->> 'pages')::integer ELSE NULL END,
        nullif(coalesce(p_current_book ->> 'coverUrl', p_current_book ->> 'cover_url'), ''),
        left(nullif(p_current_book ->> 'description', ''), 5000),
        coalesce(ARRAY(
          SELECT left(subject.value, 100)
          FROM jsonb_array_elements_text(coalesce(p_current_book -> 'subjects', '[]'::jsonb)) AS subject(value)
        ), '{}'::text[]),
        'unrated',
        0
      ) ON CONFLICT (id) DO NOTHING;
    EXCEPTION WHEN unique_violation THEN
      INSERT INTO public.books (
        id, title, author, year, isbn, genre, genre_votes, audience, pages,
        cover_url, description, subjects, status, contributor_count
      ) VALUES (
        current_book_id,
        current_title,
        current_author,
        nullif(nullif(p_current_book ->> 'year', ''), 'N/A'),
        NULL,
        nullif(p_current_book ->> 'genre', ''),
        '{}'::jsonb,
        coalesce(nullif(p_current_book ->> 'audience', ''), 'Adult'),
        CASE WHEN coalesce(p_current_book ->> 'pages', '') ~ '^[0-9]{1,5}$'
          THEN (p_current_book ->> 'pages')::integer ELSE NULL END,
        nullif(coalesce(p_current_book ->> 'coverUrl', p_current_book ->> 'cover_url'), ''),
        left(nullif(p_current_book ->> 'description', ''), 5000),
        coalesce(ARRAY(
          SELECT left(subject.value, 100)
          FROM jsonb_array_elements_text(coalesce(p_current_book -> 'subjects', '[]'::jsonb)) AS subject(value)
        ), '{}'::text[]),
        'unrated',
        0
      ) ON CONFLICT (id) DO NOTHING;
    END;
  END IF;

  proposal := public.propose_book_series(
    p_series_name,
    current_book_id,
    p_current_volume,
    p_next_book
  );

  INSERT INTO private.book_series_contributions (series_id, book_id, user_id)
  VALUES (proposal ->> 'series_id', current_book_id, caller_id)
  ON CONFLICT (series_id, book_id, user_id) DO NOTHING;
  GET DIAGNOSTICS contribution_inserted = ROW_COUNT;

  RETURN proposal || jsonb_build_object(
    'current_book_id', current_book_id,
    'guest_book_counted',
      NOT (SELECT private.is_verified_user())
      AND NOT existing_contribution
      AND contribution_inserted > 0
  );
END;
$$;

REVOKE ALL ON FUNCTION private.propose_book_series_with_current_book(text, jsonb, integer, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.propose_book_series_with_current_book(text, jsonb, integer, jsonb) TO authenticated;
GRANT USAGE ON SCHEMA private TO authenticated;

CREATE OR REPLACE FUNCTION public.propose_book_series_with_current_book(
  p_series_name text,
  p_current_book jsonb,
  p_current_volume integer,
  p_next_book jsonb DEFAULT NULL
)
RETURNS jsonb
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.propose_book_series_with_current_book(
    p_series_name,
    p_current_book,
    p_current_volume,
    p_next_book
  );
$$;

REVOKE ALL ON FUNCTION public.propose_book_series_with_current_book(text, jsonb, integer, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.propose_book_series_with_current_book(text, jsonb, integer, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_guest_book_usage()
RETURNS integer
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.guest_contributed_book_count();
$$;

REVOKE ALL ON FUNCTION public.get_guest_book_usage() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_guest_book_usage() TO authenticated;
