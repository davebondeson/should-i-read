-- Curated series membership is separate from reader-written series notes.
-- The public can read linked books; only trusted database operators can curate them.
CREATE TABLE IF NOT EXISTS public.book_series (
  id text PRIMARY KEY,
  name text NOT NULL CHECK (length(trim(name)) BETWEEN 1 AND 120),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.book_series_books (
  series_id text NOT NULL REFERENCES public.book_series(id) ON DELETE CASCADE,
  book_id text NOT NULL REFERENCES public.books(id) ON DELETE CASCADE,
  volume_number smallint NOT NULL CHECK (volume_number > 0),
  PRIMARY KEY (series_id, book_id),
  UNIQUE (series_id, volume_number)
);

CREATE INDEX IF NOT EXISTS book_series_books_book_id_idx
  ON public.book_series_books (book_id, series_id);

ALTER TABLE public.book_series ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.book_series_books ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.book_series, public.book_series_books FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.book_series, public.book_series_books TO anon, authenticated;

DROP POLICY IF EXISTS book_series_read_public ON public.book_series;
CREATE POLICY book_series_read_public ON public.book_series
  FOR SELECT TO anon, authenticated USING (true);

DROP POLICY IF EXISTS book_series_books_read_public ON public.book_series_books;
CREATE POLICY book_series_books_read_public ON public.book_series_books
  FOR SELECT TO anon, authenticated USING (true);

CREATE OR REPLACE FUNCTION public.get_public_book_series(p_book_id text)
RETURNS TABLE (
  series_id text,
  series_name text,
  volume_number smallint,
  book_id text,
  book_title text,
  book_author text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT s.id, s.name, member.volume_number, b.id, b.title, b.author
  FROM public.book_series_books AS current_member
  JOIN public.book_series AS s ON s.id = current_member.series_id
  JOIN public.book_series_books AS member ON member.series_id = s.id
  JOIN public.books AS b ON b.id = member.book_id
  WHERE current_member.book_id = p_book_id
  ORDER BY s.name, member.volume_number;
$$;

REVOKE ALL ON FUNCTION public.get_public_book_series(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_book_series(text) TO anon, authenticated;

-- Seed the seven already indexed Harry Potter books, in reading order.
INSERT INTO public.book_series (id, name)
VALUES ('harry-potter', 'Harry Potter')
ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name;

INSERT INTO public.book_series_books (series_id, book_id, volume_number)
VALUES
  ('harry-potter', 'ol-worksOL82563W', 1), -- Philosopher's Stone
  ('harry-potter', 'ol-worksOL82537W', 2), -- Chamber of Secrets
  ('harry-potter', 'ol-worksOL82536W', 3), -- Prisoner of Azkaban
  ('harry-potter', 'gb-etukl7GfrxQC', 4),   -- Goblet of Fire
  ('harry-potter', 'ol-worksOL82548W', 5), -- Order of the Phoenix
  ('harry-potter', 'ol-worksOL82565W', 6), -- Half-Blood Prince
  ('harry-potter', 'gb-JHEkAQAAMAAJ', 7)   -- Deathly Hallows
ON CONFLICT (series_id, book_id) DO UPDATE
SET volume_number = EXCLUDED.volume_number;
