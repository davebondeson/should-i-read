const VALID_SIZES = new Set(['S', 'M', 'L']);

function getIdentity(query) {
  if (/^\d{1,12}$/.test(query.id || '')) return { type: 'id', value: query.id };
  const isbn = String(query.isbn || '').replace(/[-\s]/g, '').toUpperCase();
  if (/^(97(8|9))?\d{9}[\dX]$/.test(isbn)) return { type: 'isbn', value: isbn };
  const olid = String(query.olid || '').toUpperCase();
  if (/^OL\d+[MW]$/.test(olid)) return { type: 'olid', value: olid };
  return null;
}

module.exports = async function handler(req, res) {
  if (req.method !== 'GET' && req.method !== 'HEAD') {
    res.setHeader('Allow', 'GET, HEAD');
    return res.status(405).end();
  }

  const identity = getIdentity(req.query || {});
  const size = String(req.query?.size || 'M').toUpperCase();
  if (!identity || !VALID_SIZES.has(size)) return res.status(400).end();

  const target = `https://covers.openlibrary.org/b/${identity.type}/${encodeURIComponent(identity.value)}-${size}.jpg?default=false`;
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 8000);

  try {
    const upstream = await fetch(target, {
      signal: controller.signal,
      headers: { 'User-Agent': 'Should-I-Read/1.0 (https://should-i-read.com)' }
    });
    if (!upstream.ok) return res.status(upstream.status === 404 ? 404 : 502).end();

    const contentType = upstream.headers.get('content-type') || '';
    if (!/^image\/(jpeg|png|webp|gif)$/i.test(contentType)) return res.status(404).end();

    const image = Buffer.from(await upstream.arrayBuffer());
    res.setHeader('Content-Type', contentType);
    res.setHeader('Content-Length', image.length);
    res.setHeader('Cache-Control', 'public, max-age=86400, s-maxage=604800, stale-while-revalidate=2592000');
    res.setHeader('X-Content-Type-Options', 'nosniff');
    return res.status(200).send(image);
  } catch (error) {
    return res.status(error.name === 'AbortError' ? 504 : 502).end();
  } finally {
    clearTimeout(timeout);
  }
};
