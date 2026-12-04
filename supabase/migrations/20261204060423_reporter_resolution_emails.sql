-- Store a reporter-facing resolution message separately from the moderator's
-- private note, and queue one transactional notification per resolution.
ALTER TABLE public.book_reports
  ADD COLUMN reporter_message text CHECK (reporter_message IS NULL OR length(reporter_message) <= 2000),
  ADD COLUMN resolution_count integer NOT NULL DEFAULT 0 CHECK (resolution_count >= 0);

CREATE TABLE public.reporter_email_outbox (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  report_id uuid NOT NULL REFERENCES public.book_reports(id) ON DELETE CASCADE,
  resolution_number integer NOT NULL CHECK (resolution_number > 0),
  reporter_user_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  moderator_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  book_title text NOT NULL CHECK (length(book_title) <= 500),
  book_author text NOT NULL CHECK (length(book_author) <= 500),
  message text NOT NULL CHECK (length(btrim(message)) BETWEEN 1 AND 2000),
  status text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'sending', 'sent', 'failed', 'unavailable')),
  attempts integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  last_error text CHECK (last_error IS NULL OR length(last_error) <= 500),
  provider_message_id text CHECK (provider_message_id IS NULL OR length(provider_message_id) <= 500),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  sent_at timestamptz,
  UNIQUE (report_id, resolution_number)
);
CREATE INDEX reporter_email_outbox_queue_idx
  ON public.reporter_email_outbox (status, created_at DESC)
  WHERE status IN ('queued', 'failed', 'unavailable');

ALTER TABLE public.reporter_email_outbox ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.reporter_email_outbox FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.reporter_email_outbox TO service_role;

ALTER TABLE public.moderation_actions
  DROP CONSTRAINT IF EXISTS moderation_actions_action_check;
ALTER TABLE public.moderation_actions
  ADD CONSTRAINT moderation_actions_action_check
  CHECK (action IN (
    'report_status', 'restrict_user', 'unrestrict_user', 'remove_context_note',
    'hide_note', 'restore_note', 'hide_user_notes', 'restore_user_notes',
    'ban_and_hide_user_notes', 'reporter_email_sent', 'reporter_email_failed',
    'reporter_email_unavailable'
  ));

CREATE OR REPLACE FUNCTION public.moderation_update_report(
  p_moderator_id uuid,
  p_report_id uuid,
  p_status text,
  p_moderator_note text,
  p_reporter_message text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_report public.book_reports%ROWTYPE;
  v_resolution_number integer;
  v_outbox_id uuid;
BEGIN
  IF p_moderator_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.moderator_roles WHERE user_id = p_moderator_id
  ) THEN
    RAISE EXCEPTION 'Moderator access required' USING ERRCODE = '42501';
  END IF;
  IF p_status NOT IN ('open', 'reviewing', 'resolved', 'dismissed')
     OR length(coalesce(p_moderator_note, '')) > 2000
     OR length(coalesce(p_reporter_message, '')) > 2000 THEN
    RAISE EXCEPTION 'Invalid report update' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_report
  FROM public.book_reports
  WHERE id = p_report_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Report not found' USING ERRCODE = 'P0002';
  END IF;
  IF p_status = 'resolved' AND v_report.status <> 'resolved'
     AND v_report.reporter_id IS NOT NULL
     AND length(btrim(coalesce(p_reporter_message, ''))) = 0 THEN
    RAISE EXCEPTION 'Add a message for the reporter before resolving this report' USING ERRCODE = '22023';
  END IF;

  v_resolution_number := v_report.resolution_count
    + CASE WHEN p_status = 'resolved' AND v_report.status <> 'resolved' THEN 1 ELSE 0 END;

  UPDATE public.book_reports
  SET status = p_status,
      moderator_note = nullif(btrim(p_moderator_note), ''),
      reporter_message = CASE WHEN p_status = 'resolved'
        THEN nullif(btrim(p_reporter_message), '') ELSE reporter_message END,
      resolution_count = v_resolution_number,
      assigned_to = CASE WHEN p_status = 'open' THEN NULL ELSE p_moderator_id END,
      updated_at = now()
  WHERE id = p_report_id;

  INSERT INTO public.moderation_actions (moderator_id, report_id, action, details)
  VALUES (p_moderator_id, p_report_id, 'report_status', jsonb_build_object(
    'status', p_status,
    'note', nullif(btrim(p_moderator_note), ''),
    'resolution_number', v_resolution_number
  ));

  IF p_status = 'resolved' AND v_report.status <> 'resolved' AND v_report.reporter_id IS NOT NULL THEN
    INSERT INTO public.reporter_email_outbox (
      report_id, resolution_number, reporter_user_id, moderator_id,
      book_title, book_author, message
    ) VALUES (
      p_report_id, v_resolution_number, v_report.reporter_id, p_moderator_id,
      v_report.book_title, v_report.book_author, btrim(p_reporter_message)
    )
    ON CONFLICT (report_id, resolution_number) DO NOTHING
    RETURNING id INTO v_outbox_id;
  END IF;

  RETURN jsonb_build_object(
    'status', p_status,
    'notification_id', v_outbox_id,
    'resolution_number', v_resolution_number,
    'notification_status', CASE WHEN v_report.reporter_id IS NULL AND p_status = 'resolved'
      THEN 'unavailable' ELSE NULL END
  );
