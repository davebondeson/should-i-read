-- Guest contribution quotas use created_at to enforce rolling 24-hour limits.
-- Client-submitted timestamps must never decide whether a contribution counts.
CREATE OR REPLACE FUNCTION private.enforce_server_owned_contribution_timestamp()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.created_at := pg_catalog.now();
  ELSIF TG_OP = 'UPDATE' THEN
    NEW.created_at := OLD.created_at;
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.enforce_server_owned_contribution_timestamp()
  FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_server_owned_contribution_timestamp ON public.category_votes;
CREATE TRIGGER trg_server_owned_contribution_timestamp
  BEFORE INSERT OR UPDATE OF created_at ON public.category_votes
  FOR EACH ROW
  EXECUTE FUNCTION private.enforce_server_owned_contribution_timestamp();

DROP TRIGGER IF EXISTS trg_server_owned_contribution_timestamp ON public.context_notes;
CREATE TRIGGER trg_server_owned_contribution_timestamp
  BEFORE INSERT OR UPDATE OF created_at ON public.context_notes
  FOR EACH ROW
  EXECUTE FUNCTION private.enforce_server_owned_contribution_timestamp();

DROP TRIGGER IF EXISTS trg_server_owned_contribution_timestamp ON public.series_notes;
CREATE TRIGGER trg_server_owned_contribution_timestamp
  BEFORE INSERT OR UPDATE OF created_at ON public.series_notes
  FOR EACH ROW
  EXECUTE FUNCTION private.enforce_server_owned_contribution_timestamp();

DROP TRIGGER IF EXISTS trg_server_owned_contribution_timestamp ON public.book_recommendations;
CREATE TRIGGER trg_server_owned_contribution_timestamp
  BEFORE INSERT OR UPDATE OF created_at ON public.book_recommendations
  FOR EACH ROW
  EXECUTE FUNCTION private.enforce_server_owned_contribution_timestamp();

DROP TRIGGER IF EXISTS trg_server_owned_contribution_timestamp ON public.book_genre_votes;
CREATE TRIGGER trg_server_owned_contribution_timestamp
  BEFORE INSERT OR UPDATE OF created_at ON public.book_genre_votes
  FOR EACH ROW
  EXECUTE FUNCTION private.enforce_server_owned_contribution_timestamp();

DROP TRIGGER IF EXISTS trg_server_owned_contribution_timestamp ON private.book_series_contributions;
CREATE TRIGGER trg_server_owned_contribution_timestamp
  BEFORE INSERT OR UPDATE OF created_at ON private.book_series_contributions
  FOR EACH ROW
  EXECUTE FUNCTION private.enforce_server_owned_contribution_timestamp();
