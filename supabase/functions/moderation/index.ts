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

async function deliverReporterEmail(admin: any, outboxId: string, moderatorId: string) {
  const { data: notice, error: claimError } = await admin.rpc('moderation_claim_reporter_email', { p_outbox_id: outboxId });
  if (claimError) return { status: 'failed', error: 'Could not claim email notice.' };
  if (!notice) {
    const { data } = await admin.from('reporter_email_outbox').select('status').eq('id', outboxId).maybeSingle();
    return { status: data?.status || 'missing' };
  }
  const finish = async (status: string, error?: string, providerMessageId?: string) => {
    const { error: finishError } = await admin.rpc('moderation_complete_reporter_email', {
      p_outbox_id: outboxId, p_status: status, p_moderator_id: moderatorId,
      p_provider_message_id: providerMessageId || null, p_error: error || null,
    });
    return { status: finishError ? 'failed' : status, ...(finishError ? { error: 'Could not save email delivery status.' } : {}) };
  };

  const apiKey = Deno.env.get('BREVO_API_KEY');
  const senderEmail = Deno.env.get('BREVO_SENDER_EMAIL');
  if (!apiKey || !senderEmail) return await finish('failed', 'Brevo email is not configured. Add the required Supabase function secrets.');
  const { data: authResult, error: userError } = await admin.auth.admin.getUserById(notice.reporter_user_id);
  const recipientEmail = authResult?.user?.email;
  if (userError || !recipientEmail) return await finish('unavailable', 'The reporter account no longer has an email address.');

  const htmlEscape = (value: string) => value.replace(/[&<>"']/g, (char: string) => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
  }[char] || char));
  const title = String(notice.book_title || 'the reported book').slice(0, 500);
  const message = String(notice.message || '').slice(0, 2000);
  const textContent = `Thanks for helping keep Should I Read? useful. We reviewed your report about “${title}”.\n\n${message}\n\nShould I Read?`;
  const htmlContent = `<p>Thanks for helping keep Should I Read? useful.</p><p>We reviewed your report about <strong>${htmlEscape(title)}</strong>.</p><p style="white-space:pre-wrap">${htmlEscape(message)}</p><p>Should I Read?</p>`;
  try {
    const response = await fetch('https://api.brevo.com/v3/smtp/email', {
      method: 'POST',
      headers: { 'api-key': apiKey, 'Content-Type': 'application/json', Accept: 'application/json' },
      body: JSON.stringify({
        sender: { name: 'Should I Read?', email: senderEmail },
        to: [{ email: recipientEmail }],
        replyTo: { name: 'Should I Read?', email: 'feedback@should-i-read.com' },
        subject: `We reviewed your report: ${title}`,
        textContent, htmlContent,
      }),
    });
    if (!response.ok) return await finish('failed', `Brevo returned HTTP ${response.status}.`);
    let result: any = {};
    try { result = await response.json(); } catch { /* a successful response may have no JSON body */ }
    return await finish('sent', undefined, typeof result.messageId === 'string' ? result.messageId : undefined);
  } catch {
    return await finish('failed', 'Could not reach Brevo. Retry the email from moderation.');
  }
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
    const [reports, restrictions, books, votes7, votes30, notes7, notes30, activity, recentNotes, seriesNotes, recommendations, recentVotes, reviewFlags, hiddenContextNotes, hiddenSeriesNotes, emailNotices] = await Promise.all([
      admin.from('book_reports').select('id,book_id,book_title,book_author,reporter_id,reason,details,status,assigned_to,moderator_note,reporter_message,resolution_count,created_at,updated_at', { count: 'exact' }).in('status', ['open', 'reviewing']).order('created_at', { ascending: false }).limit(100),
      admin.from('user_restrictions').select('user_id,reason,expires_at,created_by,created_at,revoked_at', { count: 'exact' }).is('revoked_at', null).or(`expires_at.is.null,expires_at.gt.${new Date().toISOString()}`).order('created_at', { ascending: false }).limit(100),
      admin.from('books').select('id, title, author, contributor_count, status', { count: 'exact', head: true }),
      admin.from('category_votes').select('id', { count: 'exact', head: true }).gte('created_at', since7),
      admin.from('category_votes').select('id', { count: 'exact', head: true }).gte('created_at', since30),
      admin.from('context_notes').select('id', { count: 'exact', head: true }).gte('created_at', since7),
      admin.from('context_notes').select('id', { count: 'exact', head: true }).gte('created_at', since30),
      admin.from('moderation_actions').select('id,moderator_id,target_user_id,report_id,action,details,created_at').order('created_at', { ascending: false }).limit(25),
      admin.from('context_notes').select('id,user_id,book_id,category,note_text,spoiler,created_at,books!context_notes_book_id_fkey(title,author)').is('moderation_hidden_at', null).order('created_at', { ascending: false }).limit(40),
      admin.from('series_notes').select('id,user_id,book_id,note_text,spoiler,created_at,books!series_notes_book_id_fkey(title,author)').is('moderation_hidden_at', null).order('created_at', { ascending: false }).limit(20),
      admin.from('book_recommendations').select('id,user_id,book_id,recommended_title,recommended_author,reason,created_at,books!book_recommendations_book_id_fkey(title,author)').order('created_at', { ascending: false }).limit(20),
      admin.from('category_votes').select('id,user_id,book_id,category,severity,created_at,books!category_votes_book_id_fkey(title,author)').order('created_at', { ascending: false }).limit(100),
      admin.from('moderation_flagged_notes').select('flagged_count,scanned_at,context_notes!inner(id,user_id,book_id,category,note_text,created_at,moderation_hidden_at,books!context_notes_book_id_fkey(title,author))').order('flagged_count', { ascending: false }).order('scanned_at', { ascending: false }).limit(20),
      admin.from('context_notes').select('id,user_id,book_id,category,note_text,spoiler,created_at,moderation_hidden_at,moderation_hidden_reason,books!context_notes_book_id_fkey(title,author)').not('moderation_hidden_at', 'is', null).order('moderation_hidden_at', { ascending: false }).limit(100),
      admin.from('series_notes').select('id,user_id,book_id,note_text,spoiler,created_at,moderation_hidden_at,moderation_hidden_reason,books!series_notes_book_id_fkey(title,author)').not('moderation_hidden_at', 'is', null).order('moderation_hidden_at', { ascending: false }).limit(100),
      admin.from('reporter_email_outbox').select('id,report_id,book_title,status,attempts,last_error,updated_at').in('status', ['queued', 'sending', 'failed', 'unavailable']).order('updated_at', { ascending: false }).limit(50),
    ]);
    const asFeedItem = (item: Record<string, any>, kind: string, content: string) => {
      const { user_id, books, ...rest } = item;
      return {
        ...rest,
        kind,
        content,
        contributor_user_id: user_id,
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
    const flaggedNotes = (reviewFlags.data || []).map((row) => {
      const item = row.context_notes;
      if (!item) return null;
      return {
        id: item.id,
        contributor_user_id: item.user_id,
        book_id: item.book_id,
        category: item.category,
        note_text: item.note_text,
        created_at: item.created_at,
        contributor: item.user_id ? String(item.user_id).replace(/-/g, '').slice(-6) : 'deleted',
        book_title: item.books?.title || item.book_id,
        book_author: item.books?.author || '',
        flagged_terms_count: Number(row.flagged_count) || 0,
      };
    }).filter((item): item is NonNullable<typeof item> => Boolean(item) && !item.moderation_hidden_at)
      .sort((a, b) => b.flagged_terms_count - a.flagged_terms_count || Date.parse(b.created_at) - Date.parse(a.created_at))
      .slice(0, 10);
    const hiddenNotes = [
      ...(hiddenContextNotes.data || []).map((item) => ({ ...asFeedItem(item, 'Context note', item.note_text), note_id: item.id, note_type: 'context', category: item.category, moderation_hidden_at: item.moderation_hidden_at, moderation_hidden_reason: item.moderation_hidden_reason })),
      ...(hiddenSeriesNotes.data || []).map((item) => ({ ...asFeedItem(item, 'Series note', item.note_text), note_id: item.id, note_type: 'series', moderation_hidden_at: item.moderation_hidden_at, moderation_hidden_reason: item.moderation_hidden_reason })),
    ].sort((a, b) => Date.parse(b.moderation_hidden_at) - Date.parse(a.moderation_hidden_at)).slice(0, 100);
    const failedQueries = [
      ['reports', reports], ['restrictions', restrictions], ['books', books],
      ['ratings-7d', votes7], ['ratings-30d', votes30],
      ['notes-7d', notes7], ['notes-30d', notes30],
      ['activity', activity], ['reader-feed-notes', recentNotes],
      ['reader-feed-series', seriesNotes], ['reader-feed-suggestions', recommendations],
      ['reader-feed-ratings', recentVotes], ['flagged-notes', reviewFlags],
      ['hidden-context-notes', hiddenContextNotes], ['hidden-series-notes', hiddenSeriesNotes], ['reporter-email-notices', emailNotices],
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
      reports: reports.data || [], restrictions: restrictions.data || [], activity: activity.data || [],
      reader_feed: recent, flagged_notes: flaggedNotes, hidden_notes: hiddenNotes, email_notices: emailNotices.data || [],
    });
  }

  if (action === 'review-book') {
    const bookId = String(payload.bookId || '').slice(0, 200);
    const noteType = String(payload.noteType || '');
    const offset = Number(payload.offset || 0);
    if (!bookId || !['context', 'series'].includes(noteType) || !Number.isInteger(offset) || offset < 0) return json({ error: 'Choose a valid book and note page.' }, 400);
    const { data, error } = await admin.rpc('moderation_get_book_notes', {
      p_book_id: bookId, p_note_type: noteType, p_offset: offset, p_limit: 50,
    });
    if (error) {
      console.error('Could not load notes for reported book:', error.code || 'unknown');
      return json({ error: 'Could not load notes for this book.' }, 500);
    }
    const notes = (data || []).map((item: Record<string, any>) => ({
      ...item,
      contributor_user_id: item.user_id,
      contributor: item.user_id ? String(item.user_id).replace(/-/g, '').slice(-6) : 'deleted',
    }));
    return json({ notes, total: Number(notes[0]?.total_count) || 0, offset });
  }

  if (action === 'set-note-visibility') {
    const noteId = String(payload.noteId || '');
    const noteType = String(payload.noteType || '');
    const hidden = payload.hidden === true;
    const reason = String(payload.reason || '').trim().slice(0, 1000);
    if (!/^[0-9a-f-]{36}$/i.test(noteId) || !['context', 'series'].includes(noteType) || (hidden && reason.length < 3)) return json({ error: 'Choose a valid note and add a short reason.' }, 400);
    const { data, error } = await admin.rpc('moderation_set_note_visibility', {
      p_moderator_id: user.id, p_hidden: hidden, p_reason: reason || null,
      p_user_id: null, p_note_id: noteId, p_note_type: noteType, p_ban: false,
    });
    if (error) {
      console.error('Could not change note visibility:', error.code || 'unknown');
      return json({ error: 'Could not change this note’s visibility.' }, 500);
    }
    return json({ ok: true, ...data });
  }

  if (action === 'ban-user-and-hide-notes') {
    const targetUserId = String(payload.userId || '');
    const reason = String(payload.reason || '').trim().slice(0, 1000);
    if (!/^[0-9a-f-]{36}$/i.test(targetUserId) || targetUserId === user.id || reason.length < 3) return json({ error: 'Choose a reader and add a short reason.' }, 400);
    const { data: targetRole } = await admin.from('moderator_roles').select('role').eq('user_id', targetUserId).maybeSingle();
    if (targetRole && role.role !== 'admin') return json({ error: 'Only an admin can change moderator access.' }, 403);
    const { data, error } = await admin.rpc('moderation_set_note_visibility', {
      p_moderator_id: user.id, p_hidden: true, p_reason: reason,
      p_user_id: targetUserId, p_note_id: null, p_note_type: null, p_ban: true,
    });
    if (error) {
      console.error('Could not ban reader and hide notes:', error.code || 'unknown');
      return json({ error: 'Could not block this reader or hide their notes.' }, 500);
    }
    const { error: authError } = await admin.auth.admin.updateUserById(targetUserId, { ban_duration: '876000h' });
    if (authError) return json({ error: 'The reader is blocked from contributing and their notes are hidden, but the sign-in ban did not complete. Retry or check the auth user.' }, 500);
    return json({ ok: true, ...data });
  }

  if (action === 'update-report') {
    const reportId = String(payload.reportId || '');
    const status = String(payload.status || '');
    const note = String(payload.moderatorNote || '').trim().slice(0, 2000);
    const reporterMessage = String(payload.reporterMessage || '').trim().slice(0, 2000);
    if (!reportId || !['open', 'reviewing', 'resolved', 'dismissed'].includes(status)) return json({ error: 'Invalid report update.' }, 400);
    const { data: update, error } = await admin.rpc('moderation_update_report', {
      p_moderator_id: user.id, p_report_id: reportId, p_status: status,
      p_moderator_note: note || null, p_reporter_message: reporterMessage || null,
    });
    if (error || !update) return json({ error: error?.message || 'Could not update report.' }, 500);
    let delivery = { status: update.notification_status || null };
    if (update.notification_id) delivery = await deliverReporterEmail(admin, update.notification_id, user.id);
    return json({ ok: true, notification_status: delivery.status, notification_error: delivery.error || null });
  }

  if (action === 'retry-reporter-email') {
    const outboxId = String(payload.outboxId || '');
    if (!/^[0-9a-f-]{36}$/i.test(outboxId)) return json({ error: 'Choose a valid email notice.' }, 400);
    const delivery = await deliverReporterEmail(admin, outboxId, user.id);
    return json({ ok: delivery.status === 'sent', notification_status: delivery.status, notification_error: delivery.error || null });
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
