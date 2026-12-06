-- Fill missing cover metadata for series books already in the index.
-- Match the existing row by id, title, and author; only replace blank/placeholder covers.
UPDATE public.books AS b
SET cover_url = v.cover_url,
    isbn = COALESCE(NULLIF(BTRIM(b.isbn), ''), v.isbn)
FROM (VALUES
  ('series-riftwar-darkness-at-sethanon', 'A Darkness at Sethanon', 'Raymond E. Feist', 'https://covers.openlibrary.org/b/olid/OL7883162M-M.jpg?default=false', '9780586066881'),
  ('series-hunger-games-catching-fire', 'Catching Fire', 'Suzanne Collins', 'https://covers.openlibrary.org/b/olid/OL40281282M-M.jpg?default=false', '9780439023498'),
  ('series-dune-chapterhouse-dune', 'Chapterhouse: Dune', 'Frank Herbert', 'https://covers.openlibrary.org/b/olid/OL7569409M-M.jpg?default=false', '9780450058868'),
  ('series-dune-children-of-dune', 'Children of Dune', 'Frank Herbert', 'https://covers.openlibrary.org/b/olid/OL7501461M-M.jpg?default=false', '9780425054727'),
  ('series-ender-children-of-the-mind', 'Children of the Mind', 'Orson Scott Card', 'https://covers.openlibrary.org/b/olid/OL9376736M-M.jpg?default=false', '9780812522396'),
  ('series-dune-god-emperor-of-dune', 'God Emperor of Dune', 'Frank Herbert', 'https://covers.openlibrary.org/b/olid/OL23158590M-M.jpg?default=false', '9780441016310'),
  ('series-dune-heretics-of-dune', 'Heretics of Dune', 'Frank Herbert', 'https://covers.openlibrary.org/b/olid/OL7878771M-M.jpg?default=false', '9780575074897'),
  ('series-hunger-games-mockingjay', 'Mockingjay', 'Suzanne Collins', 'https://covers.openlibrary.org/b/olid/OL26332553M-M.jpg?default=false', '9780439023511'),
  ('series-stormlight-rhythm-of-war', 'Rhythm of War', 'Brandon Sanderson', 'https://covers.openlibrary.org/b/olid/OL31841310M-M.jpg?default=false', '9781250757302'),
  ('series-memory-sorrow-stone-of-farewell', 'Stone of Farewell', 'Tad Williams', 'https://covers.openlibrary.org/b/olid/OL8195830M-M.jpg?default=false', '9780886774806'),
  ('series-hunger-games-sunrise', 'Sunrise on the Reaping', 'Suzanne Collins', 'https://covers.openlibrary.org/b/olid/OL57471385M-M.jpg?default=false', '9780702340581'),
  ('series-hunger-games-ballad', 'The Ballad of Songbirds and Snakes', 'Suzanne Collins', 'https://covers.openlibrary.org/b/olid/OL28014025M-M.jpg?default=false', '9781338635171'),
  ('series-mistborn-hero-of-ages', 'The Hero of Ages', 'Brandon Sanderson', 'https://covers.openlibrary.org/b/olid/OL21836626M-M.jpg?default=false', '9780765316899'),
  ('series-memory-sorrow-to-green-angel-tower', 'To Green Angel Tower', 'Tad Williams', 'https://covers.openlibrary.org/b/olid/OL33465130M-M.jpg?default=false', '9780712635127'),
  ('series-stormlight-wind-and-truth', 'Wind and Truth', 'Brandon Sanderson', 'https://covers.openlibrary.org/b/olid/OL52560407M-M.jpg?default=false', '9781399601320'),
  ('series-ender-xenocide', 'Xenocide', 'Orson Scott Card', 'https://covers.openlibrary.org/b/olid/OL9657262M-M.jpg?default=false', '9780812509250')
) AS v(id, title, author, cover_url, isbn)
WHERE b.id = v.id
  AND b.title = v.title
  AND b.author = v.author
  AND (
    b.cover_url IS NULL
    OR BTRIM(b.cover_url) = ''
    OR b.cover_url = '/book-cover-placeholder.svg'
    OR b.cover_url ILIKE '%placehold.co%'
  );
