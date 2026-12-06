-- Let one contribution connect a starting book and any additional indexed/new volumes.
CREATE OR REPLACE FUNCTION private.propose_book_series_with_books(
  p_series_name text,
  p_current_book jsonb,
  p_current_volume integer,
  p_related_books jsonb DEFAULT '[]'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  series_result jsonb;
  series_key text;
  item jsonb;
  linked_book_id text;
  linked_volume integer;
  linked_ids text[] := '{}';
  linked_volumes integer[] := '{}';
  linked_results jsonb := '[]'::jsonb;
BEGIN
  IF jsonb_typeof(coalesce(p_related_books, '[]'::jsonb)) <> 'array'
     OR jsonb_array_length(coalesce(p_related_books, '[]'::jsonb)) > 20 THEN
    RAISE EXCEPTION 'Add up to 20 individual series books at a time';
  END IF;
  IF p_current_volume NOT BETWEEN 1 AND 999 THEN
    RAISE EXCEPTION 'Book number must be between 1 and 999';
  END IF;

  IF p_current_volume > 1 AND NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(coalesce(p_related_books, '[]'::jsonb)) AS entry(value)
    WHERE entry.value ->> 'volume_number' = '1'
  ) THEN
    RAISE EXCEPTION 'Link book 1 before saving a later volume';
  END IF;

  series_result := private.propose_book_series_with_current_book(
    p_series_name, p_current_book, p_current_volume, NULL
  );
  series_key := series_result ->> 'series_id';

  FOR item IN SELECT value FROM jsonb_array_elements(coalesce(p_related_books, '[]'::jsonb)) AS entries(value)
  LOOP
    IF jsonb_typeof(item) <> 'object'
       OR coalesce(item ->> 'volume_number', '') !~ '^[0-9]{1,3}$' THEN
      RAISE EXCEPTION 'Choose a book number from 1 to 999';
    END IF;
    linked_volume := (item ->> 'volume_number')::integer;
    IF linked_volume NOT BETWEEN 1 AND 999 OR linked_volume = p_current_volume THEN
      RAISE EXCEPTION 'Choose a different valid number for each series book';
    END IF;
    linked_book_id := private.resolve_series_book(item - 'volume_number');
    IF linked_book_id = (p_current_book ->> 'id') OR linked_book_id = ANY(linked_ids) OR linked_volume = ANY(linked_volumes) THEN
      RAISE EXCEPTION 'Choose a different title and number for each series book';
    END IF;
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
    linked_ids := array_append(linked_ids, linked_book_id);
    linked_volumes := array_append(linked_volumes, linked_volume);
    linked_results := linked_results || jsonb_build_array(jsonb_build_object(
      'book_id', linked_book_id,
      'volume_number', linked_volume
    ));
  END LOOP;

  RETURN series_result || jsonb_build_object('related_books', linked_results);
END;
$$;

REVOKE ALL ON FUNCTION private.propose_book_series_with_books(text, jsonb, integer, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.propose_book_series_with_books(text, jsonb, integer, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.propose_book_series_with_books(
  p_series_name text,
  p_current_book jsonb,
  p_current_volume integer,
  p_related_books jsonb DEFAULT '[]'::jsonb
)
RETURNS jsonb
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.propose_book_series_with_books(
    p_series_name, p_current_book, p_current_volume, p_related_books
  );
$$;

REVOKE ALL ON FUNCTION public.propose_book_series_with_books(text, jsonb, integer, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.propose_book_series_with_books(text, jsonb, integer, jsonb) TO authenticated;
