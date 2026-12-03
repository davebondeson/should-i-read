-- The moderation Edge Function uses the service role to read aggregate metrics.
-- Keep browser roles restricted; grant only the server-side role the needed SELECT access.
GRANT SELECT ON TABLE public.books, public.category_votes, public.context_notes TO service_role;
