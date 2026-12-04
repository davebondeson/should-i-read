-- Keep moderation reversible: hide note content from readers without erasing it.
ALTER TABLE public.context_notes
  ADD COLUMN IF NOT EXISTS moderation_hidden_at timestamptz,
  ADD COLUMN IF NOT EXISTS moderation_hidden_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS moderation_hidden_reason text;

ALTER TABLE public.series_notes
  ADD COLUMN IF NOT EXISTS moderation_hidden_at timestamptz,
  ADD COLUMN IF NOT EXISTS moderation_hidden_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS moderation_hidden_reason text;

CREATE INDEX IF NOT EXISTS context_notes_hidden_created_idx
  ON public.context_notes (moderation_hidden_at DESC, created_at DESC)
  WHERE moderation_hidden_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS series_notes_hidden_created_idx
  ON public.series_notes (moderation_hidden_at DESC, created_at DESC)
  WHERE moderation_hidden_at IS NOT NULL;

-- Restrictive filters ensure public and authenticated reads cannot expose a
-- hidden note even if a future permissive SELECT policy is added.
DROP POLICY IF EXISTS hide_moderated_notes_from_public ON public.context_notes;
CREATE POLICY hide_moderated_notes_from_public ON public.context_notes
  AS RESTRICTIVE FOR SELECT TO anon, authenticated
  USING (moderation_hidden_at IS NULL);

DROP POLICY IF EXISTS hide_moderated_notes_from_public ON public.series_notes;
CREATE POLICY hide_moderated_notes_from_public ON public.series_notes
  AS RESTRICTIVE FOR SELECT TO anon, authenticated
  USING (moderation_hidden_at IS NULL);

ALTER TABLE public.moderation_actions
  DROP CONSTRAINT IF EXISTS moderation_actions_action_check;
ALTER TABLE public.moderation_actions
  ADD CONSTRAINT moderation_actions_action_check
  CHECK (action IN (
    'report_status', 'restrict_user', 'unrestrict_user', 'remove_context_note',
    'hide_note', 'restore_note', 'hide_user_notes', 'restore_user_notes',
    'ban_and_hide_user_notes'
  ));

