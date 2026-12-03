ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" REVOKE ALL ON SEQUENCES FROM "anon";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" REVOKE ALL ON SEQUENCES FROM "authenticated";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" REVOKE ALL ON SEQUENCES FROM "service_role";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" REVOKE ALL ON FUNCTIONS FROM "anon";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" REVOKE ALL ON FUNCTIONS FROM "authenticated";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" REVOKE ALL ON FUNCTIONS FROM "service_role";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" REVOKE ALL ON TABLES FROM "anon";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" REVOKE ALL ON TABLES FROM "authenticated";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" REVOKE ALL ON TABLES FROM "service_role";

CREATE TABLE "public"."book_recommendations" (
  "id"                    uuid                     NOT NULL DEFAULT gen_random_uuid(),
  "book_id"               text                     NOT NULL,
  "user_id"               uuid                     NOT NULL,
  "recommended_book_id"   text,
  "recommended_title"     text                     NOT NULL,
  "recommended_author"    text,
  "recommended_cover_url" text,
  "reason"                text,
  "upvotes"               integer                  NOT NULL DEFAULT 1,
  "created_at"            timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT "book_recommendations_pkey" PRIMARY KEY (id)
);

ALTER TABLE "public"."book_recommendations"
  ENABLE ROW LEVEL SECURITY;

CREATE TABLE "public"."books" (
  "id"                text                     NOT NULL,
  "title"             text                     NOT NULL,
  "author"            text                     NOT NULL,
  "year"              text,
  "isbn"              text,
  "genre"             text,
  "audience"          text,
  "pages"             integer,
  "cover_url"         text,
  "description"       text,
  "status"            text                     DEFAULT 'unrated'::text,
  "contributor_count" integer                  DEFAULT 0,
  "created_at"        timestamp with time zone NOT NULL DEFAULT timezone('utc'::text, now()),
  "series_notes"      jsonb                    DEFAULT '[]'::jsonb,
  "recommendations"   jsonb                    DEFAULT '[]'::jsonb,
  "genre_votes"       jsonb                    DEFAULT '{}'::jsonb,
  CONSTRAINT "books_isbn_key" UNIQUE (isbn),
  CONSTRAINT "books_pkey" PRIMARY KEY (id)
);

ALTER TABLE "public"."books"
  ENABLE ROW LEVEL SECURITY;

CREATE TABLE "public"."category_votes" (
  "id"         uuid                     NOT NULL DEFAULT gen_random_uuid(),
  "book_id"    text,
  "user_id"    uuid,
  "category"   text                     NOT NULL,
  "severity"   text                     NOT NULL,
  "created_at" timestamp with time zone NOT NULL DEFAULT timezone('utc'::text, now()),
  CONSTRAINT "category_votes_book_id_user_id_category_key" UNIQUE (book_id, user_id, category),
  CONSTRAINT "category_votes_pkey" PRIMARY KEY (id)
);

ALTER TABLE "public"."category_votes"
  ENABLE ROW LEVEL SECURITY;

CREATE TABLE "public"."context_notes" (
  "id"         uuid                     NOT NULL DEFAULT gen_random_uuid(),
  "book_id"    text,
  "user_id"    uuid,
  "category"   text                     NOT NULL,
  "note_text"  text                     NOT NULL,
  "spoiler"    boolean                  DEFAULT false,
  "upvotes"    integer                  DEFAULT 0,
  "created_at" timestamp with time zone NOT NULL DEFAULT timezone('utc'::text, now()),
  CONSTRAINT "context_notes_pkey" PRIMARY KEY (id)
);

ALTER TABLE "public"."context_notes"
  ENABLE ROW LEVEL SECURITY;

CREATE TABLE "public"."note_upvotes" (
  "note_id"    uuid                     NOT NULL,
  "user_id"    uuid                     NOT NULL,
  "created_at" timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT "note_upvotes_pkey" PRIMARY KEY (note_id, user_id)
);

ALTER TABLE "public"."note_upvotes"
  ENABLE ROW LEVEL SECURITY;

