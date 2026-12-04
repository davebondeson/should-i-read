-- Serialize first-time inserts for the same book ID. Concurrent readers can
-- still add their ratings, while only one transaction creates the catalog row.
CREATE OR REPLACE FUNCTION private.serialize_book_insert()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(NEW.id, 1));
  IF EXISTS (SELECT 1 FROM public.books WHERE id = NEW.id) THEN
    RETURN NULL;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.serialize_book_insert() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_serialize_book_insert ON public.books;
CREATE TRIGGER trg_serialize_book_insert
  BEFORE INSERT ON public.books
  FOR EACH ROW EXECUTE FUNCTION private.serialize_book_insert();

CREATE POLICY book_genre_votes_deny_client_access ON public.book_genre_votes
  AS RESTRICTIVE FOR ALL TO anon, authenticated
  USING (false) WITH CHECK (false);
