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
    const [reports, restrictions, books, votes7, votes30, notes7, notes30, rankings, activity] = await Promise.all([
      admin.from('book_reports').select('id,book_id,book_title,book_author,reporter_id,reason,details,status,assigned_to,moderator_note,created_at,updated_at', { count: 'exact' }).in('status', ['open', 'reviewing']).order('created_at', { ascending: false }).limit(100),
      admin.from('user_restrictions').select('user_id,reason,expires_at,created_by,created_at,revoked_at', { count: 'exact' }).is('revoked_at', null).or(`expires_at.is.null,expires_at.gt.${new Date().toISOString()}`).order('created_at', { ascending: false }).limit(100),
      admin.from('books').select('id, title, author, contributor_count, status', { count: 'exact', head: true }),
      admin.from('category_votes').select('id', { count: 'exact', head: true }).gte('created_at', since7),
      admin.from('category_votes').select('id', { count: 'exact', head: true }).gte('created_at', since30),
      admin.from('context_notes').select('id', { count: 'exact', head: true }).gte('created_at', since7),
      admin.from('context_notes').select('id', { count: 'exact', head: true }).gte('created_at', since30),
      admin.rpc('moderation_book_rankings'),
      admin.from('moderation_actions').select('id,moderator_id,target_user_id,report_id,action,details,created_at').order('created_at', { ascending: false }).limit(25),
    ]);
    const failedQueries = [
      ['reports', reports], ['restrictions', restrictions], ['books', books],
      ['ratings-7d', votes7], ['ratings-30d', votes30],
      ['notes-7d', notes7], ['notes-30d', notes30],
      ['rankings', rankings], ['activity', activity],
    ].filter(([, result]) => result.error).map(([name, result]) => ({
      name,
      code: result.error.code || 'unknown',
      message: result.error.message,
    }));
    if (failedQueries.length) {
      console.error('Moderation dashboard query failures:', JSON.stringify(failedQueries));
      return json({ error: 'Could not load moderation data.', failed: failedQueries.map((item) => item.name) }, 500);
    }
    return json({
      metrics: { openReports: reports.count || 0, activeRestrictions: restrictions.count || 0, books: books.count || 0, votes7d: votes7.count || 0, votes30d: votes30.count || 0, notes7d: notes7.count || 0, notes30d: notes30.count || 0 },
      reports: reports.data || [], restrictions: restrictions.data || [], rankings: rankings.data || [], activity: activity.data || [],
    });
  }

  if (action === 'update-report') {
    const reportId = String(payload.reportId || '');
    const status = String(payload.status || '');
    const note = String(payload.moderatorNote || '').trim().slice(0, 2000);
    if (!reportId || !['open', 'reviewing', 'resolved', 'dismissed'].includes(status)) return json({ error: 'Invalid report update.' }, 400);
    const { data: report, error } = await admin.from('book_reports').update({ status, moderator_note: note || null, assigned_to: status === 'open' ? null : user.id, updated_at: new Date().toISOString() }).eq('id', reportId).select('id').maybeSingle();
    if (error || !report) return json({ error: 'Could not update report.' }, 500);
    await admin.from('moderation_actions').insert({ moderator_id: user.id, report_id: reportId, action: 'report_status', details: { status, note: note || null } });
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
      await admin.from('moderation_actions').insert({ moderator_id: user.id, target_user_id: targetUserId, action: 'restrict_user', details: { reason, days, permanent } });
      if (authError) return json({ error: 'Restriction saved, but sign-in blocking did not complete. Retry or check the auth user.' }, 500);
      return json({ ok: true });
    }
    const { error } = await admin.from('user_restrictions').update({ revoked_at: new Date().toISOString(), revoked_by: user.id }).eq('user_id', targetUserId).is('revoked_at', null);
    if (error) return json({ error: 'Could not lift restriction.' }, 500);
    const { error: authError } = await admin.auth.admin.updateUserById(targetUserId, { ban_duration: 'none' });
    await admin.from('moderation_actions').insert({ moderator_id: user.id, target_user_id: targetUserId, action: 'unrestrict_user', details: {} });
    if (authError) return json({ error: 'Restriction lifted in the site, but sign-in blocking could not be cleared.' }, 500);
    return json({ ok: true });
  }

  return json({ error: 'Unknown moderation action.' }, 400);
});