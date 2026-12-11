-- Limit guest context-note submissions across inline and rating-modal flows.
-- Existing notes remain readable; editing an existing note does not insert a row
-- and therefore does not consume another guest note submission.
CREATE OR REPLACE FUNCTION public.enforce_guest_context_note_limit()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  request_user_id uuid := (SELECT auth.uid());
  recent_note_count integer;
BEGIN
  IF request_user_id IS NULL OR (SELECT private.is_verified_user()) THEN
    RETURN NEW;
  END IF;

  IF NEW.user_id IS DISTINCT FROM request_user_id THEN
    RAISE EXCEPTION 'Context notes must belong to the current reader'
      USING ERRCODE = '42501';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(request_user_id::text || ':guest-context-note-limit', 0)
  );

  -- An upsert of an existing note is an edit, not a new submission.
  IF EXISTS (
    SELECT 1 FROM public.context_notes n
    WHERE n.id = NEW.id AND n.user_id = request_user_id
  ) THEN
    RETURN NEW;
  END IF;

  SELECT count(*)::integer
  INTO recent_note_count
  FROM public.context_notes n
  WHERE n.user_id = request_user_id
    AND n.created_at > pg_catalog.now() - interval '24 hours';

  IF recent_note_count >= 2 THEN
    RAISE EXCEPTION 'Guest readers may add two context notes per rolling 24 hours'
      USING ERRCODE = '42501';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.enforce_guest_context_note_limit()
  FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_guest_context_note_limit ON public.context_notes;
CREATE TRIGGER trg_guest_context_note_limit
  BEFORE INSERT ON public.context_notes
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_guest_context_note_limit();

CREATE INDEX IF NOT EXISTS context_notes_user_created_at_idx
  ON public.context_notes (user_id, created_at DESC)
  WHERE user_id IS NOT NULL;