CREATE TABLE "public"."series_notes" (
  "id"         uuid                     NOT NULL DEFAULT gen_random_uuid(),
  "book_id"    text                     NOT NULL,
  "user_id"    uuid                     NOT NULL,
  "note_text"  text                     NOT NULL,
  "spoiler"    boolean                  DEFAULT false,
  "upvotes"    integer                  DEFAULT 1,
  "created_at" timestamp with time zone DEFAULT now(),
  CONSTRAINT "series_notes_pkey" PRIMARY KEY (id)
);

ALTER TABLE "public"."series_notes"
  ENABLE ROW LEVEL SECURITY;

ALTER TABLE "public"."book_recommendations"
  ADD CONSTRAINT "book_recommendations_book_id_fkey" FOREIGN KEY (book_id) REFERENCES public.books(id) ON DELETE CASCADE;

ALTER TABLE "public"."category_votes"
  ADD CONSTRAINT "category_votes_book_id_fkey" FOREIGN KEY (book_id) REFERENCES public.books(id) ON DELETE CASCADE;

ALTER TABLE "public"."category_votes"
  ADD CONSTRAINT "category_votes_user_id_fkey" FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;

ALTER TABLE "public"."context_notes"
  ADD CONSTRAINT "context_notes_book_id_fkey" FOREIGN KEY (book_id) REFERENCES public.books(id) ON DELETE CASCADE;

ALTER TABLE "public"."context_notes"
  ADD CONSTRAINT "context_notes_user_id_fkey" FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;

ALTER TABLE "public"."note_upvotes"
  ADD CONSTRAINT "note_upvotes_note_id_fkey" FOREIGN KEY (note_id) REFERENCES public.context_notes(id) ON DELETE CASCADE;

ALTER TABLE "public"."note_upvotes"
  ADD CONSTRAINT "note_upvotes_user_id_fkey" FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;

ALTER TABLE "public"."series_notes"
  ADD CONSTRAINT "series_notes_book_id_fkey" FOREIGN KEY (book_id) REFERENCES public.books(id) ON DELETE CASCADE;

CREATE POLICY "Allow authenticated insert on book_recommendations" ON "public"."book_recommendations"
  FOR INSERT
  TO "authenticated"
  WITH CHECK (true);

CREATE POLICY "Allow authenticated update on book_recommendations" ON "public"."book_recommendations"
  FOR UPDATE
  TO "authenticated"
  USING (true);

CREATE POLICY "Allow public read access on book_recommendations" ON "public"."book_recommendations"
  FOR SELECT
  TO PUBLIC
  USING (true);

CREATE POLICY "Allow public read recommendations" ON "public"."book_recommendations"
  FOR SELECT
  TO PUBLIC
  USING (true);

CREATE POLICY "Allow recommendation inserts" ON "public"."book_recommendations"
  FOR ALL
  TO PUBLIC
  USING (true)
  WITH CHECK (true);

CREATE POLICY "Authenticated insert recommendations" ON "public"."book_recommendations"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((auth.uid() = user_id));

CREATE POLICY "Authenticated upvote recommendations" ON "public"."book_recommendations"
  FOR UPDATE
  TO "authenticated"
  USING (true);

CREATE POLICY "Public read recommendations" ON "public"."book_recommendations"
  FOR SELECT
  TO PUBLIC
  USING (true);

CREATE POLICY "Allow public book inserts" ON "public"."books"
  FOR INSERT
  TO PUBLIC
  WITH CHECK (true);

CREATE POLICY "Allow public book updates" ON "public"."books"
  FOR UPDATE
  TO PUBLIC
  USING (true);

CREATE POLICY "Allow public read books" ON "public"."books"
  FOR SELECT
  TO PUBLIC
  USING (true);

CREATE POLICY "Allow update books" ON "public"."books"
  FOR UPDATE
  TO PUBLIC
  USING (true);

CREATE POLICY "Allow upsert books" ON "public"."books"
  FOR INSERT
  TO PUBLIC
  WITH CHECK (true);

CREATE POLICY "Authenticated insert books" ON "public"."books"
  FOR INSERT
  TO "authenticated"
  WITH CHECK (true);

