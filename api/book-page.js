const SITE_ORIGIN = 'https://should-i-read.com';
const SUPABASE_URL = 'https://swymoaixqfjzmysdrdlk.supabase.co';
// This publishable key is also used by the public site; it grants no elevated access.
const SUPABASE_PUBLISHABLE_KEY = 'sb_publishable_btHs_H3-futxyun-o1HYbg_ErGwVxhZ';
const PAGE_SIZE = 1000;
const SEVERITIES = ['None', 'Mild', 'Moderate', 'Severe'];
const CATEGORIES = [
  ['violence', 'Violence & Gore'],
  ['sex', 'Sex & Nudity'],
  ['profanity', 'Profanity'],
  ['substances', 'Alcohol, Drugs & Smoking'],
  ['intense', 'Frightening & Intense Scenes']
];

function escapeHtml(value) {
  return String(value ?? '').replace(/[&<>"']/g, char => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[char]);
}

function normalizeIsbn(value) {
  const clean = String(value || '').replace(/[-\s]/g, '').toUpperCase();
  return /^(97(8|9))?\d{9}[\dX]$/.test(clean) ? clean : '';
}

function cleanTitleSlug(title) {
  return String(title || 'book').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/(^-|-$)/g, '').slice(0, 50);
}

function bookPath(book) {
  const identifier = normalizeIsbn(book.isbn) || book.id;
  return `/book/${encodeURIComponent(identifier)}-${cleanTitleSlug(book.title)}`;
}

function xmlSafeJson(data) {
  return JSON.stringify(data).replace(/</g, '\\u003c');
}

function replaceMeta(html, attribute, value) {
  const escapedValue = escapeHtml(value);
  const selector = attribute.startsWith('property=') ? 'property' : 'name';
  const key = attribute.slice(attribute.indexOf('=') + 1);
  const pattern = new RegExp(`<meta\\s+${selector}="${key}"[^>]*>`, 'i');
  if (pattern.test(html)) return html.replace(pattern, `<meta ${selector}="${key}" content="${escapedValue}" />`);
  return html.replace('</head>', `  <meta ${selector}="${key}" content="${escapedValue}" />\n</head>`);
}

async function fetchPublic(path, options = {}) {
  return fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    ...options,
    headers: {
      apikey: SUPABASE_PUBLISHABLE_KEY,
      Authorization: `Bearer ${SUPABASE_PUBLISHABLE_KEY}`,
      ...(options.headers || {})
    }
  });
}

async function findBook(slug) {
  const decodedSlug = decodeURIComponent(slug);
  const isbnPrefix = decodedSlug.split('-')[0];
  if (normalizeIsbn(isbnPrefix)) {
    const response = await fetchPublic(`books?select=id,title,author,year,isbn,genre,cover_url,status&isbn=eq.${isbnPrefix}&limit=1`);
    if (!response.ok) throw new Error(`ISBN lookup returned ${response.status}`);
    const [book] = await response.json();
    if (book) return book;
  }

  const idPrefixes = [];
  for (let index = decodedSlug.indexOf('-'); index >= 0; index = decodedSlug.indexOf('-', index + 1)) {
    idPrefixes.push(decodedSlug.slice(0, index));
  }
  if (idPrefixes.length) {
    const idFilter = `in.(${idPrefixes.join(',')})`;
    const response = await fetchPublic(`books?select=id,title,author,year,isbn,genre,cover_url,status&id=${encodeURIComponent(idFilter)}`);
    if (!response.ok) throw new Error(`Book ID lookup returned ${response.status}`);
    const candidates = await response.json();
    const found = candidates.find(book =>
      decodedSlug === `${book.id}-${cleanTitleSlug(book.title)}`
      || decodedSlug === `${encodeURIComponent(book.id)}-${cleanTitleSlug(book.title)}`
    );
    if (found) return found;
  }

  for (let start = 0; start < PAGE_SIZE * 50; start += PAGE_SIZE) {
    const response = await fetchPublic(`books?select=id,title,author,year,isbn,genre,cover_url,status&order=id.asc`, {
      headers: { 'Range-Unit': 'items', Range: `${start}-${start + PAGE_SIZE - 1}` }
    });
    if (!response.ok) throw new Error(`Book lookup returned ${response.status}`);
    const page = await response.json();
    const found = page.find(book => {
      const identifier = normalizeIsbn(book.isbn) || book.id;
      return decodedSlug === `${identifier}-${cleanTitleSlug(book.title)}`
        || decodedSlug === `${encodeURIComponent(identifier)}-${cleanTitleSlug(book.title)}`;
    });
    if (found) return found;
    if (page.length < PAGE_SIZE) return null;
  }
  return null;
}

function summarizeRating(rows, bookId, categoryId) {
  const votes = Object.fromEntries(SEVERITIES.map(level => [level, 0]));
  rows.filter(row => row.book_id === bookId && row.category === categoryId)
    .forEach(row => { votes[row.severity] += Number(row.vote_count) || 0; });
  const total = Object.values(votes).reduce((sum, value) => sum + value, 0);
  if (!total) return { label: 'No ratings yet', total };
  const average = SEVERITIES.reduce((sum, level, index) => sum + index * votes[level], 0) / total;
  return { label: SEVERITIES[Math.round(average)], total };
}

