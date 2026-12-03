-- Tighten schema, normalize series_notes & book_recommendations, and replace overlapping RLS policies.

-- 1. Align books columns with frontend
ALTER TABLE public.books
  DROP COLUMN IF EXISTS series_notes,
  DROP COLUMN IF EXISTS recommendations;

ALTER TABLE public.books
  ADD COLUMN IF NOT EXISTS subjects text[] NOT NULL DEFAULT '{}';

-- 2. Normalize context_notes upvote default to 1 (author baseline)
ALTER TABLE public.context_notes
  ALTER COLUMN upvotes SET DEFAULT 1;

-- 3. Add missing user_id foreign keys to series_notes and book_recommendations
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'series_notes_user_id_fkey'
  ) THEN
    ALTER TABLE public.series_notes
      ADD CONSTRAINT series_notes_user_id_fkey
      FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'book_recommendations_user_id_fkey'
  ) THEN
    ALTER TABLE public.book_recommendations
      ADD CONSTRAINT book_recommendations_user_id_fkey
      FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;
  END IF;
END $$;

-- 4. Upvote tracking tables for series_notes and book_recommendations (matching note_upvotes)
CREATE TABLE IF NOT EXISTS public.series_note_upvotes (
  series_note_id uuid NOT NULL REFERENCES public.series_notes(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT series_note_upvotes_pkey PRIMARY KEY (series_note_id, user_id)
);

ALTER TABLE public.series_note_upvotes ENABLE ROW LEVEL SECURITY;

CREATE TABLE IF NOT EXISTS public.recommendation_upvotes (
  recommendation_id uuid NOT NULL REFERENCES public.book_recommendations(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT recommendation_upvotes_pkey PRIMARY KEY (recommendation_id, user_id)
);

ALTER TABLE public.recommendation_upvotes ENABLE ROW LEVEL SECURITY;

-- 5. Security helper functions (SECURITY DEFINER avoids RLS self-recursion)
CREATE OR REPLACE FUNCTION public.is_verified_user()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT auth.uid() IS NOT NULL
    AND COALESCE((auth.jwt() ->> 'is_anonymous')::boolean, false) = false;
$$;

CREATE OR REPLACE FUNCTION public.can_contribute_to_book(p_book_id text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    CASE
      WHEN auth.uid() IS NULL THEN false
      WHEN COALESCE((auth.jwt() ->> 'is_anonymous')::boolean, false) = false THEN true
      WHEN EXISTS (
        SELECT 1 FROM public.category_votes v
        WHERE v.user_id = auth.uid() AND v.book_id = p_book_id
      ) THEN true
      WHEN EXISTS (
        SELECT 1 FROM public.context_notes n
        WHERE n.user_id = auth.uid() AND n.book_id = p_book_id
      ) THEN true
      WHEN EXISTS (
        SELECT 1 FROM public.series_notes sn
        WHERE sn.user_id = auth.uid() AND sn.book_id = p_book_id
      ) THEN true
      WHEN EXISTS (
        SELECT 1 FROM public.book_recommendations br
        WHERE br.user_id = auth.uid() AND br.book_id = p_book_id
      ) THEN true
      ELSE (
        SELECT count(DISTINCT recent.book_id) < 2
        FROM (
          SELECT book_id FROM public.category_votes
          WHERE user_id = auth.uid() AND created_at > (now() - interval '24 hours')
          UNION
          SELECT book_id FROM public.context_notes
          WHERE user_id = auth.uid() AND created_at > (now() - interval '24 hours')
          UNION
          SELECT book_id FROM public.series_notes
          WHERE user_id = auth.uid() AND created_at > (now() - interval '24 hours')
          UNION
          SELECT book_id FROM public.book_recommendations
          WHERE user_id = auth.uid() AND created_at > (now() - interval '24 hours')
        ) recent
      )
    END;
$$;

-- 6. Prevent anonymous users from editing book synopses (books.description)
CREATE OR REPLACE FUNCTION public.guard_books_description_update()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF COALESCE(OLD.description, '') <> ''
     AND NEW.description IS DISTINCT FROM OLD.description
     AND auth.role() IN ('anon', 'authenticated')
     AND NOT public.is_verified_user() THEN
    RAISE EXCEPTION 'Only verified signed-in readers can edit book synopses';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_books_description_update ON public.books;
CREATE TRIGGER trg_guard_books_description_update
  BEFORE UPDATE ON public.books
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_books_description_update();

-- 7. Tamper-proof upvote counter triggers
CREATE OR REPLACE FUNCTION public.sync_context_note_upvotes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  target_id uuid;
BEGIN
  target_id := COALESCE(NEW.note_id, OLD.note_id);
  UPDATE public.context_notes
  SET upvotes = 1 + (SELECT count(*)::integer FROM public.note_upvotes WHERE note_id = target_id)
  WHERE id = target_id;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_context_note_upvotes ON public.note_upvotes;
CREATE TRIGGER trg_sync_context_note_upvotes
  AFTER INSERT OR DELETE ON public.note_upvotes
  FOR EACH ROW
  EXECUTE FUNCTION public.sync_context_note_upvotes();

CREATE OR REPLACE FUNCTION public.sync_series_note_upvotes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  target_id uuid;
BEGIN
  target_id := COALESCE(NEW.series_note_id, OLD.series_note_id);
  UPDATE public.series_notes
  SET upvotes = 1 + (SELECT count(*)::integer FROM public.series_note_upvotes WHERE series_note_id = target_id)
  WHERE id = target_id;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_series_note_upvotes ON public.series_note_upvotes;
CREATE TRIGGER trg_sync_series_note_upvotes
  AFTER INSERT OR DELETE ON public.series_note_upvotes
  FOR EACH ROW
  EXECUTE FUNCTION public.sync_series_note_upvotes();

CREATE OR REPLACE FUNCTION public.sync_recommendation_upvotes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  target_id uuid;
BEGIN
  target_id := COALESCE(NEW.recommendation_id, OLD.recommendation_id);
  UPDATE public.book_recommendations
  SET upvotes = 1 + (SELECT count(*)::integer FROM public.recommendation_upvotes WHERE recommendation_id = target_id)
  WHERE id = target_id;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_recommendation_upvotes ON public.recommendation_upvotes;
CREATE TRIGGER trg_sync_recommendation_upvotes
  AFTER INSERT OR DELETE ON public.recommendation_upvotes
  FOR EACH ROW
  EXECUTE FUNCTION public.sync_recommendation_upvotes();

-- 8. Drop all accumulated legacy RLS policies
DROP POLICY IF EXISTS "Allow authenticated insert on book_recommendations" ON public.book_recommendations;
DROP POLICY IF EXISTS "Allow authenticated update on book_recommendations" ON public.book_recommendations;
DROP POLICY IF EXISTS "Allow public read access on book_recommendations" ON public.book_recommendations;
DROP POLICY IF EXISTS "Allow public read recommendations" ON public.book_recommendations;
DROP POLICY IF EXISTS "Allow recommendation inserts" ON public.book_recommendations;
DROP POLICY IF EXISTS "Authenticated insert recommendations" ON public.book_recommendations;
DROP POLICY IF EXISTS "Authenticated upvote recommendations" ON public.book_recommendations;
DROP POLICY IF EXISTS "Public read recommendations" ON public.book_recommendations;

DROP POLICY IF EXISTS "Allow public book inserts" ON public.books;
DROP POLICY IF EXISTS "Allow public book updates" ON public.books;
DROP POLICY IF EXISTS "Allow public read books" ON public.books;
DROP POLICY IF EXISTS "Allow update books" ON public.books;
DROP POLICY IF EXISTS "Allow upsert books" ON public.books;
DROP POLICY IF EXISTS "Authenticated insert books" ON public.books;
DROP POLICY IF EXISTS "Authenticated update books" ON public.books;
DROP POLICY IF EXISTS "Public read books" ON public.books;

DROP POLICY IF EXISTS "Allow authenticated insert votes" ON public.category_votes;
DROP POLICY IF EXISTS "Allow authenticated update votes" ON public.category_votes;
DROP POLICY IF EXISTS "Allow public read votes" ON public.category_votes;
DROP POLICY IF EXISTS "Allow vote inserts and updates" ON public.category_votes;
DROP POLICY IF EXISTS "Limit anonymous users to 2 books per 24h" ON public.category_votes;
DROP POLICY IF EXISTS "Public read votes" ON public.category_votes;
DROP POLICY IF EXISTS "Users insert own votes" ON public.category_votes;
DROP POLICY IF EXISTS "Users update own votes" ON public.category_votes;

DROP POLICY IF EXISTS "Allow authenticated insert notes" ON public.context_notes;
DROP POLICY IF EXISTS "Allow note inserts and updates" ON public.context_notes;
DROP POLICY IF EXISTS "Allow public read notes" ON public.context_notes;
DROP POLICY IF EXISTS "Authenticated users can update note upvote counts" ON public.context_notes;
DROP POLICY IF EXISTS "Public read notes" ON public.context_notes;
DROP POLICY IF EXISTS "Users delete own notes" ON public.context_notes;
DROP POLICY IF EXISTS "Users insert own notes" ON public.context_notes;
DROP POLICY IF EXISTS "Users update own notes" ON public.context_notes;

DROP POLICY IF EXISTS "Anyone can read note upvotes" ON public.note_upvotes;
DROP POLICY IF EXISTS "Authenticated users can upvote" ON public.note_upvotes;
DROP POLICY IF EXISTS "Users can remove own upvote" ON public.note_upvotes;

DROP POLICY IF EXISTS "Allow authenticated insert on series_notes" ON public.series_notes;
DROP POLICY IF EXISTS "Allow authenticated update on series_notes" ON public.series_notes;
DROP POLICY IF EXISTS "Allow public read access on series_notes" ON public.series_notes;

-- 9. Clean, non-contradictory RLS policies
-- books
CREATE POLICY "books_select_public" ON public.books
  FOR SELECT TO PUBLIC USING (true);
CREATE POLICY "books_insert_authenticated" ON public.books
  FOR INSERT TO authenticated WITH CHECK (auth.uid() IS NOT NULL);
CREATE POLICY "books_update_authenticated" ON public.books
  FOR UPDATE TO authenticated USING (auth.uid() IS NOT NULL) WITH CHECK (auth.uid() IS NOT NULL);

-- category_votes
CREATE POLICY "category_votes_select_public" ON public.category_votes
  FOR SELECT TO PUBLIC USING (true);
CREATE POLICY "category_votes_insert_own" ON public.category_votes
  FOR INSERT TO authenticated
  WITH CHECK (auth.uid() = user_id AND public.can_contribute_to_book(book_id));
CREATE POLICY "category_votes_update_own" ON public.category_votes
  FOR UPDATE TO authenticated
  USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
CREATE POLICY "category_votes_delete_own" ON public.category_votes
  FOR DELETE TO authenticated
  USING (auth.uid() = user_id);

-- context_notes
CREATE POLICY "context_notes_select_public" ON public.context_notes
  FOR SELECT TO PUBLIC USING (true);
CREATE POLICY "context_notes_insert_own" ON public.context_notes
  FOR INSERT TO authenticated
  WITH CHECK (auth.uid() = user_id AND public.can_contribute_to_book(book_id));
CREATE POLICY "context_notes_update_own" ON public.context_notes
  FOR UPDATE TO authenticated
  USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
CREATE POLICY "context_notes_delete_own" ON public.context_notes
  FOR DELETE TO authenticated
  USING (auth.uid() = user_id);

-- series_notes
CREATE POLICY "series_notes_select_public" ON public.series_notes
  FOR SELECT TO PUBLIC USING (true);
CREATE POLICY "series_notes_insert_own" ON public.series_notes
  FOR INSERT TO authenticated
  WITH CHECK (auth.uid() = user_id AND public.can_contribute_to_book(book_id));
CREATE POLICY "series_notes_update_own" ON public.series_notes
  FOR UPDATE TO authenticated
  USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
CREATE POLICY "series_notes_delete_own" ON public.series_notes
  FOR DELETE TO authenticated
  USING (auth.uid() = user_id);

-- book_recommendations
CREATE POLICY "book_recommendations_select_public" ON public.book_recommendations
  FOR SELECT TO PUBLIC USING (true);
CREATE POLICY "book_recommendations_insert_own" ON public.book_recommendations
  FOR INSERT TO authenticated
  WITH CHECK (auth.uid() = user_id AND public.can_contribute_to_book(book_id));
CREATE POLICY "book_recommendations_update_own" ON public.book_recommendations
  FOR UPDATE TO authenticated
  USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);
CREATE POLICY "book_recommendations_delete_own" ON public.book_recommendations
  FOR DELETE TO authenticated
  USING (auth.uid() = user_id);

-- upvote tables (verified users only)
CREATE POLICY "note_upvotes_select_public" ON public.note_upvotes
  FOR SELECT TO PUBLIC USING (true);
CREATE POLICY "note_upvotes_insert_verified" ON public.note_upvotes
  FOR INSERT TO authenticated
  WITH CHECK (auth.uid() = user_id AND public.is_verified_user());
CREATE POLICY "note_upvotes_delete_own" ON public.note_upvotes
  FOR DELETE TO authenticated
  USING (auth.uid() = user_id);

CREATE POLICY "series_note_upvotes_select_public" ON public.series_note_upvotes
  FOR SELECT TO PUBLIC USING (true);
CREATE POLICY "series_note_upvotes_insert_verified" ON public.series_note_upvotes
  FOR INSERT TO authenticated
  WITH CHECK (auth.uid() = user_id AND public.is_verified_user());
CREATE POLICY "series_note_upvotes_delete_own" ON public.series_note_upvotes
  FOR DELETE TO authenticated
  USING (auth.uid() = user_id);

CREATE POLICY "recommendation_upvotes_select_public" ON public.recommendation_upvotes
  FOR SELECT TO PUBLIC USING (true);
CREATE POLICY "recommendation_upvotes_insert_verified" ON public.recommendation_upvotes
  FOR INSERT TO authenticated
  WITH CHECK (auth.uid() = user_id AND public.is_verified_user());
CREATE POLICY "recommendation_upvotes_delete_own" ON public.recommendation_upvotes
  FOR DELETE TO authenticated
  USING (auth.uid() = user_id);

-- 10. Clean table privileges
REVOKE ALL ON TABLE public.books FROM anon;
GRANT SELECT ON TABLE public.books TO anon;
REVOKE ALL ON TABLE public.books FROM authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE public.books TO authenticated;

REVOKE ALL ON TABLE public.category_votes FROM anon;
GRANT SELECT ON TABLE public.category_votes TO anon;
REVOKE ALL ON TABLE public.category_votes FROM authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.category_votes TO authenticated;

REVOKE ALL ON TABLE public.context_notes FROM anon;
GRANT SELECT ON TABLE public.context_notes TO anon;
REVOKE ALL ON TABLE public.context_notes FROM authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.context_notes TO authenticated;

REVOKE ALL ON TABLE public.series_notes FROM anon;
GRANT SELECT ON TABLE public.series_notes TO anon;
REVOKE ALL ON TABLE public.series_notes FROM authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.series_notes TO authenticated;

REVOKE ALL ON TABLE public.book_recommendations FROM anon;
GRANT SELECT ON TABLE public.book_recommendations TO anon;
REVOKE ALL ON TABLE public.book_recommendations FROM authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.book_recommendations TO authenticated;

REVOKE ALL ON TABLE public.note_upvotes FROM anon;
GRANT SELECT ON TABLE public.note_upvotes TO anon;
REVOKE ALL ON TABLE public.note_upvotes FROM authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.note_upvotes TO authenticated;

REVOKE ALL ON TABLE public.series_note_upvotes FROM anon;
GRANT SELECT ON TABLE public.series_note_upvotes TO anon;
REVOKE ALL ON TABLE public.series_note_upvotes FROM authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.series_note_upvotes TO authenticated;

REVOKE ALL ON TABLE public.recommendation_upvotes FROM anon;
GRANT SELECT ON TABLE public.recommendation_upvotes TO anon;
REVOKE ALL ON TABLE public.recommendation_upvotes FROM authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.recommendation_upvotes TO authenticated;
