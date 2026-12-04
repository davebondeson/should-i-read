const GOOGLE_BOOKS_URL = 'https://www.googleapis.com/books/v1/volumes';
const SITE_ORIGIN = 'https://should-i-read.com';

function normalizeIsbn(value) {
  const isbn = String(value || '').replace(/[-\s]/g, '').toUpperCase();
  return /^(97(8|9))?\d{9}[\dX]$/.test(isbn) ? isbn : '';
}

module.exports = async function handler(req, res) {
  if (req.method !== 'GET' && req.method !== 'HEAD') {
    res.setHeader('Allow', 'GET, HEAD');
    return res.status(405).end();
  }

  const isbn = normalizeIsbn(req.query?.isbn);
  if (!isbn || !process.env.GOOGLE_BOOKS_API_KEY) {
    res.setHeader('Cache-Control', 'public, max-age=300, s-maxage=3600');
    return res.status(404).end();
  }

  const params = new URLSearchParams({ q: `isbn:${isbn}`, maxResults: '1', key: process.env.GOOGLE_BOOKS_API_KEY });
  try {
    const response = await fetch(`${GOOGLE_BOOKS_URL}?${params}`, {
      signal: AbortSignal.timeout(5000),
      headers: { 'User-Agent': `Should-IRead/1.0 (${SITE_ORIGIN})` }
    });
    if (!response.ok) throw new Error(`Google Books returned ${response.status}`);

    const result = await response.json();
    const imageUrl = result.items?.[0]?.volumeInfo?.imageLinks?.thumbnail
      || result.items?.[0]?.volumeInfo?.imageLinks?.smallThumbnail;
    if (!imageUrl) {
      res.setHeader('Cache-Control', 'public, max-age=3600, s-maxage=86400');
      return res.status(404).end();
    }

    const coverUrl = new URL(imageUrl);
    if (coverUrl.hostname !== 'books.google.com') return res.status(502).end();
    coverUrl.protocol = 'https:';
    res.setHeader('Location', coverUrl.toString());
    res.setHeader('Cache-Control', 'public, max-age=86400, s-maxage=604800, stale-while-revalidate=2592000');
    res.setHeader('X-Content-Type-Options', 'nosniff');
    return res.status(302).end();
  } catch (error) {
    res.setHeader('Cache-Control', 'no-store');
    return res.status(502).end();
  }
};
