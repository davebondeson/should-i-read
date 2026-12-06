-- Link indexed or newly found books on both sides of a reader's current volume.
-- Reuse canonical indexed records before adding unrated catalog entries.

CREATE OR REPLACE FUNCTION private.resolve_series_book(p_book jsonb)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  requested_id text := trim(coalesce(p_book ->> 'id', ''));
  clean_title text := trim(coalesce(p_book ->> 'title', ''));
  clean_author text := trim(coalesce(p_book ->> 'author', ''));
  clean_isbn text := nullif(trim(coalesce(p_book ->> 'isbn', '')), '');
  resolved_id text;
BEGIN
  IF jsonb_typeof(p_book) <> 'object'
     OR length(requested_id) NOT BETWEEN 1 AND 200
     OR length(clean_title) NOT BETWEEN 1 AND 500
     OR length(clean_author) NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION 'Choose a valid individual book';
  END IF;
  IF jsonb_typeof(coalesce(p_book -> 'subjects', '[]'::jsonb)) <> 'array'
     OR jsonb_array_length(coalesce(p_book -> 'subjects', '[]'::jsonb)) > 20
     OR EXISTS (
       SELECT 1 FROM jsonb_array_elements(coalesce(p_book -> 'subjects', '[]'::jsonb)) AS subject(value)
       WHERE jsonb_typeof(subject.value) <> 'string'
     ) THEN
    RAISE EXCEPTION 'Book metadata is invalid';
  END IF;

  SELECT b.id INTO resolved_id FROM public.books b WHERE b.id = requested_id;
  IF resolved_id IS NULL AND clean_isbn IS NOT NULL THEN
    SELECT b.id INTO resolved_id FROM public.books b WHERE b.isbn = clean_isbn ORDER BY b.status = 'verified' DESC LIMIT 1;
  END IF;
  IF resolved_id IS NULL THEN
    SELECT b.id INTO resolved_id
    FROM public.books b
    WHERE lower(trim(b.title)) = lower(clean_title) AND lower(trim(b.author)) = lower(clean_author)
    ORDER BY b.status = 'verified' DESC, b.created_at ASC
    LIMIT 1;
  END IF;
  IF resolved_id IS NOT NULL THEN
    RETURN resolved_id;
  END IF;

  BEGIN
    INSERT INTO public.books (
      id, title, author, year, isbn, genre, genre_votes, audience, pages,
      cover_url, description, subjects, status, contributor_count
    ) VALUES (
      requested_id, clean_title, clean_author,
      nullif(nullif(p_book ->> 'year', ''), 'N/A'), clean_isbn,
      nullif(p_book ->> 'genre', ''), '{}'::jsonb,
      coalesce(nullif(p_book ->> 'audience', ''), 'Adult'),
      CASE WHEN coalesce(p_book ->> 'pages', '') ~ '^[0-9]{1,5}$' THEN (p_book ->> 'pages')::integer ELSE NULL END,
      nullif(coalesce(p_book ->> 'coverUrl', p_book ->> 'cover_url'), ''),
      left(nullif(p_book ->> 'description', ''), 5000),
      coalesce(ARRAY(
        SELECT left(subject.value, 100)
        FROM jsonb_array_elements_text(coalesce(p_book -> 'subjects', '[]'::jsonb)) AS subject(value)
      ), '{}'::text[]),
      'unrated', 0
    );
    RETURN requested_id;
  EXCEPTION WHEN unique_violation THEN
    SELECT b.id INTO resolved_id FROM public.books b
    WHERE b.id = requested_id
       OR (clean_isbn IS NOT NULL AND b.isbn = clean_isbn)
       OR (lower(trim(b.title)) = lower(clean_title) AND lower(trim(b.author)) = lower(clean_author))
    ORDER BY (b.id = requested_id) DESC, (b.isbn = clean_isbn) DESC NULLS LAST
    LIMIT 1;
    IF resolved_id IS NULL THEN RAISE; END IF;
    RETURN resolved_id;
  END;
END;
$$;

REVOKE ALL ON FUNCTION private.resolve_series_book(jsonb) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION private.propose_book_series_with_neighbors(
  p_series_name text,
  p_current_book jsonb,
  p_current_volume integer,
  p_previous_book jsonb DEFAULT NULL,
  p_next_book jsonb DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_id text;
  previous_id text;
  next_id text;
  series_result jsonb;
  series_key text;
  linked_book_id text;
  linked_volume integer;
BEGIN
  IF p_current_volume NOT BETWEEN 1 AND 999 THEN
    RAISE EXCEPTION 'Book number must be between 1 and 999';
  END IF;
  IF p_previous_book IS NOT NULL AND p_current_volume <= 1 THEN
    RAISE EXCEPTION 'Book 1 has no previous volume';
  END IF;
  IF p_next_book IS NOT NULL AND p_current_volume >= 999 THEN
    RAISE EXCEPTION 'The series cannot go beyond book 999';
  END IF;

  current_id := private.resolve_series_book(p_current_book);
  IF p_previous_book IS NOT NULL THEN previous_id := private.resolve_series_book(p_previous_book); END IF;
  IF p_next_book IS NOT NULL THEN next_id := private.resolve_series_book(p_next_book); END IF;
  IF previous_id = current_id OR next_id = current_id OR (previous_id IS NOT NULL AND previous_id = next_id) THEN
    RAISE EXCEPTION 'Choose a different title for each series volume';
  END IF;

  series_result := private.propose_book_series_with_current_book(
    p_series_name,
    p_current_book || jsonb_build_object('id', current_id),
    p_current_volume,
    NULL
  );
  series_key := series_result ->> 'series_id';

  FOR linked_book_id, linked_volume IN
    SELECT previous_id, p_current_volume - 1 WHERE previous_id IS NOT NULL
    UNION ALL
    SELECT next_id, p_current_volume + 1 WHERE next_id IS NOT NULL
  LOOP
    IF EXISTS (
      SELECT 1 FROM public.book_series_books m
      WHERE m.series_id = series_key AND m.volume_number = linked_volume AND m.book_id <> linked_book_id
    ) THEN
      RAISE EXCEPTION 'Book % already has a different title linked', linked_volume;
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.book_series_books m
      WHERE m.series_id = series_key AND m.book_id = linked_book_id AND m.volume_number <> linked_volume
    ) THEN
      RAISE EXCEPTION 'That title is already linked at a different book number';
    END IF;
    INSERT INTO public.book_series_books (series_id, book_id, volume_number)
    VALUES (series_key, linked_book_id, linked_volume)
    ON CONFLICT (series_id, book_id) DO NOTHING;
  END LOOP;

  RETURN series_result || jsonb_build_object(
    'current_book_id', current_id,
    'previous_book_id', previous_id,
    'next_book_id', next_id
  );
END;
$$;

REVOKE ALL ON FUNCTION private.propose_book_series_with_neighbors(text, jsonb, integer, jsonb, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.propose_book_series_with_neighbors(text, jsonb, integer, jsonb, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.propose_book_series_with_neighbors(
  p_series_name text,
  p_current_book jsonb,
  p_current_volume integer,
  p_previous_book jsonb DEFAULT NULL,
  p_next_book jsonb DEFAULT NULL
)
RETURNS jsonb
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.propose_book_series_with_neighbors(
    p_series_name, p_current_book, p_current_volume, p_previous_book, p_next_book
  );
$$;

REVOKE ALL ON FUNCTION public.propose_book_series_with_neighbors(text, jsonb, integer, jsonb, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.propose_book_series_with_neighbors(text, jsonb, integer, jsonb, jsonb) TO authenticated;
