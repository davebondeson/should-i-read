-- Keep the moderator keyword queue indexed instead of rescanning every note.
CREATE TABLE public.moderation_flagged_notes (
  note_id uuid PRIMARY KEY REFERENCES public.context_notes(id) ON DELETE CASCADE,
  flagged_terms text[] NOT NULL,
  scanned_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.moderation_flagged_notes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.moderation_flagged_notes FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.moderation_flagged_notes TO service_role;
CREATE POLICY moderation_flagged_notes_deny_client_access ON public.moderation_flagged_notes
  AS RESTRICTIVE FOR ALL TO anon, authenticated
  USING (false) WITH CHECK (false);
CREATE INDEX moderation_flagged_notes_recent_idx ON public.moderation_flagged_notes (scanned_at DESC);

CREATE OR REPLACE FUNCTION private.find_review_terms(note_text text)
RETURNS text[]
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  normalized text;
  review_term text;
  pattern text;
  char_index integer;
  matches text[] := ARRAY[]::text[];
  review_terms text[] := ARRAY[
    'nigger', 'nigga', 'faggot', 'tranny', 'kike', 'chink', 'spic', 'wetback',
    'gook', 'raghead', 'coon', 'retard', 'dyke', 'heeb', 'paki', 'beaner'
  ];
BEGIN
  IF note_text IS NULL OR note_text = '' THEN
    RETURN matches;
  END IF;

  normalized := lower(normalize(note_text, NFKD));
  normalized := regexp_replace(normalized, U&'[\0300-\036f\200b-\200f\feff]', '', 'g');
  normalized := replace(normalized, '0', 'o');
  normalized := replace(normalized, '1', 'i');
  normalized := replace(normalized, '3', 'e');
  normalized := replace(normalized, '4', 'a');
  normalized := replace(normalized, '5', 's');
  normalized := replace(normalized, '7', 't');
  normalized := regexp_replace(normalized, '(.)\1{2,}', '\1\1', 'g');
  normalized := btrim(regexp_replace(normalized, '[^a-z0-9]+', ' ', 'g'));

  FOREACH review_term IN ARRAY review_terms LOOP
    pattern := '(^| )';
    FOR char_index IN 1..length(review_term) LOOP
      pattern := pattern || substr(review_term, char_index, 1);
      IF char_index < length(review_term) THEN pattern := pattern || '\s*'; END IF;
    END LOOP;
    pattern := pattern || '(s|es|ed|ing)?( |$)';
    IF normalized ~ pattern THEN
      matches := array_append(matches, review_term);
    END IF;
  END LOOP;
  RETURN matches;
END;
$$;
REVOKE ALL ON FUNCTION private.find_review_terms(text) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION private.sync_moderation_note_flags()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  matched_terms text[];
BEGIN
  IF TG_OP = 'DELETE' THEN
    DELETE FROM public.moderation_flagged_notes WHERE note_id = OLD.id;
    RETURN OLD;
  END IF;

  matched_terms := private.find_review_terms(NEW.note_text);
  IF cardinality(matched_terms) > 0 THEN
    INSERT INTO public.moderation_flagged_notes (note_id, flagged_terms, scanned_at)
    VALUES (NEW.id, matched_terms, now())
    ON CONFLICT (note_id) DO UPDATE
      SET flagged_terms = EXCLUDED.flagged_terms, scanned_at = EXCLUDED.scanned_at;
  ELSE
    DELETE FROM public.moderation_flagged_notes WHERE note_id = NEW.id;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.sync_moderation_note_flags() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_sync_moderation_note_flags ON public.context_notes;
CREATE TRIGGER trg_sync_moderation_note_flags
  AFTER INSERT OR UPDATE OF note_text OR DELETE ON public.context_notes
  FOR EACH ROW EXECUTE FUNCTION private.sync_moderation_note_flags();

INSERT INTO public.moderation_flagged_notes (note_id, flagged_terms, scanned_at)
SELECT id, private.find_review_terms(note_text), now()
FROM public.context_notes
WHERE cardinality(private.find_review_terms(note_text)) > 0
ON CONFLICT (note_id) DO UPDATE
  SET flagged_terms = EXCLUDED.flagged_terms, scanned_at = EXCLUDED.scanned_at;
