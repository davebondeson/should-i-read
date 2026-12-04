const SITE_ORIGIN = 'https://should-i-read.com';
const SUPABASE_URL = 'https://swymoaixqfjzmysdrdlk.supabase.co';
// This publishable key is also used by the public site; it grants no elevated access.
const SUPABASE_PUBLISHABLE_KEY = 'sb_publishable_btHs_H3-futxyun-o1HYbg_ErGwVxhZ';
const PAGE_SIZE = 500;
const STATIC_PATHS = ['/', '/about', '/guidelines', '/verification-and-safety', '/privacy', '/browse'];

function sendXml(res, body, status = 200) {
  res.statusCode = status;
  res.setHeader('Content-Type', 'application/xml; charset=utf-8');
  res.setHeader('X-Content-Type-Options', 'nosniff');
  res.setHeader('Cache-Control', 'public, max-age=0, s-maxage=1800, stale-while-revalidate=86400');
  res.end(body);
}

async function fetchBooks(path, range, includeCount = false) {
  return fetch(`${SUPABASE_URL}/rest/v1/books?${path}`, {
    headers: {
      apikey: SUPABASE_PUBLISHABLE_KEY,
      Authorization: `Bearer ${SUPABASE_PUBLISHABLE_KEY}`,
      'Range-Unit': 'items',
      Range: `${range[0]}-${range[1]}`,
      ...(includeCount ? { Prefer: 'count=exact' } : {})
    }
  });
}

async function getVerifiedBookCount() {
  const response = await fetchBooks('select=id&status=eq.verified', [0, 0], true);
  if (!response.ok) throw new Error(`Book index returned ${response.status}`);
  const contentRange = response.headers.get('content-range') || '';
  const countText = contentRange.match(/\/(\d+)$/)?.[1];
  if (countText === undefined) throw new Error('Book index count was unavailable');
  return Number(countText);
}

function xmlEscape(value) {
  return String(value).replace(/[&<>"']/g, char => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&apos;' })[char]);
}

function bookPath(book) {
  const cleanTitle = String(book.title || 'book')
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/(^-|-$)/g, '')
    .slice(0, 50);
  const cleanIsbn = String(book.isbn || '').replace(/[-\s]/g, '').toUpperCase();
  const hasIsbn = /^(97(8|9))?\d{9}[\dX]$/.test(cleanIsbn);
  const identifier = hasIsbn ? cleanIsbn : book.id;
  return `/book/${encodeURIComponent(identifier)}-${cleanTitle}`;
}

module.exports = async function sitemapHandler(req, res) {
  try {
    const count = await getVerifiedBookCount();
    const pageCount = Math.max(1, Math.ceil((count + STATIC_PATHS.length) / PAGE_SIZE));
    const pageValue = req.query?.page;

    if (pageValue === undefined) {
      const entries = Array.from({ length: pageCount }, (_, page) =>
        `<sitemap><loc>${SITE_ORIGIN}/sitemap-pages/${page}</loc></sitemap>`
      ).join('');
      return sendXml(res, `<?xml version="1.0" encoding="UTF-8"?><sitemapindex xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">${entries}</sitemapindex>`);
    }

    const page = Number(pageValue);
    if (!Number.isInteger(page) || page < 0 || page >= pageCount) {
      return sendXml(res, 'Not found', 404);
    }

    const bookStart = page === 0 ? 0 : PAGE_SIZE - STATIC_PATHS.length + (page - 1) * PAGE_SIZE;
    const staticEntries = page === 0
      ? STATIC_PATHS.map(path => `<url><loc>${SITE_ORIGIN}${xmlEscape(path)}</loc></url>`)
      : [];
    const capacity = PAGE_SIZE - staticEntries.length;
    const bookCount = Math.max(0, Math.min(capacity, count - bookStart));
    let books = [];
    if (bookCount > 0) {
      const response = await fetchBooks(
        `select=id,title,isbn&status=eq.verified&order=id.asc`,
        [bookStart, bookStart + bookCount - 1]
      );
      if (!response.ok) throw new Error(`Book page returned ${response.status}`);
      books = await response.json();
    }

    const bookEntries = books.map(book =>
      `<url><loc>${SITE_ORIGIN}${xmlEscape(bookPath(book))}</loc></url>`
    );
    return sendXml(res, `<?xml version="1.0" encoding="UTF-8"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">${staticEntries.concat(bookEntries).join('')}</urlset>`);
  } catch (error) {
    console.error('Sitemap generation failed:', error);
    res.statusCode = 503;
    res.setHeader('Content-Type', 'text/plain; charset=utf-8');
    res.setHeader('Cache-Control', 'public, max-age=60, s-maxage=60');
    res.end('Sitemap temporarily unavailable');
  }
};
