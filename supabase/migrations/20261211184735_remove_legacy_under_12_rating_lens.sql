-- The under-12 rating lens was retired. Keep historical migrations intact,
-- but stop accepting that lens in the live rating API and persisted rows.
DO $migration$
DECLARE
  v_function_definition text;
BEGIN
  SELECT pg_catalog.pg_get_functiondef(
    'public.submit_rating(jsonb,jsonb,jsonb,jsonb,jsonb,jsonb,jsonb)'::regprocedure
  )
  INTO v_function_definition;

  IF pg_catalog.regexp_count(v_function_definition, 'under_12') <> 2 THEN
    RAISE EXCEPTION 'Expected two legacy rating-lens validations in public.submit_rating';
  END IF;

  v_function_definition := pg_catalog.replace(
    v_function_definition,
    '''general'', ''under_12''',
    '''general'''
  );

  IF v_function_definition LIKE '%under_12%' THEN
    RAISE EXCEPTION 'Legacy rating-lens validation remains in public.submit_rating';
  END IF;

  EXECUTE v_function_definition;
END;
$migration$;

ALTER TABLE public.category_votes
  DROP CONSTRAINT category_votes_rating_lens_check;
ALTER TABLE public.category_votes
  ADD CONSTRAINT category_votes_rating_lens_check
  CHECK (rating_lens = 'general');

ALTER TABLE public.book_recommendations
  DROP CONSTRAINT book_recommendations_reader_lens_check;
ALTER TABLE public.book_recommendations
  ADD CONSTRAINT book_recommendations_reader_lens_check
  CHECK (reader_lens = 'general');