-- This RPC is callable only with the service role from the moderator function.
-- It validates the moderator again, updates either one note or all notes owned
-- by one reader, and writes the audit record in the same database transaction.
CREATE OR REPLACE FUNCTION public.moderation_set_note_visibility(
  p_moderator_id uuid,
  p_hidden boolean,
  p_reason text DEFAULT NULL,
  p_user_id uuid DEFAULT NULL,
  p_note_id uuid DEFAULT NULL,
  p_note_type text DEFAULT NULL,
  p_ban boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  context_count integer := 0;
  series_count integer := 0;
  target_id uuid := p_user_id;
  action_name text;
BEGIN
  IF p_moderator_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.moderator_roles WHERE user_id = p_moderator_id
  ) THEN
    RAISE EXCEPTION 'Moderator access required' USING ERRCODE = '42501';
  END IF;
  IF p_reason IS NOT NULL AND length(btrim(p_reason)) > 1000 THEN
    RAISE EXCEPTION 'Reason is too long' USING ERRCODE = '22023';
  END IF;
  IF p_hidden IS NULL OR (p_hidden AND length(btrim(coalesce(p_reason, ''))) < 3) THEN
    RAISE EXCEPTION 'Add a short reason when hiding a note' USING ERRCODE = '22023';
  END IF;

  IF p_note_id IS NOT NULL THEN
    IF p_user_id IS NOT NULL OR p_ban OR p_note_type IS NULL OR p_note_type NOT IN ('context', 'series') THEN
      RAISE EXCEPTION 'Choose a valid note action' USING ERRCODE = '22023';
    END IF;
    IF p_note_type = 'context' THEN
      UPDATE public.context_notes
      SET moderation_hidden_at = CASE WHEN p_hidden THEN now() ELSE NULL END,
          moderation_hidden_by = CASE WHEN p_hidden THEN p_moderator_id ELSE NULL END,
          moderation_hidden_reason = CASE WHEN p_hidden THEN nullif(btrim(p_reason), '') ELSE NULL END
      WHERE id = p_note_id
        AND ((p_hidden AND moderation_hidden_at IS NULL) OR (NOT p_hidden AND moderation_hidden_at IS NOT NULL))
      RETURNING user_id INTO target_id;
      GET DIAGNOSTICS context_count = ROW_COUNT;
    ELSE
      UPDATE public.series_notes
      SET moderation_hidden_at = CASE WHEN p_hidden THEN now() ELSE NULL END,
          moderation_hidden_by = CASE WHEN p_hidden THEN p_moderator_id ELSE NULL END,
          moderation_hidden_reason = CASE WHEN p_hidden THEN nullif(btrim(p_reason), '') ELSE NULL END
      WHERE id = p_note_id
        AND ((p_hidden AND moderation_hidden_at IS NULL) OR (NOT p_hidden AND moderation_hidden_at IS NOT NULL))
      RETURNING user_id INTO target_id;
      GET DIAGNOSTICS series_count = ROW_COUNT;
    END IF;
    IF context_count + series_count = 0 THEN
      RAISE EXCEPTION 'Note not found or already in that state' USING ERRCODE = 'P0002';
    END IF;
    action_name := CASE WHEN p_hidden THEN 'hide_note' ELSE 'restore_note' END;
  ELSE
    IF p_user_id IS NULL OR p_user_id = p_moderator_id OR p_note_type IS NOT NULL THEN
      RAISE EXCEPTION 'Choose a valid reader' USING ERRCODE = '22023';
    END IF;
    UPDATE public.context_notes
    SET moderation_hidden_at = CASE WHEN p_hidden THEN now() ELSE NULL END,
        moderation_hidden_by = CASE WHEN p_hidden THEN p_moderator_id ELSE NULL END,
        moderation_hidden_reason = CASE WHEN p_hidden THEN nullif(btrim(p_reason), '') ELSE NULL END
    WHERE user_id = p_user_id
      AND ((p_hidden AND moderation_hidden_at IS NULL) OR (NOT p_hidden AND moderation_hidden_at IS NOT NULL));
    GET DIAGNOSTICS context_count = ROW_COUNT;
    UPDATE public.series_notes
    SET moderation_hidden_at = CASE WHEN p_hidden THEN now() ELSE NULL END,
        moderation_hidden_by = CASE WHEN p_hidden THEN p_moderator_id ELSE NULL END,
        moderation_hidden_reason = CASE WHEN p_hidden THEN nullif(btrim(p_reason), '') ELSE NULL END
    WHERE user_id = p_user_id
      AND ((p_hidden AND moderation_hidden_at IS NULL) OR (NOT p_hidden AND moderation_hidden_at IS NOT NULL));
    GET DIAGNOSTICS series_count = ROW_COUNT;

    IF p_ban AND NOT p_hidden THEN
      RAISE EXCEPTION 'A ban must hide notes' USING ERRCODE = '22023';
    END IF;
    IF p_ban THEN
      INSERT INTO public.user_restrictions (user_id, reason, expires_at, created_by, created_at, revoked_at, revoked_by)
      VALUES (p_user_id, coalesce(nullif(btrim(p_reason), ''), 'Moderator ban'), NULL, p_moderator_id, now(), NULL, NULL)
      ON CONFLICT (user_id) DO UPDATE SET
        reason = EXCLUDED.reason, expires_at = NULL, created_by = EXCLUDED.created_by,
        created_at = EXCLUDED.created_at, revoked_at = NULL, revoked_by = NULL;
      action_name := 'ban_and_hide_user_notes';
    ELSE
      action_name := CASE WHEN p_hidden THEN 'hide_user_notes' ELSE 'restore_user_notes' END;
    END IF;
  END IF;

  INSERT INTO public.moderation_actions (moderator_id, target_user_id, action, details)
  VALUES (
    p_moderator_id,
    target_id,
    action_name,
    jsonb_build_object(
      'context_notes', context_count,
      'series_notes', series_count,
      'reason', nullif(btrim(p_reason), ''),
      'note_id', p_note_id,
      'note_type', p_note_type
    )
  );
  RETURN jsonb_build_object('context_notes', context_count, 'series_notes', series_count, 'action', action_name);
END;
$$;

REVOKE ALL ON FUNCTION public.moderation_set_note_visibility(uuid, boolean, text, uuid, uuid, text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.moderation_set_note_visibility(uuid, boolean, text, uuid, uuid, text, boolean) TO service_role;

-- One combined, paginated review per contribution type. User IDs are returned
-- only to the service-role Edge Function after moderator authorization.
CREATE OR REPLACE FUNCTION public.moderation_get_book_notes(
  p_book_id text,
  p_note_type text,
  p_offset integer DEFAULT 0,
  p_limit integer DEFAULT 50
)
RETURNS TABLE (
  id uuid,
  user_id uuid,
  book_id text,
  note_type text,
  category text,
  note_text text,
  spoiler boolean,
  created_at timestamptz,
  moderation_hidden_at timestamptz,
  moderation_hidden_reason text,
  total_count bigint
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_note_type NOT IN ('context', 'series') OR p_offset < 0 OR p_limit < 1 OR p_limit > 100 THEN
    RAISE EXCEPTION 'Invalid note page' USING ERRCODE = '22023';
  END IF;
  IF p_note_type = 'context' THEN
    RETURN QUERY
      SELECT n.id, n.user_id, n.book_id, 'context'::text, n.category, n.note_text,
             n.spoiler, n.created_at, n.moderation_hidden_at, n.moderation_hidden_reason,
             count(*) OVER ()
      FROM public.context_notes n WHERE n.book_id = p_book_id
      ORDER BY n.created_at DESC, n.id DESC OFFSET p_offset LIMIT p_limit;
  ELSE
    RETURN QUERY
      SELECT n.id, n.user_id, n.book_id, 'series'::text, NULL::text, n.note_text,
             n.spoiler, n.created_at, n.moderation_hidden_at, n.moderation_hidden_reason,
             count(*) OVER ()
      FROM public.series_notes n WHERE n.book_id = p_book_id
      ORDER BY n.created_at DESC, n.id DESC OFFSET p_offset LIMIT p_limit;
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.moderation_get_book_notes(text, text, integer, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.moderation_get_book_notes(text, text, integer, integer) TO service_role;
