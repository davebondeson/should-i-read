-- Keep guest contributions available while protecting shared book metadata,
-- enforcing the rolling two-book limit under concurrent requests, and adding
-- the indexes used by lookups and foreign-key checks.

-- A Supabase anonymous account still has the `authenticated` database role.
-- Keep book metadata protected while allowing contributors to update genre votes.
CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC, anon;
GRANT USAGE ON SCHEMA private TO authenticated;

CREATE OR REPLACE FUNCTION private.is_verified_user()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT (SELECT auth.uid()) IS NOT NULL
    AND COALESCE(((SELECT auth.jwt()) ->> 'is_anonymous')::boolean, false) = false;
$$;

CREATE OR REPLACE FUNCTION private.can_contribute_to_book(p_book_id text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN (SELECT auth.uid()) IS NULL THEN false
    WHEN (SELECT private.is_verified_user()) THEN true
    WHEN EXISTS (
      SELECT 1 FROM public.category_votes v
      WHERE v.user_id = (SELECT auth.uid()) AND v.book_id = p_book_id
    ) THEN true
    WHEN EXISTS (
      SELECT 1 FROM public.context_notes n
      WHERE n.user_id = (SELECT auth.uid()) AND n.book_id = p_book_id
    ) THEN true
    WHEN EXISTS (
      SELECT 1 FROM public.series_notes sn
      WHERE sn.user_id = (SELECT auth.uid()) AND sn.book_id = p_book_id
    ) THEN true
    WHEN EXISTS (
      SELECT 1 FROM public.book_recommendations br
      WHERE br.user_id = (SELECT auth.uid()) AND br.book_id = p_book_id
    ) THEN true
    ELSE (
      SELECT count(DISTINCT recent.book_id) < 2
      FROM (
        SELECT book_id FROM public.category_votes
        WHERE user_id = (SELECT auth.uid()) AND created_at > (now() - interval '24 hours')
        UNION
        SELECT book_id FROM public.context_notes
        WHERE user_id = (SELECT auth.uid()) AND created_at > (now() - interval '24 hours')
        UNION
        SELECT book_id FROM public.series_notes
        WHERE user_id = (SELECT auth.uid()) AND created_at > (now() - interval '24 hours')
        UNION
        SELECT book_id FROM public.book_recommendations
        WHERE user_id = (SELECT auth.uid()) AND created_at > (now() - interval '24 hours')
      ) recent
    )
  END;
$$;

REVOKE EXECUTE ON FUNCTION private.is_verified_user() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION private.can_contribute_to_book(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.is_verified_user() TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_contribute_to_book(text) TO authenticated;

CREATE OR REPLACE FUNCTION private.has_contributed_to_book(p_book_id text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT (SELECT auth.uid()) IS NOT NULL AND (
    EXISTS (SELECT 1 FROM public.category_votes WHERE user_id = (SELECT auth.uid()) AND book_id = p_book_id)
    OR EXISTS (SELECT 1 FROM public.context_notes WHERE user_id = (SELECT auth.uid()) AND book_id = p_book_id)
    OR EXISTS (SELECT 1 FROM public.series_notes WHERE user_id = (SELECT auth.uid()) AND book_id = p_book_id)
    OR EXISTS (SELECT 1 FROM public.book_recommendations WHERE user_id = (SELECT auth.uid()) AND book_id = p_book_id)
  );
$$;
REVOKE EXECUTE ON FUNCTION private.has_contributed_to_book(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.has_contributed_to_book(text) TO authenticated;

CREATE OR REPLACE FUNCTION public.guard_books_description_update()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF COALESCE((SELECT auth.jwt()) ->> 'role', 'postgres') NOT IN ('anon', 'authenticated') THEN
    RETURN NEW;
  END IF;

  -- Permit trusted summary triggers to update derived status/count fields.
  IF pg_catalog.pg_trigger_depth() > 1 THEN
    RETURN NEW;
  END IF;

  IF NOT (SELECT private.is_verified_user()) AND (
       NEW.id IS DISTINCT FROM OLD.id
    OR NEW.title IS DISTINCT FROM OLD.title
    OR NEW.author IS DISTINCT FROM OLD.author
    OR NEW.year IS DISTINCT FROM OLD.year
    OR NEW.isbn IS DISTINCT FROM OLD.isbn
    OR NEW.audience IS DISTINCT FROM OLD.audience
    OR NEW.pages IS DISTINCT FROM OLD.pages
    OR NEW.cover_url IS DISTINCT FROM OLD.cover_url
    OR NEW.description IS DISTINCT FROM OLD.description
    OR NEW.subjects IS DISTINCT FROM OLD.subjects
    OR NEW.status IS DISTINCT FROM OLD.status
    OR NEW.contributor_count IS DISTINCT FROM OLD.contributor_count
    OR NEW.created_at IS DISTINCT FROM OLD.created_at
  ) THEN
    RAISE EXCEPTION 'Guest readers can only update genre votes on books they contributed to';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.guard_guest_book_insert()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF COALESCE((SELECT auth.jwt()) ->> 'role', 'postgres') = 'authenticated'
     AND NOT (SELECT private.is_verified_user()) THEN
    NEW.status := 'unrated';
    NEW.contributor_count := 0;
    NEW.genre_votes := '{}'::jsonb;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_guest_book_insert ON public.books;
CREATE TRIGGER trg_guard_guest_book_insert
  BEFORE INSERT ON public.books
  FOR EACH ROW EXECUTE FUNCTION public.guard_guest_book_insert();

DROP POLICY IF EXISTS "books_update_authenticated" ON public.books;
CREATE POLICY "books_update_verified_or_contributor" ON public.books
  FOR UPDATE TO authenticated
  USING ((SELECT private.is_verified_user()) OR (SELECT private.has_contributed_to_book(id)))
  WITH CHECK ((SELECT private.is_verified_user()) OR (SELECT private.has_contributed_to_book(id)));

-- Guests may create a book row as part of their first rating, subject to the
-- same rolling per-user limit as their vote or note submission.
DROP POLICY IF EXISTS "books_insert_authenticated" ON public.books;
CREATE POLICY "books_insert_contributor" ON public.books
  FOR INSERT TO authenticated
  WITH CHECK (
    (SELECT auth.uid()) IS NOT NULL
    AND (SELECT private.can_contribute_to_book(id))
  );

-- Serialize guest submissions by user so parallel requests cannot both pass
-- the two-book check before either has committed.
CREATE OR REPLACE FUNCTION public.enforce_guest_book_limit()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  request_user_id uuid := (SELECT auth.uid());
BEGIN
  IF request_user_id IS NULL OR (SELECT private.is_verified_user()) THEN
    RETURN NEW;
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(request_user_id::text, 0)
  );

  IF NOT private.can_contribute_to_book(NEW.book_id) THEN
    RAISE EXCEPTION 'Guest readers may contribute to two books per rolling 24 hours'
      USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guest_book_limit_category_votes ON public.category_votes;
CREATE TRIGGER trg_guest_book_limit_category_votes
  BEFORE INSERT ON public.category_votes
  FOR EACH ROW EXECUTE FUNCTION public.enforce_guest_book_limit();

DROP TRIGGER IF EXISTS trg_guest_book_limit_context_notes ON public.context_notes;
CREATE TRIGGER trg_guest_book_limit_context_notes
  BEFORE INSERT ON public.context_notes
  FOR EACH ROW EXECUTE FUNCTION public.enforce_guest_book_limit();

DROP TRIGGER IF EXISTS trg_guest_book_limit_series_notes ON public.series_notes;
CREATE TRIGGER trg_guest_book_limit_series_notes
  BEFORE INSERT ON public.series_notes
  FOR EACH ROW EXECUTE FUNCTION public.enforce_guest_book_limit();

DROP TRIGGER IF EXISTS trg_guest_book_limit_recommendations ON public.book_recommendations;
CREATE TRIGGER trg_guest_book_limit_recommendations
  BEFORE INSERT ON public.book_recommendations
  FOR EACH ROW EXECUTE FUNCTION public.enforce_guest_book_limit();

CREATE OR REPLACE FUNCTION public.sync_book_rating_summary()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  affected_book_id text := CASE WHEN TG_OP = 'DELETE' THEN OLD.book_id ELSE NEW.book_id END;
BEGIN
  UPDATE public.books b
  SET status = CASE WHEN EXISTS (
        SELECT 1 FROM public.category_votes v WHERE v.book_id = affected_book_id
      ) THEN 'verified' ELSE 'unrated' END,
      contributor_count = (
        SELECT count(DISTINCT v.user_id)::integer
        FROM public.category_votes v WHERE v.book_id = affected_book_id
      )
  WHERE b.id = affected_book_id;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_book_rating_summary ON public.category_votes;
CREATE TRIGGER trg_sync_book_rating_summary
  AFTER INSERT OR DELETE ON public.category_votes
  FOR EACH ROW EXECUTE FUNCTION public.sync_book_rating_summary();

-- Trigger functions are internal implementation details. Keep only the two
-- helpers that policies call executable by the authenticated API role.
REVOKE EXECUTE ON FUNCTION public.enforce_guest_book_limit() FROM PUBLIC, anon, authenticated, service_role;
REVOKE EXECUTE ON FUNCTION public.guard_books_description_update() FROM PUBLIC, anon, authenticated, service_role;
REVOKE EXECUTE ON FUNCTION public.guard_guest_book_insert() FROM PUBLIC, anon, authenticated, service_role;
REVOKE EXECUTE ON FUNCTION public.sync_book_rating_summary() FROM PUBLIC, anon, authenticated, service_role;
REVOKE EXECUTE ON FUNCTION public.sync_context_note_upvotes() FROM PUBLIC, anon, authenticated, service_role;
REVOKE EXECUTE ON FUNCTION public.sync_series_note_upvotes() FROM PUBLIC, anon, authenticated, service_role;
REVOKE EXECUTE ON FUNCTION public.sync_recommendation_upvotes() FROM PUBLIC, anon, authenticated, service_role;
-- Index each uncovered foreign key and the book-scoped ranking queries.
CREATE INDEX IF NOT EXISTS book_recommendations_book_id_idx ON public.book_recommendations (book_id);
CREATE INDEX IF NOT EXISTS book_recommendations_user_id_idx ON public.book_recommendations (user_id);
CREATE INDEX IF NOT EXISTS category_votes_user_id_idx ON public.category_votes (user_id);
CREATE INDEX IF NOT EXISTS context_notes_book_id_upvotes_idx ON public.context_notes (book_id, upvotes DESC);
CREATE INDEX IF NOT EXISTS context_notes_user_id_idx ON public.context_notes (user_id);
CREATE INDEX IF NOT EXISTS note_upvotes_user_id_idx ON public.note_upvotes (user_id);
CREATE INDEX IF NOT EXISTS recommendation_upvotes_user_id_idx ON public.recommendation_upvotes (user_id);
CREATE INDEX IF NOT EXISTS series_note_upvotes_user_id_idx ON public.series_note_upvotes (user_id);
CREATE INDEX IF NOT EXISTS series_notes_book_id_upvotes_idx ON public.series_notes (book_id, upvotes DESC);
CREATE INDEX IF NOT EXISTS series_notes_user_id_idx ON public.series_notes (user_id);

-- Let PostgreSQL evaluate stable auth helpers once per statement in policies.
DROP POLICY IF EXISTS "category_votes_insert_own" ON public.category_votes;
CREATE POLICY "category_votes_insert_own" ON public.category_votes
  FOR INSERT TO authenticated
  WITH CHECK ((SELECT auth.uid()) = user_id AND (SELECT private.can_contribute_to_book(book_id)));
DROP POLICY IF EXISTS "category_votes_update_own" ON public.category_votes;
CREATE POLICY "category_votes_update_own" ON public.category_votes
  FOR UPDATE TO authenticated
  USING ((SELECT auth.uid()) = user_id)
  WITH CHECK ((SELECT auth.uid()) = user_id);
DROP POLICY IF EXISTS "category_votes_delete_own" ON public.category_votes;
CREATE POLICY "category_votes_delete_own" ON public.category_votes
  FOR DELETE TO authenticated USING ((SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "context_notes_insert_own" ON public.context_notes;
CREATE POLICY "context_notes_insert_own" ON public.context_notes
  FOR INSERT TO authenticated
  WITH CHECK ((SELECT auth.uid()) = user_id AND (SELECT private.can_contribute_to_book(book_id)));
DROP POLICY IF EXISTS "context_notes_update_own" ON public.context_notes;
CREATE POLICY "context_notes_update_own" ON public.context_notes
  FOR UPDATE TO authenticated
  USING ((SELECT auth.uid()) = user_id)
  WITH CHECK ((SELECT auth.uid()) = user_id);
DROP POLICY IF EXISTS "context_notes_delete_own" ON public.context_notes;
CREATE POLICY "context_notes_delete_own" ON public.context_notes
  FOR DELETE TO authenticated USING ((SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "series_notes_insert_own" ON public.series_notes;
CREATE POLICY "series_notes_insert_own" ON public.series_notes
  FOR INSERT TO authenticated
  WITH CHECK ((SELECT auth.uid()) = user_id AND (SELECT private.can_contribute_to_book(book_id)));
DROP POLICY IF EXISTS "series_notes_update_own" ON public.series_notes;
CREATE POLICY "series_notes_update_own" ON public.series_notes
  FOR UPDATE TO authenticated
  USING ((SELECT auth.uid()) = user_id)
  WITH CHECK ((SELECT auth.uid()) = user_id);
DROP POLICY IF EXISTS "series_notes_delete_own" ON public.series_notes;
CREATE POLICY "series_notes_delete_own" ON public.series_notes
  FOR DELETE TO authenticated USING ((SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "book_recommendations_insert_own" ON public.book_recommendations;
CREATE POLICY "book_recommendations_insert_own" ON public.book_recommendations
  FOR INSERT TO authenticated
  WITH CHECK ((SELECT auth.uid()) = user_id AND (SELECT private.can_contribute_to_book(book_id)));
DROP POLICY IF EXISTS "book_recommendations_update_own" ON public.book_recommendations;
CREATE POLICY "book_recommendations_update_own" ON public.book_recommendations
  FOR UPDATE TO authenticated
  USING ((SELECT auth.uid()) = user_id)
  WITH CHECK ((SELECT auth.uid()) = user_id);
DROP POLICY IF EXISTS "book_recommendations_delete_own" ON public.book_recommendations;
CREATE POLICY "book_recommendations_delete_own" ON public.book_recommendations
  FOR DELETE TO authenticated USING ((SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "note_upvotes_insert_verified" ON public.note_upvotes;
CREATE POLICY "note_upvotes_insert_verified" ON public.note_upvotes
  FOR INSERT TO authenticated
  WITH CHECK ((SELECT auth.uid()) = user_id AND (SELECT private.is_verified_user()));
DROP POLICY IF EXISTS "note_upvotes_delete_own" ON public.note_upvotes;
CREATE POLICY "note_upvotes_delete_own" ON public.note_upvotes
  FOR DELETE TO authenticated USING ((SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "series_note_upvotes_insert_verified" ON public.series_note_upvotes;
CREATE POLICY "series_note_upvotes_insert_verified" ON public.series_note_upvotes
  FOR INSERT TO authenticated
  WITH CHECK ((SELECT auth.uid()) = user_id AND (SELECT private.is_verified_user()));
DROP POLICY IF EXISTS "series_note_upvotes_delete_own" ON public.series_note_upvotes;
CREATE POLICY "series_note_upvotes_delete_own" ON public.series_note_upvotes
  FOR DELETE TO authenticated USING ((SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "recommendation_upvotes_insert_verified" ON public.recommendation_upvotes;
CREATE POLICY "recommendation_upvotes_insert_verified" ON public.recommendation_upvotes
  FOR INSERT TO authenticated
  WITH CHECK ((SELECT auth.uid()) = user_id AND (SELECT private.is_verified_user()));
DROP POLICY IF EXISTS "recommendation_upvotes_delete_own" ON public.recommendation_upvotes;
CREATE POLICY "recommendation_upvotes_delete_own" ON public.recommendation_upvotes
  FOR DELETE TO authenticated USING ((SELECT auth.uid()) = user_id);

DROP FUNCTION IF EXISTS public.is_verified_user();
DROP FUNCTION IF EXISTS public.can_contribute_to_book(text);

-- Save one rating and all related notes in one transaction. The caller cannot
-- choose user_id values: every row is assigned to the current Supabase user.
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
  book_id text := p_book ->> 'id';
  book_isbn text := NULLIF(p_book ->> 'isbn', '');
  item jsonb;
  inserted_id uuid;
  inserted_note_ids jsonb := '[]'::jsonb;
  inserted_series_id uuid := NULL;
  inserted_recommendation_id uuid := NULL;
BEGIN
  IF current_user_id IS NULL OR book_id IS NULL THEN
    RAISE EXCEPTION 'A reader session and book are required' USING ERRCODE = '42501';
  END IF;

  -- New rows are inserted only once; verified users may then update catalog
  -- metadata. Guests update only genre_votes after their contribution exists.
  BEGIN
    INSERT INTO public.books (
      id, title, author, year, isbn, genre, genre_votes, audience, pages,
      cover_url, description, subjects, status, contributor_count
    ) VALUES (
      book_id, p_book ->> 'title', p_book ->> 'author', p_book ->> 'year', book_isbn,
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
      book_id, p_book ->> 'title', p_book ->> 'author', p_book ->> 'year', NULL,
      p_book ->> 'genre', COALESCE(p_book -> 'genre_votes', '{}'::jsonb),
      p_book ->> 'audience', NULLIF(p_book ->> 'pages', '')::integer,
      p_book ->> 'cover_url', p_book ->> 'description',
      ARRAY(SELECT jsonb_array_elements_text(COALESCE(p_book -> 'subjects', '[]'::jsonb))),
      COALESCE(p_book ->> 'status', 'unrated'),
      COALESCE(NULLIF(p_book ->> 'contributor_count', '')::integer, 0)
    ) ON CONFLICT (id) DO NOTHING;
  END;

  IF book_isbn IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.books b WHERE b.isbn = book_isbn AND b.id <> book_id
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
    WHERE id = book_id;
  END IF;

  FOR item IN SELECT value FROM jsonb_array_elements(COALESCE(p_votes, '[]'::jsonb)) LOOP
    INSERT INTO public.category_votes (book_id, user_id, category, severity)
    VALUES (book_id, current_user_id, item ->> 'category', item ->> 'severity')
    ON CONFLICT (book_id, user_id, category)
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
    VALUES (book_id, current_user_id, item ->> 'category', item ->> 'note_text',
            COALESCE((item ->> 'spoiler')::boolean, false))
    RETURNING id INTO inserted_id;
    inserted_note_ids := inserted_note_ids || jsonb_build_array(inserted_id);
  END LOOP;

  IF p_series_note IS NOT NULL AND p_series_note <> 'null'::jsonb THEN
    INSERT INTO public.series_notes (book_id, user_id, note_text, spoiler)
    VALUES (book_id, current_user_id, p_series_note ->> 'note_text',
            COALESCE((p_series_note ->> 'spoiler')::boolean, false))
    RETURNING id INTO inserted_series_id;
  END IF;

  IF p_recommendation IS NOT NULL AND p_recommendation <> 'null'::jsonb THEN
    INSERT INTO public.book_recommendations (
      book_id, user_id, recommended_book_id, recommended_title,
      recommended_author, recommended_cover_url, reason
    ) VALUES (
      book_id, current_user_id, p_recommendation ->> 'recommended_book_id',
      p_recommendation ->> 'recommended_title', p_recommendation ->> 'recommended_author',
      p_recommendation ->> 'recommended_cover_url', p_recommendation ->> 'reason'
    ) RETURNING id INTO inserted_recommendation_id;
  END IF;

  IF NOT (SELECT private.is_verified_user()) THEN
    UPDATE public.books SET
      genre = p_book ->> 'genre',
      genre_votes = COALESCE(p_book -> 'genre_votes', '{}'::jsonb)
    WHERE id = book_id;
  END IF;

  RETURN jsonb_build_object(
    'note_ids', inserted_note_ids,
    'series_note_id', inserted_series_id,
    'recommendation_id', inserted_recommendation_id
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION public.submit_rating(jsonb, jsonb, jsonb, jsonb, jsonb, jsonb, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_rating(jsonb, jsonb, jsonb, jsonb, jsonb, jsonb, jsonb) TO authenticated;