CREATE POLICY "Authenticated update books" ON "public"."books"
  FOR UPDATE
  TO "authenticated"
  USING (true);

CREATE POLICY "Public read books" ON "public"."books"
  FOR SELECT
  TO PUBLIC
  USING (true);

CREATE POLICY "Allow authenticated insert votes" ON "public"."category_votes"
  FOR INSERT
  TO PUBLIC
  WITH CHECK ((auth.uid() = user_id));

CREATE POLICY "Allow authenticated update votes" ON "public"."category_votes"
  FOR UPDATE
  TO PUBLIC
  USING ((auth.uid() = user_id));

CREATE POLICY "Allow public read votes" ON "public"."category_votes"
  FOR SELECT
  TO PUBLIC
  USING (true);

CREATE POLICY "Allow vote inserts and updates" ON "public"."category_votes"
  FOR ALL
  TO PUBLIC
  USING (true)
  WITH CHECK (true);

CREATE POLICY "Limit anonymous users to 2 books per 24h" ON "public"."category_votes"
  FOR INSERT
  TO "authenticated"
  WITH CHECK (((COALESCE(((auth.jwt() ->> 'is_anonymous'::text))::boolean, false) = false) OR (EXISTS ( SELECT 1
   FROM public.category_votes existing
  WHERE ((existing.user_id = auth.uid()) AND (existing.book_id = category_votes.book_id)))) OR (( SELECT count(DISTINCT existing.book_id) AS count
   FROM public.category_votes existing
  WHERE ((existing.user_id = auth.uid()) AND (existing.created_at > (now() - '24:00:00'::interval)))) < 2)));

CREATE POLICY "Public read votes" ON "public"."category_votes"
  FOR SELECT
  TO PUBLIC
  USING (true);

CREATE POLICY "Users insert own votes" ON "public"."category_votes"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((auth.uid() = user_id));

CREATE POLICY "Users update own votes" ON "public"."category_votes"
  FOR UPDATE
  TO "authenticated"
  USING ((auth.uid() = user_id));

CREATE POLICY "Allow authenticated insert notes" ON "public"."context_notes"
  FOR INSERT
  TO PUBLIC
  WITH CHECK ((auth.uid() = user_id));

CREATE POLICY "Allow note inserts and updates" ON "public"."context_notes"
  FOR ALL
  TO PUBLIC
  USING (true)
  WITH CHECK (true);

CREATE POLICY "Allow public read notes" ON "public"."context_notes"
  FOR SELECT
  TO PUBLIC
  USING (true);

CREATE POLICY "Authenticated users can update note upvote counts" ON "public"."context_notes"
  FOR UPDATE
  TO "authenticated"
  USING (true)
  WITH CHECK (true);

CREATE POLICY "Public read notes" ON "public"."context_notes"
  FOR SELECT
  TO PUBLIC
  USING (true);

CREATE POLICY "Users delete own notes" ON "public"."context_notes"
  FOR DELETE
  TO "authenticated"
  USING ((auth.uid() = user_id));

CREATE POLICY "Users insert own notes" ON "public"."context_notes"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((auth.uid() = user_id));

CREATE POLICY "Users update own notes" ON "public"."context_notes"
  FOR UPDATE
  TO "authenticated"
  USING ((auth.uid() = user_id));

CREATE POLICY "Anyone can read note upvotes" ON "public"."note_upvotes"
  FOR SELECT
  TO PUBLIC
  USING (true);

CREATE POLICY "Authenticated users can upvote" ON "public"."note_upvotes"
  FOR INSERT
  TO "authenticated"
  WITH CHECK ((auth.uid() = user_id));

CREATE POLICY "Users can remove own upvote" ON "public"."note_upvotes"
  FOR DELETE
  TO "authenticated"
  USING ((auth.uid() = user_id));

CREATE POLICY "Allow authenticated insert on series_notes" ON "public"."series_notes"
  FOR INSERT
  TO "authenticated"
  WITH CHECK (true);

CREATE POLICY "Allow authenticated update on series_notes" ON "public"."series_notes"
  FOR UPDATE
  TO "authenticated"
  USING (true);