function ratingMarkup(rows, book) {
  const ratings = CATEGORIES.map(([id, title]) => {
    const result = summarizeRating(rows, book.id, id);
    return `<li><strong>${escapeHtml(title)}:</strong> ${escapeHtml(result.label)}${result.total ? ` · ${result.total} ${result.total === 1 ? 'rating' : 'ratings'}` : ''}</li>`;
  }).join('');
  return `<section aria-label="Reader ratings"><h3>Reader ratings</h3><ul>${ratings}</ul></section>`;
}

function buildStructuredData(book, description, url, image) {
  return {
    '@context': 'https://schema.org',
    '@type': 'WebPage',
    name: `${book.title} by ${book.author} — Content Guide | Should I Read?`,
    url,
    description,
    mainEntity: {
      '@type': 'Book',
      name: book.title,
      author: { '@type': 'Person', name: book.author },
      isbn: normalizeIsbn(book.isbn) || undefined,
      image: image || undefined,
      genre: book.genre || undefined
    },
    isPartOf: { '@type': 'WebSite', name: 'Should I Read?', url: `${SITE_ORIGIN}/` },
    inLanguage: 'en-US'
  };
}

async function getAppShell(requestHost) {
  // Fetch the shell from the deployment serving this request. Using the
  // production domain here made Vercel preview book pages render an older
  // version of index.html, hiding branch-only UI and ignoring branch fixes.
  const host = String(requestHost || '').toLowerCase().replace(/:\d+$/, '');
  const isKnownHost = host === 'should-i-read.com'
    || host === 'www.should-i-read.com'
    || host === 'should-i-read.vercel.app'
    || /^should-i-read-[a-z0-9-]+-should-i-read\.vercel\.app$/.test(host);
  const origin = isKnownHost ? `https://${host}` : SITE_ORIGIN;
  const response = await fetch(`${origin}/index.html`);
  if (!response.ok) throw new Error(`App shell returned ${response.status}`);
  return response.text();
}

