-- Keep the active book's exact catalog ID so its rating and series link stay aligned.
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
  current_id text := trim(coalesce(p_current_book ->> 'id', ''));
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

  IF p_previous_book IS NOT NULL THEN previous_id := private.resolve_series_book(p_previous_book); END IF;
  IF p_next_book IS NOT NULL THEN next_id := private.resolve_series_book(p_next_book); END IF;
  IF previous_id = current_id OR next_id = current_id OR (previous_id IS NOT NULL AND previous_id = next_id) THEN
    RAISE EXCEPTION 'Choose a different title for each series volume';
  END IF;

  series_result := private.propose_book_series_with_current_book(
    p_series_name, p_current_book, p_current_volume, NULL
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