CREATE POLICY "Allow public read access on series_notes" ON "public"."series_notes"
  FOR SELECT
  TO PUBLIC
  USING (true);

REVOKE ALL ON TABLE "public"."book_recommendations" FROM "anon";

GRANT MAINTAIN, REFERENCES, TRIGGER, TRUNCATE ON TABLE "public"."book_recommendations" TO "anon";

REVOKE ALL ON TABLE "public"."book_recommendations" FROM "authenticated";

GRANT MAINTAIN, REFERENCES, TRIGGER, TRUNCATE ON TABLE "public"."book_recommendations" TO "authenticated";

REVOKE ALL ON TABLE "public"."book_recommendations" FROM "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."book_recommendations" TO "postgres";

REVOKE ALL ON TABLE "public"."book_recommendations" FROM "service_role";

GRANT MAINTAIN, REFERENCES, TRIGGER, TRUNCATE ON TABLE "public"."book_recommendations" TO "service_role";

REVOKE ALL ON TABLE "public"."books" FROM "anon";

GRANT MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE ON TABLE "public"."books" TO "anon";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."books" TO "authenticated";

REVOKE ALL ON TABLE "public"."books" FROM "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."books" TO "postgres";

REVOKE ALL ON TABLE "public"."books" FROM "service_role";

GRANT MAINTAIN, REFERENCES, TRIGGER, TRUNCATE ON TABLE "public"."books" TO "service_role";

REVOKE ALL ON TABLE "public"."category_votes" FROM "anon";

GRANT MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE ON TABLE "public"."category_votes" TO "anon";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."category_votes" TO "authenticated";

REVOKE ALL ON TABLE "public"."category_votes" FROM "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."category_votes" TO "postgres";

REVOKE ALL ON TABLE "public"."category_votes" FROM "service_role";

GRANT MAINTAIN, REFERENCES, TRIGGER, TRUNCATE ON TABLE "public"."category_votes" TO "service_role";

REVOKE ALL ON TABLE "public"."context_notes" FROM "anon";

GRANT MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE ON TABLE "public"."context_notes" TO "anon";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."context_notes" TO "authenticated";

REVOKE ALL ON TABLE "public"."context_notes" FROM "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."context_notes" TO "postgres";

REVOKE ALL ON TABLE "public"."context_notes" FROM "service_role";

GRANT MAINTAIN, REFERENCES, TRIGGER, TRUNCATE ON TABLE "public"."context_notes" TO "service_role";

REVOKE ALL ON TABLE "public"."note_upvotes" FROM "anon";

GRANT MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE ON TABLE "public"."note_upvotes" TO "anon";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."note_upvotes" TO "authenticated";

REVOKE ALL ON TABLE "public"."note_upvotes" FROM "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."note_upvotes" TO "postgres";

REVOKE ALL ON TABLE "public"."note_upvotes" FROM "service_role";

GRANT MAINTAIN, REFERENCES, TRIGGER, TRUNCATE ON TABLE "public"."note_upvotes" TO "service_role";

REVOKE ALL ON TABLE "public"."series_notes" FROM "anon";

GRANT MAINTAIN, REFERENCES, TRIGGER, TRUNCATE ON TABLE "public"."series_notes" TO "anon";

REVOKE ALL ON TABLE "public"."series_notes" FROM "authenticated";

GRANT MAINTAIN, REFERENCES, TRIGGER, TRUNCATE ON TABLE "public"."series_notes" TO "authenticated";

REVOKE ALL ON TABLE "public"."series_notes" FROM "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."series_notes" TO "postgres";

REVOKE ALL ON TABLE "public"."series_notes" FROM "service_role";

GRANT MAINTAIN, REFERENCES, TRIGGER, TRUNCATE ON TABLE "public"."series_notes" TO "service_role";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT MAINTAIN, REFERENCES, TRIGGER, TRUNCATE ON TABLES TO "anon";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT MAINTAIN, REFERENCES, TRIGGER, TRUNCATE ON TABLES TO "authenticated";

ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT MAINTAIN, REFERENCES, TRIGGER, TRUNCATE ON TABLES TO "service_role";

