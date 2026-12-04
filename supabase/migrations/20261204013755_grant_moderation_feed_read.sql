-- The moderation Reader Feed reads recent series notes and book suggestions.
GRANT SELECT ON TABLE public.series_notes, public.book_recommendations TO service_role;
