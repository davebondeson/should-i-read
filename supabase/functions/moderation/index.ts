import { createClient } from 'npm:@supabase/supabase-js@2.120.0';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-client-info',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
};

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), {
  status,
  headers: { ...corsHeaders, 'Content-Type': 'application/json' },
});

// Deliberately excludes ordinary profanity. These are review cues, not an
// automatic moderation decision; moderators review the full note before acting.
const REVIEW_TERMS = [
  'nigger', 'nigga', 'faggot', 'tranny', 'kike', 'chink', 'spic', 'wetback',
  'gook', 'raghead', 'coon', 'retard', 'dyke', 'heeb', 'paki', 'beaner',
];

function normalizeForReview(value: string) {
  return value.normalize('NFKD').toLowerCase()
    .replace(/[\u0300-\u036f\u200b-\u200f\ufeff]/g, '')
    .replace(/0/g, 'o').replace(/1/g, 'i').replace(/3/g, 'e')
    .replace(/4/g, 'a').replace(/5/g, 's').replace(/7/g, 't')
    .replace(/(.)\1{2,}/g, '$1$1')
    .replace(/[^a-z0-9]+/g, ' ')
    .trim();
}

function findReviewTerms(value: string) {
  const normalized = normalizeForReview(value);
  return REVIEW_TERMS.filter((term) => {
    const spacedLetters = term.split('').join('\\s*');
    return new RegExp(`(?:^|\\s)${spacedLetters}(?:s|es|ed|ing)?(?:\\s|$)`).test(normalized);
  });
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });
  if (req.method !== 'POST') return json({ error: 'POST required' }, 405);

  const url = Deno.env.get('SUPABASE_URL');
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY');
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!url || !anonKey || !serviceKey) return json({ error: 'Moderation service is not configured.' }, 503);

  const authorization = req.headers.get('Authorization') || '';
  const token = authorization.replace(/^Bearer\s+/i, '');
  if (!token) return json({ error: 'Sign in to continue.' }, 401);

  const userClient = createClient(url, anonKey, { global: { headers: { Authorization: `Bearer ${token}` } }, auth: { persistSession: false } });
  const { data: { user }, error: userError } = await userClient.auth.getUser(token);
  if (userError || !user) return json({ error: 'Your sign-in could not be verified.' }, 401);

  const admin = createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
  let payload: Record<string, unknown>;
  try { payload = await req.json(); } catch { return json({ error: 'Invalid request.' }, 400); }
  const action = String(payload.action || '');

  if (action === 'submit-report') {
    const bookId = String(payload.bookId || '').slice(0, 200);
    const bookTitle = String(payload.bookTitle || '').trim().slice(0, 500);
    const bookAuthor = String(payload.bookAuthor || '').trim().slice(0, 500);
    const reason = String(payload.reason || '');
    const details = String(payload.details || '').trim().slice(0, 1000);
    if (!bookId || !bookTitle || !bookAuthor || !['incorrect_info', 'spam', 'inappropriate', 'duplicate', 'other'].includes(reason)) {
      return json({ error: 'Choose a report reason.' }, 400);
    }
    const { data: restriction } = await admin.from('user_restrictions').select('user_id').eq('user_id', user.id).is('revoked_at', null).or(`expires_at.is.null,expires_at.gt.${new Date().toISOString()}`).maybeSingle();
    if (restriction) return json({ error: 'This account cannot submit reports.' }, 403);
    const since = new Date(Date.now() - 24 * 60 * 60 * 1000).toISOString();
    const { count, error: countError } = await admin.from('book_reports').select('id', { count: 'exact', head: true }).eq('reporter_id', user.id).gte('created_at', since);
    if (countError) return json({ error: 'Could not submit the report.' }, 500);
    if ((count || 0) >= 5) return json({ error: 'You have reached the report limit for today.' }, 429);
    const { error } = await admin.from('book_reports').insert({ book_id: bookId, book_title: bookTitle, book_author: bookAuthor, reporter_id: user.id, reason, details: details || null });
    if (error?.code === '23505') return json({ error: 'You already have an open report for this book.' }, 409);
    if (error) return json({ error: 'Could not submit the report.' }, 500);
    return json({ ok: true });
  }

  const { data: role, error: roleError } = await admin.from('moderator_roles').select('role').eq('user_id', user.id).maybeSingle();
  if (roleError || !role) return json({ error: 'Moderator access required.' }, 403);
  if (action === 'check-access') return json({ ok: true, role: role.role });

  if (action === 'dashboard') {
    const since7 = new Date(Date.now() - 7 * 86400000).toISOString();
    const since30 = new Date(Date.now() - 30 * 86400000).toISOString();
    const [reports, restrictions, books, votes7, votes30, notes7, notes30, activity, recentNotes, seriesNotes, recommendations, recentVotes] = await Promise.all([
      admin.from('book_reports').select('id,book_id,book_title,book_author,reporter_id,reason,details,status,assigned_to,moderator_note,created_at,updated_at', { count: 'exact' }).in('status', ['open', 'reviewing']).order('created_at', { ascending: false }).limit(100),
      admin.from('user_restrictions').select('user_id,reason,expires_at,created_by,created_at,revoked_at', { count: 'exact' }).is('revoked_at', null).or(`expires_at.is.null,expires_at.gt.${new Date().toISOString()}`).order('created_at', { ascending: false }).limit(100),
      admin.from('books').select('id, title, author, contributor_count, status', { count: 'exact', head: true }),
      admin.from('category_votes').select('id', { count: 'exact', head: true }).gte('created_at', since7),
      admin.from('category_votes').select('id', { count: 'exact', head: true }).gte('created_at', since30),
      admin.from('context_notes').select('id', { count: 'exact', head: true }).gte('created_at', since7),
      admin.from('context_notes').select('id', { count: 'exact', head: true }).gte('created_at', since30),
      admin.from('moderation_actions').select('id,moderator_id,target_user_id,report_id,action,details,created_at').order('created_at', { ascending: false }).limit(25),
      admin.from('context_notes').select('id,user_id,book_id,category,note_text,spoiler,created_at,books!context_notes_book_id_fkey(title,author)').order('created_at', { ascending: false }).limit(40),
      admin.from('series_notes').select('id,user_id,book_id,note_text,spoiler,created_at,books!series_notes_book_id_fkey(title,author)').order('created_at', { ascending: false }).limit(20),
      admin.from('book_recommendations').select('id,user_id,book_id,recommended_title,recommended_author,reason,created_at,books!book_recommendations_book_id_fkey(title,author)').order('created_at', { ascending: false }).limit(20),
      admin.from('category_votes').select('id,user_id,book_id,category,severity,created_at,books!category_votes_book_id_fkey(title,author)').order('created_at', { ascending: false }).limit(100),
    ]);
    let reviewNotesError: { code?: string; message: string } | null = null;
    const flaggedNotes: Array<Record<string, unknown>> = [];
    for (let from = 0; ; from += 500) {
      const { data, error } = await admin.from('context_notes')
        .select('id,user_id,book_id,category,note_text,created_at,books!context_notes_book_id_fkey(title,author)')
        .order('created_at', { ascending: true }).order('id', { ascending: true }).range(from, from + 499);
      if (error) { reviewNotesError = error; break; }
      for (const item of data || []) {
        const matches = findReviewTerms(item.note_text || '');
        if (matches.length === 0) continue;
        flaggedNotes.push({
          id: item.id,
          book_id: item.book_id,
          category: item.category,
          note_text: item.note_text,
          created_at: item.created_at,
          contributor: item.user_id ? String(item.user_id).replace(/-/g, '').slice(-6) : 'deleted',
          book_title: item.books?.title || item.book_id,
          book_author: item.books?.author || '',
          flagged_terms_count: matches.length,
        });
      }
      if (!data || data.length < 500) break;
    }
    const asFeedItem = (item: Record<string, any>, kind: string, content: string) => {
      const { user_id, books, ...rest } = item;
      return {
        ...rest,
        kind,
        content,
        contributor: user_id ? String(user_id).replace(/-/g, '').slice(-6) : 'deleted',
        book_title: books?.title || item.book_id,
        book_author: books?.author || '',
      };
    };
    const ratingGroups = new Map<string, { item: Record<string, any>; content: string }>();
    for (const vote of recentVotes.data || []) {
      const key = `${vote.user_id || 'deleted'}:${vote.book_id}:${vote.created_at}`;
      const group = ratingGroups.get(key);
      const detail = `${vote.category}: ${vote.severity}`;
      if (group) group.content += ` · ${detail}`;
      else ratingGroups.set(key, { item: vote, content: detail });
    }
    const recent = [
      ...(recentNotes.data || []).map((item) => asFeedItem(item, 'Context note', item.note_text)),
      ...(seriesNotes.data || []).map((item) => asFeedItem(item, 'Series note', item.note_text)),
      ...(recommendations.data || []).map((item) => asFeedItem(item, 'Book suggestion', [item.recommended_title, item.recommended_author, item.reason].filter(Boolean).join(' — '))),
      ...Array.from(ratingGroups.values()).map(({ item, content }) => asFeedItem(item, 'Rating', content)),
    ].sort((a, b) => Date.parse(b.created_at) - Date.parse(a.created_at)).slice(0, 60);
    flaggedNotes.sort((a, b) => Number(b.flagged_terms_count) - Number(a.flagged_terms_count) || Date.parse(String(b.created_at)) - Date.parse(String(a.created_at)));
    flaggedNotes.splice(10);
    const failedQueries = [
      ['reports', reports], ['restrictions', restrictions], ['books', books],
      ['ratings-7d', votes7], ['ratings-30d', votes30],
      ['notes-7d', notes7], ['notes-30d', notes30],
      ['activity', activity], ['reader-feed-notes', recentNotes],
      ['reader-feed-series', seriesNotes], ['reader-feed-suggestions', recommendations],
      ['reader-feed-ratings', recentVotes],
    ].filter(([, result]) => result.error).map(([name, result]) => ({
      name,
      code: result.error.code || 'unknown',
      message: result.error.message,
    }));
    if (reviewNotesError) failedQueries.push({ name: 'flagged-notes', code: reviewNotesError.code || 'unknown', message: reviewNotesError.message });
    if (failedQueries.length) {
      console.error('Moderation dashboard query failures:', JSON.stringify(failedQueries));
      return json({ error: 'Could not load moderation data.', failed: failedQueries.map((item) => item.name) }, 500);
    }
    return json({
      metrics: { openReports: reports.count || 0, activeRestrictions: restrictions.count || 0, books: books.count || 0, votes7d: votes7.count || 0, votes30d: votes30.count || 0, notes7d: notes7.count || 0, notes30d: notes30.count || 0 },
      reports: reports.data || [], restrictions: restrictions.data || [], activity: activity.data || [],
      reader_feed: recent, flagged_notes: flaggedNotes,
    });
  }

  if (action === 'remove-context-note') {
    const noteId = String(payload.noteId || '');
    if (!/^[0-9a-f-]{36}$/i.test(noteId)) return json({ error: 'Choose a valid note.' }, 400);
    const { data: note, error } = await admin.from('context_notes').delete().eq('id', noteId)
      .select('id,user_id,book_id,category').maybeSingle();
    if (error || !note) return json({ error: 'Could not remove context note.' }, 500);
    const { error: auditError } = await admin.from('moderation_actions').insert({
      moderator_id: user.id,
      target_user_id: note.user_id,
      action: 'remove_context_note',
      details: { note_id: note.id, book_id: note.book_id, category: note.category },
    });
    if (auditError) {
      console.error('Could not record context note removal:', auditError.code || 'unknown');
      return json({ error: 'The note was removed, but the activity log could not be saved.' }, 500);
    }
    return json({ ok: true });
  }

  if (action === 'update-report') {
    const reportId = String(payload.reportId || '');
    const status = String(payload.status || '');
    const note = String(payload.moderatorNote || '').trim().slice(0, 2000);
    if (!reportId || !['open', 'reviewing', 'resolved', 'dismissed'].includes(status)) return json({ error: 'Invalid report update.' }, 400);
    const { data: report, error } = await admin.from('book_reports').update({ status, moderator_note: note || null, assigned_to: status === 'open' ? null : user.id, updated_at: new Date().toISOString() }).eq('id', reportId).select('id').maybeSingle();
    if (error || !report) return json({ error: 'Could not update report.' }, 500);
    const { error: auditError } = await admin.from('moderation_actions').insert({ moderator_id: user.id, report_id: reportId, action: 'report_status', details: { status, note: note || null } });
    if (auditError) return json({ error: 'The report was updated, but the activity log could not be saved.' }, 500);
    return json({ ok: true });
  }

  if (action === 'restrict-user' || action === 'unrestrict-user') {
    const targetUserId = String(payload.userId || '');
    if (!/^[0-9a-f-]{36}$/i.test(targetUserId) || targetUserId === user.id) return json({ error: 'Choose a valid user.' }, 400);
    const { data: targetRole } = await admin.from('moderator_roles').select('role').eq('user_id', targetUserId).maybeSingle();
    if (targetRole && role.role !== 'admin') return json({ error: 'Only an admin can change moderator access.' }, 403);
    if (action === 'restrict-user') {
      const reason = String(payload.reason || '').trim().slice(0, 1000);
      if (reason.length < 3) return json({ error: 'Add a short reason.' }, 400);
      const requestedDays = Number(payload.days);
      const permanent = requestedDays === 0;
      const days = permanent ? null : Math.max(1, Math.min(365, requestedDays || 30));
      const expiresAt = permanent ? null : new Date(Date.now() + days! * 86400000).toISOString();
      const { error } = await admin.from('user_restrictions').upsert({ user_id: targetUserId, reason, expires_at: expiresAt, created_by: user.id, created_at: new Date().toISOString(), revoked_at: null, revoked_by: null });
      if (error) return json({ error: 'Could not restrict account.' }, 500);
      const { error: authError } = await admin.auth.admin.updateUserById(targetUserId, { ban_duration: permanent ? '876000h' : `${days! * 24}h` });
      const { error: auditError } = await admin.from('moderation_actions').insert({ moderator_id: user.id, target_user_id: targetUserId, action: 'restrict_user', details: { reason, days, permanent } });
      if (authError) return json({ error: 'Restriction saved, but sign-in blocking did not complete. Retry or check the auth user.' }, 500);
      if (auditError) return json({ error: 'Restriction saved, but the activity log could not be saved.' }, 500);
      return json({ ok: true });
    }
    const { error } = await admin.from('user_restrictions').update({ revoked_at: new Date().toISOString(), revoked_by: user.id }).eq('user_id', targetUserId).is('revoked_at', null);
    if (error) return json({ error: 'Could not lift restriction.' }, 500);
    const { error: authError } = await admin.auth.admin.updateUserById(targetUserId, { ban_duration: 'none' });
    const { error: auditError } = await admin.from('moderation_actions').insert({ moderator_id: user.id, target_user_id: targetUserId, action: 'unrestrict_user', details: {} });
    if (authError) return json({ error: 'Restriction lifted in the site, but sign-in blocking could not be cleared.' }, 500);
    if (auditError) return json({ error: 'Restriction lifted, but the activity log could not be saved.' }, 500);
    return json({ ok: true });
  }

  return json({ error: 'Unknown moderation action.' }, 400);
});
