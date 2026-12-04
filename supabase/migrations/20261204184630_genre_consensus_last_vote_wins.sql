-- Keep imported metadata as the starting genre until reader votes exist.
-- Once votes do exist, consensus wins; a tied result follows the most recently
-- recorded reader genre. Existing ties with no timestamped reader vote retain
-- the already stored genre when it remains tied.
CREATE OR REPLACE FUNCTION private.resolve_book_genre_consensus()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  max_votes integer;
BEGIN
  SELECT max(
    CASE WHEN vote_count ~ '^[0-9]+$' THEN vote_count::integer ELSE 0 END
  )
  INTO max_votes
  FROM jsonb_each_text(coalesce(NEW.genre_votes, '{}'::jsonb)) AS votes(genre, vote_count);

  IF coalesce(max_votes, 0) < 1 THEN
    RETURN NEW;
  END IF;

  SELECT votes.genre
  INTO NEW.genre
  FROM jsonb_each_text(coalesce(NEW.genre_votes, '{}'::jsonb)) AS votes(genre, vote_count)
  LEFT JOIN LATERAL (
    SELECT max(reader_vote.updated_at) AS last_recorded_at
    FROM public.book_genre_votes AS reader_vote
    WHERE reader_vote.book_id = NEW.id
      AND reader_vote.genre = votes.genre
  ) AS recency ON true
  WHERE CASE
    WHEN votes.vote_count ~ '^[0-9]+$' THEN votes.vote_count::integer
    ELSE 0
  END = max_votes
  ORDER BY recency.last_recorded_at DESC NULLS LAST,
    coalesce(votes.genre = OLD.genre, false) DESC,
    votes.genre
  LIMIT 1;

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_resolve_book_genre_consensus
BEFORE UPDATE OF genre_votes ON public.books
FOR EACH ROW
EXECUTE FUNCTION private.resolve_book_genre_consensus();

-- Refresh existing summaries that have timestamped reader genre votes.
UPDATE public.books AS book
SET genre_votes = coalesce(book.genre_votes, '{}'::jsonb)
WHERE EXISTS (
  SELECT 1 FROM public.book_genre_votes AS reader_vote
  WHERE reader_vote.book_id = book.id
);
