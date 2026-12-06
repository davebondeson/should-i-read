-- Private moderation workflow. Moderator access is provisioned explicitly by
-- inserting user UUIDs into moderator_roles through trusted SQL tooling.
CREATE TABLE public.moderator_roles (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  role text NOT NULL DEFAULT 'moderator' CHECK (role IN ('moderator', 'admin')),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.book_reports (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  book_id text NOT NULL,
  book_title text NOT NULL CHECK (length(book_title) <= 500),
  book_author text NOT NULL CHECK (length(book_author) <= 500),
  reporter_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  reason text NOT NULL CHECK (reason IN ('incorrect_info', 'spam', 'inappropriate', 'duplicate', 'other')),
  details text CHECK (details IS NULL OR length(details) <= 1000),
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'reviewing', 'resolved', 'dismissed')),
  assigned_to uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  moderator_note text CHECK (moderator_note IS NULL OR length(moderator_note) <= 2000),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX book_reports_queue_idx ON public.book_reports (status, created_at DESC);
CREATE INDEX book_reports_book_idx ON public.book_reports (book_id, created_at DESC);
CREATE UNIQUE INDEX book_reports_one_open_per_user_book_idx
  ON public.book_reports (book_id, reporter_id)
  WHERE reporter_id IS NOT NULL AND status IN ('open', 'reviewing');

CREATE TABLE public.user_restrictions (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  reason text NOT NULL CHECK (length(reason) <= 1000),
  expires_at timestamptz,
  created_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  revoked_at timestamptz,
  revoked_by uuid REFERENCES auth.users(id)
);

CREATE TABLE public.moderation_actions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  moderator_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  target_user_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  report_id uuid REFERENCES public.book_reports(id) ON DELETE SET NULL,
  action text NOT NULL CHECK (action IN ('report_status', 'restrict_user', 'unrestrict_user')),
  details jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX moderation_actions_recent_idx ON public.moderation_actions (created_at DESC);

CREATE OR REPLACE FUNCTION public.moderation_book_rankings()
RETURNS TABLE (book_id text, title text, author text, contributor_count integer, category_totals jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT b.id, b.title, b.author, COALESCE(b.contributor_count, 0),
    COALESCE((SELECT jsonb_object_agg(v.category, v.counts) FROM (
      SELECT cv.category, jsonb_object_agg(cv.severity, cv.n) AS counts
      FROM (SELECT category, severity, count(*) AS n FROM public.category_votes WHERE book_id = b.id GROUP BY category, severity) cv
      GROUP BY cv.category
    ) v), '{}'::jsonb)
  FROM public.books b
  WHERE COALESCE(b.contributor_count, 0) > 0
  ORDER BY COALESCE(b.contributor_count, 0) DESC, b.title
  LIMIT 30;
$$;
REVOKE ALL ON FUNCTION public.moderation_book_rankings() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.moderation_book_rankings() TO service_role;

ALTER TABLE public.moderator_roles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.book_reports ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.user_restrictions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.moderation_actions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.moderator_roles, public.book_reports, public.user_restrictions, public.moderation_actions FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.moderator_roles, public.book_reports, public.user_restrictions, public.moderation_actions TO service_role;

CREATE OR REPLACE FUNCTION private.is_current_user_restricted()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_restrictions r
    WHERE r.user_id = (SELECT auth.uid()) AND r.revoked_at IS NULL
      AND (r.expires_at IS NULL OR r.expires_at > now())
  );
$$;
REVOKE ALL ON FUNCTION private.is_current_user_restricted() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.is_current_user_restricted() TO authenticated;

CREATE OR REPLACE FUNCTION private.can_contribute_to_book(p_book_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT CASE
    WHEN (SELECT auth.uid()) IS NULL THEN false
    WHEN (SELECT private.is_current_user_restricted()) THEN false
    WHEN (SELECT private.is_verified_user()) THEN true
    WHEN EXISTS (SELECT 1 FROM public.category_votes v WHERE v.user_id = (SELECT auth.uid()) AND v.book_id = p_book_id) THEN true
    WHEN EXISTS (SELECT 1 FROM public.context_notes n WHERE n.user_id = (SELECT auth.uid()) AND n.book_id = p_book_id) THEN true
    WHEN EXISTS (SELECT 1 FROM public.series_notes sn WHERE sn.user_id = (SELECT auth.uid()) AND sn.book_id = p_book_id) THEN true
    WHEN EXISTS (SELECT 1 FROM public.book_recommendations br WHERE br.user_id = (SELECT auth.uid()) AND br.book_id = p_book_id) THEN true
    ELSE (
      SELECT count(DISTINCT recent.book_id) < 2 FROM (
        SELECT book_id FROM public.category_votes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
        UNION SELECT book_id FROM public.context_notes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
        UNION SELECT book_id FROM public.series_notes WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
        UNION SELECT book_id FROM public.book_recommendations WHERE user_id = (SELECT auth.uid()) AND created_at > now() - interval '24 hours'
      ) recent
    )
  END;
$$;
REVOKE ALL ON FUNCTION private.can_contribute_to_book(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.can_contribute_to_book(text) TO authenticated;

-- Restrictive policies are ANDed with existing contribution policies, so a
-- restriction also blocks edits and votes that do not use can_contribute_to_book.
DO $$
DECLARE table_name text;
BEGIN
  FOREACH table_name IN ARRAY ARRAY['category_votes','context_notes','series_notes','book_recommendations','note_upvotes','series_note_upvotes','recommendation_upvotes'] LOOP
    EXECUTE format('DROP POLICY IF EXISTS block_restricted_insert ON public.%I', table_name);
    EXECUTE format('DROP POLICY IF EXISTS block_restricted_update ON public.%I', table_name);
    EXECUTE format('DROP POLICY IF EXISTS block_restricted_delete ON public.%I', table_name);
    EXECUTE format('CREATE POLICY block_restricted_insert ON public.%I AS RESTRICTIVE FOR INSERT TO authenticated WITH CHECK (NOT (SELECT private.is_current_user_restricted()))', table_name);
    EXECUTE format('CREATE POLICY block_restricted_update ON public.%I AS RESTRICTIVE FOR UPDATE TO authenticated USING (NOT (SELECT private.is_current_user_restricted())) WITH CHECK (NOT (SELECT private.is_current_user_restricted()))', table_name);
    EXECUTE format('CREATE POLICY block_restricted_delete ON public.%I AS RESTRICTIVE FOR DELETE TO authenticated USING (NOT (SELECT private.is_current_user_restricted()))', table_name);
  END LOOP;
END;
$$;

DROP POLICY IF EXISTS block_restricted_book_insert ON public.books;
CREATE POLICY block_restricted_book_insert ON public.books AS RESTRICTIVE
  FOR INSERT TO authenticated WITH CHECK (NOT (SELECT private.is_current_user_restricted()));
DROP POLICY IF EXISTS block_restricted_book_update ON public.books;
CREATE POLICY block_restricted_book_update ON public.books AS RESTRICTIVE
  FOR UPDATE TO authenticated USING (NOT (SELECT private.is_current_user_restricted()))
  WITH CHECK (NOT (SELECT private.is_current_user_restricted()));