async function renderBookPage(book, shell) {
  const [summaryResponse] = await Promise.all([
    fetchPublic('rpc/get_public_rating_summary', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ p_book_id: book.id })
    })
  ]);
  if (!summaryResponse.ok) throw new Error(`Rating summary returned ${summaryResponse.status}`);
  const ratingRows = await summaryResponse.json();
  const title = `${book.title} by ${book.author} — Content Guide | Should I Read?`;
  const subject = `${book.title} by ${book.author}`;
  const subjectSnippet = subject.length > 70 ? `${subject.slice(0, 67).trimEnd()}…` : subject;
  const description = `Content ratings and spoiler-free notes for ${subjectSnippet}.`;
  const path = bookPath(book);
  const url = `${SITE_ORIGIN}${path}`;
  const rawCoverUrl = /^https:\/\//i.test(book.cover_url || '') ? book.cover_url : '';
  const resizedCoverUrl = rawCoverUrl.replace(/-L\.jpg(?=([?#]|$))/i, '-M.jpg');
  const coverUrl = resizedCoverUrl;
  let coverFallbackUrl = '';
  try {
    const parsedCover = new URL(resizedCoverUrl);
    if (parsedCover.hostname === 'covers.openlibrary.org') {
      const isbn = normalizeIsbn(book.isbn);
      if (isbn) coverFallbackUrl = `${SITE_ORIGIN}/api/book-cover?isbn=${encodeURIComponent(isbn)}`;
    }
  } catch (error) {}
  const robots = book.status === 'verified' ? 'index, follow' : 'noindex, follow';
  let html = shell;

  html = html.replace(/<title[^>]*>[\s\S]*?<\/title>/i, `<title id="pageTitle">${escapeHtml(title)}</title>`);
  html = replaceMeta(html, 'name=description', description);
  html = replaceMeta(html, 'name=robots', robots);
  html = replaceMeta(html, 'property=og:title', title);
  html = replaceMeta(html, 'property=og:description', description);
  html = replaceMeta(html, 'property=og:url', url);
  html = replaceMeta(html, 'property=og:type', 'website');
  html = replaceMeta(html, 'property=og:image', coverUrl || `${SITE_ORIGIN}/og-cover.jpg`);
  html = replaceMeta(html, 'property=og:image:alt', `Cover of ${book.title} by ${book.author}`);
  html = replaceMeta(html, 'name=twitter:title', title);
  html = replaceMeta(html, 'name=twitter:description', description);
  html = replaceMeta(html, 'name=twitter:image', coverUrl || `${SITE_ORIGIN}/og-cover.jpg`);
  html = replaceMeta(html, 'name=twitter:image:alt', `Cover of ${book.title} by ${book.author}`);
  html = html.replace(/<link\s+rel="canonical"[^>]*>/i, `<link rel="canonical" href="${escapeHtml(url)}" />`);
  html = html.replace(/<script\s+type="application\/ld\+json"\s+id="jsonLdSchema">[\s\S]*?<\/script>/i,
    `<script type="application/ld+json" id="jsonLdSchema">${xmlSafeJson(buildStructuredData(book, description, url, coverUrl))}</script>`);

  html = html.replace(/<section id="homeViewArea" class="space-y-6">[\s\S]*?<\/section>/i, '<section id="homeViewArea" class="hidden space-y-6"></section>');
  html = html.replace('<div id="bookViewArea" class="hidden !mt-0 space-y-5">', '<div id="bookViewArea" class="!mt-0 space-y-5">');
  const headerMarkup = `
    <div class="space-y-2">
      <p class="text-xs font-semibold uppercase tracking-wide text-stone-500">Reader content guide</p>
      <div class="flex items-start gap-4">
        ${coverUrl ? `<img src="${escapeHtml(coverUrl)}" ${coverFallbackUrl ? `data-fallback="${escapeHtml(coverFallbackUrl)}"` : ''} onerror="handleBookCoverError(this)" alt="${escapeHtml(book.title)} cover" width="112" height="168" class="w-20 h-[120px] object-cover rounded-lg border border-stone-200 bg-stone-100 shrink-0" />` : ''}
        <div>
          <h1 class="text-xl sm:text-2xl font-bold tracking-tight text-stone-900">${escapeHtml(book.title)}</h1>
          <p class="mt-1 text-sm text-stone-600">by <span class="font-semibold text-stone-900">${escapeHtml(book.author)}</span>${book.year ? ` · ${escapeHtml(book.year)}` : ''}</p>
          <p class="mt-3 text-sm text-stone-600">Spoiler-free reader ratings and context notes help you decide whether this book feels right before you read.</p>
        </div>
      </div>
    </div>`;
  const contentMarkup = `<div class="space-y-4"><h2 class="text-base font-bold text-stone-900">Reader content ratings</h2><p class="text-sm text-stone-600">Community ratings give a shared picture of each content category.</p>${ratingMarkup(ratingRows, book)}<p class="text-sm text-stone-600">Spoiler-free context notes add detail behind each rating.</p></div>`;
  html = html.replace(
    '<section id="bookHeaderCard" class="bg-white border border-stone-200 rounded-xl p-3 sm:p-6 shadow-sm"></section>',
    `<section id="bookHeaderCard" class="bg-white border border-stone-200 rounded-xl p-3 sm:p-6 shadow-sm">${headerMarkup}</section>`
  );
  html = html.replace(
    '<section id="bookContentArea" class="space-y-4"></section>',
    `<section id="bookContentArea" class="space-y-4">${contentMarkup}</section>`
  );
  return html;
}

async function renderFallback(shell, slug) {
  const title = 'Book Content Guide | Should I Read?';
  const path = `/book/${encodeURIComponent(slug)}`;
  let html = shell.replace(/<section id="homeViewArea" class="space-y-6">[\s\S]*?<\/section>/i, '<section id="homeViewArea" class="hidden space-y-6"></section>');
  html = replaceMeta(html, 'name=robots', 'noindex, follow');
  html = replaceMeta(html, 'name=description', 'Open this book page to view reader-built content ratings and spoiler-free context notes.');
  html = html.replace(/<title[^>]*>[\s\S]*?<\/title>/i, `<title>${escapeHtml(title)}</title>`);
  html = html.replace(/<link\s+rel="canonical"[^>]*>/i, `<link rel="canonical" href="${escapeHtml(`${SITE_ORIGIN}${path}`)}" />`);
  return html;
}

module.exports = async function bookPageHandler(req, res) {
  if (req.method !== 'GET') {
    res.statusCode = 405;
    res.setHeader('Allow', 'GET');
    return res.end('Method not allowed');
  }

  const slug = String(req.query?.slug || '').slice(0, 240);
  if (!slug || !/^[a-zA-Z0-9%._-]+$/.test(slug)) {
    res.statusCode = 400;
    return res.end('Invalid book URL');
  }

  try {
    const shellPromise = getAppShell(req.headers?.host);
    const [book, shell] = await Promise.all([findBook(slug), shellPromise]);
    const html = book ? await renderBookPage(book, shell) : await renderFallback(shell, slug);
    res.statusCode = 200;
    res.setHeader('Content-Type', 'text/html; charset=utf-8');
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('Cache-Control', book ? 'public, max-age=0, s-maxage=300, stale-while-revalidate=3600' : 'public, max-age=0, s-maxage=60');
    res.end(html);
  } catch (error) {
    console.error('Book page rendering failed:', error);
    res.statusCode = 503;
    res.setHeader('Content-Type', 'text/plain; charset=utf-8');
    res.setHeader('Cache-Control', 'no-store');
    res.end('Book page temporarily unavailable. Please try again shortly.');
  }
};