END;
$$;
REVOKE ALL ON FUNCTION public.moderation_update_report(uuid, uuid, text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.moderation_update_report(uuid, uuid, text, text, text) TO service_role;

-- Claiming is atomic, so simultaneous retries cannot send duplicate messages.
CREATE OR REPLACE FUNCTION public.moderation_claim_reporter_email(p_outbox_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_email public.reporter_email_outbox%ROWTYPE;
BEGIN
  UPDATE public.reporter_email_outbox e
  SET status = 'sending', attempts = attempts + 1, last_error = NULL, updated_at = now()
  WHERE e.id = p_outbox_id
    AND (e.status IN ('queued', 'failed') OR (e.status = 'sending' AND e.updated_at < now() - interval '5 minutes'))
  RETURNING e.* INTO v_email;
  IF NOT FOUND THEN RETURN NULL; END IF;
  RETURN jsonb_build_object(
    'id', v_email.id, 'report_id', v_email.report_id,
    'resolution_number', v_email.resolution_number,
    'reporter_user_id', v_email.reporter_user_id,
    'moderator_id', v_email.moderator_id,
    'book_title', v_email.book_title, 'book_author', v_email.book_author,
    'message', v_email.message, 'attempts', v_email.attempts
  );
END;
$$;
REVOKE ALL ON FUNCTION public.moderation_claim_reporter_email(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.moderation_claim_reporter_email(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.moderation_complete_reporter_email(
  p_outbox_id uuid,
  p_status text,
  p_moderator_id uuid,
  p_provider_message_id text DEFAULT NULL,
  p_error text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_email public.reporter_email_outbox%ROWTYPE;
  v_action text;
BEGIN
  IF p_moderator_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.moderator_roles WHERE user_id = p_moderator_id
  ) THEN
    RAISE EXCEPTION 'Moderator access required' USING ERRCODE = '42501';
  END IF;
  IF p_status NOT IN ('sent', 'failed', 'unavailable') THEN
    RAISE EXCEPTION 'Invalid notification result' USING ERRCODE = '22023';
  END IF;
  UPDATE public.reporter_email_outbox e
  SET status = p_status,
      provider_message_id = CASE WHEN p_status = 'sent' THEN left(p_provider_message_id, 500) ELSE provider_message_id END,
      last_error = CASE WHEN p_status = 'sent' THEN NULL ELSE left(coalesce(p_error, 'Email could not be sent'), 500) END,
      sent_at = CASE WHEN p_status = 'sent' THEN now() ELSE NULL END,
      updated_at = now()
  WHERE e.id = p_outbox_id AND e.status = 'sending'
  RETURNING e.* INTO v_email;
  IF NOT FOUND THEN
    SELECT * INTO v_email FROM public.reporter_email_outbox WHERE id = p_outbox_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Email notice not found' USING ERRCODE = 'P0002'; END IF;
    RETURN jsonb_build_object('status', v_email.status);
  END IF;
  v_action := CASE p_status
    WHEN 'sent' THEN 'reporter_email_sent'
    WHEN 'unavailable' THEN 'reporter_email_unavailable'
    ELSE 'reporter_email_failed'
  END;
  INSERT INTO public.moderation_actions (moderator_id, target_user_id, report_id, action, details)
  VALUES (p_moderator_id, v_email.reporter_user_id, v_email.report_id, v_action,
    jsonb_build_object('resolution_number', v_email.resolution_number, 'attempts', v_email.attempts));
  RETURN jsonb_build_object('status', p_status);
END;
$$;
REVOKE ALL ON FUNCTION public.moderation_complete_reporter_email(uuid, text, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.moderation_complete_reporter_email(uuid, text, uuid, text, text) TO service_role;
