-- Reader-suggested series links. Existing curated series remain confirmed;
-- new reader-created links need one independent reader confirmation.
ALTER TABLE public.book_series
  ADD COLUMN IF NOT EXISTS is_confirmed boolean NOT NULL DEFAULT true;

CREATE UNIQUE INDEX IF NOT EXISTS book_series_name_ci_uidx
  ON public.book_series (lower(trim(name)));

CREATE TABLE IF NOT EXISTS public.book_series_confirmations (
  series_id text NOT NULL REFERENCES public.book_series(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (series_id, user_id)
);

ALTER TABLE public.book_series_confirmations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.book_series_confirmations FROM PUBLIC, anon, authenticated;

DROP FUNCTION IF EXISTS public.get_public_book_series(text);

CREATE OR REPLACE FUNCTION public.get_public_book_series(p_book_id text)
RETURNS TABLE (
  series_id text,
  series_name text,
  volume_number smallint,
  book_id text,
  book_title text,
  book_author text,
  is_confirmed boolean,
  confirmation_count integer
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT s.id, s.name, member.volume_number, b.id, b.title, b.author,
         s.is_confirmed,
         count(c.user_id)::integer
  FROM public.book_series_books AS current_member
  JOIN public.book_series AS s ON s.id = current_member.series_id
  JOIN public.book_series_books AS member ON member.series_id = s.id
  JOIN public.books AS b ON b.id = member.book_id
  LEFT JOIN public.book_series_confirmations AS c ON c.series_id = s.id
  WHERE current_member.book_id = p_book_id
  GROUP BY s.id, s.name, member.volume_number, b.id, b.title, b.author, s.is_confirmed
  ORDER BY s.name, member.volume_number;
$$;

REVOKE ALL ON FUNCTION public.get_public_book_series(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_book_series(text) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.propose_book_series(
  p_series_name text,
  p_current_book_id text,
  p_current_volume integer,
  p_next_book jsonb DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  caller_id uuid := auth.uid();
  clean_name text := trim(coalesce(p_series_name, ''));
  series_key text;
  series_confirmed boolean;
  next_id text;
  next_title text;
  next_author text;
  next_isbn text;
  next_volume integer := coalesce(p_current_volume, 1) + 1;
  confirmations integer;
BEGIN
  IF caller_id IS NULL THEN
    RAISE EXCEPTION 'Sign in or complete verification to link series books';
  END IF;
  IF (SELECT private.is_current_user_restricted()) THEN
    RAISE EXCEPTION 'This account cannot submit contributions';
  END IF;
  IF length(clean_name) NOT BETWEEN 1 AND 120 THEN
    RAISE EXCEPTION 'Enter a series name up to 120 characters';
  END IF;
  IF p_current_volume NOT BETWEEN 1 AND 999 THEN
    RAISE EXCEPTION 'Book number must be between 1 and 999';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.books b WHERE b.id = p_current_book_id) THEN
    RAISE EXCEPTION 'Save the book rating before linking the series';
  END IF;
  IF NOT (SELECT private.is_verified_user()) THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(caller_id::text, 0));
    IF NOT (SELECT private.can_contribute_to_book(p_current_book_id)) THEN
      RAISE EXCEPTION 'Guest readers may contribute to two books per rolling 24 hours';
    END IF;
  END IF;

  SELECT s.id, s.is_confirmed INTO series_key, series_confirmed
  FROM public.book_series s
  WHERE lower(trim(s.name)) = lower(clean_name)
  FOR UPDATE;

  IF series_key IS NULL THEN
    series_key := 'reader-' || substr(md5(lower(clean_name)), 1, 24);
    INSERT INTO public.book_series (id, name, is_confirmed)
    VALUES (series_key, clean_name, false)
    ON CONFLICT (id) DO NOTHING;
    SELECT s.id, s.is_confirmed INTO series_key, series_confirmed
    FROM public.book_series s
    WHERE lower(trim(s.name)) = lower(clean_name)
    FOR UPDATE;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.book_series_books m
    WHERE m.series_id = series_key AND m.volume_number = p_current_volume
      AND m.book_id <> p_current_book_id
  ) THEN
    RAISE EXCEPTION 'That book number is already linked to another title';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.book_series_books m
    WHERE m.series_id = series_key AND m.book_id = p_current_book_id
      AND m.volume_number <> p_current_volume
  ) THEN
    RAISE EXCEPTION 'This book is already linked at a different number';
  END IF;

  IF p_next_book IS NOT NULL THEN
    next_title := trim(coalesce(p_next_book ->> 'title', ''));
    next_author := trim(coalesce(p_next_book ->> 'author', ''));
    next_isbn := nullif(trim(coalesce(p_next_book ->> 'isbn', '')), '');
    next_id := nullif(trim(coalesce(p_next_book ->> 'id', '')), '');
    IF length(next_title) NOT BETWEEN 1 AND 500 OR length(next_author) NOT BETWEEN 1 AND 500 OR length(next_id) > 200 OR next_id IS NULL THEN
      RAISE EXCEPTION 'Choose a valid next book from catalog search';
    END IF;
    IF jsonb_typeof(coalesce(p_next_book -> 'subjects', '[]'::jsonb)) <> 'array'
       OR jsonb_array_length(coalesce(p_next_book -> 'subjects', '[]'::jsonb)) > 20 THEN
      RAISE EXCEPTION 'Book metadata is invalid';
    END IF;
    SELECT b.id INTO next_id FROM public.books b
    WHERE (next_isbn IS NOT NULL AND b.isbn = next_isbn)
       OR (lower(b.title) = lower(next_title) AND lower(b.author) = lower(next_author))
    ORDER BY (b.isbn = next_isbn) DESC NULLS LAST
    LIMIT 1;
    IF next_id IS NULL THEN
      next_id := trim(coalesce(p_next_book ->> 'id', ''));
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.book_series_books m
      WHERE m.series_id = series_key AND m.volume_number = next_volume
        AND m.book_id <> next_id
    ) THEN
      RAISE EXCEPTION 'Book % already has a different next title linked', next_volume;
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.book_series_books m
      WHERE m.series_id = series_key AND m.book_id = next_id
        AND m.volume_number <> next_volume
    ) THEN
      RAISE EXCEPTION 'The selected book is already linked at a different number';
    END IF;

    INSERT INTO public.books (id, title, author, year, isbn, genre, audience, cover_url, description, status, contributor_count, subjects)
    VALUES (
      next_id, next_title, next_author, nullif(p_next_book ->> 'year', 'N/A'), next_isbn,
      nullif(p_next_book ->> 'genre', ''), coalesce(nullif(p_next_book ->> 'audience', ''), 'Adult'),
      nullif(p_next_book ->> 'coverUrl', ''), left(nullif(p_next_book ->> 'description', ''), 5000),
      'unrated', 0, coalesce(ARRAY(
        SELECT left(subject.value, 100)
        FROM jsonb_array_elements_text(coalesce(p_next_book -> 'subjects', '[]'::jsonb)) AS subject(value)
      ), '{}'::text[])
    ) ON CONFLICT (id) DO NOTHING;
  END IF;

  INSERT INTO public.book_series_books (series_id, book_id, volume_number)
  VALUES (series_key, p_current_book_id, p_current_volume)
  ON CONFLICT (series_id, book_id) DO NOTHING;
  IF next_id IS NOT NULL THEN
    INSERT INTO public.book_series_books (series_id, book_id, volume_number)
    VALUES (series_key, next_id, next_volume)
    ON CONFLICT (series_id, book_id) DO NOTHING;
  END IF;

  INSERT INTO public.book_series_confirmations (series_id, user_id)
  VALUES (series_key, caller_id)
  ON CONFLICT DO NOTHING;
  SELECT count(*)::integer INTO confirmations
  FROM public.book_series_confirmations c WHERE c.series_id = series_key;
  IF confirmations >= 2 THEN
    UPDATE public.book_series SET is_confirmed = true WHERE id = series_key;
    series_confirmed := true;
  END IF;

  RETURN jsonb_build_object(
    'series_id', series_key,
    'is_confirmed', coalesce(series_confirmed, false),
    'confirmation_count', confirmations,
    'next_book_id', next_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.propose_book_series(text, text, integer, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.propose_book_series(text, text, integer, jsonb) TO authenticated;
