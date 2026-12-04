const SITE_ORIGIN = 'https://should-i-read.com';
const UPSTREAM_TIMEOUT_MS = 8000;

function sendJson(res, status, body, cacheControl) {
  res.setHeader('Content-Type', 'application/json; charset=utf-8');
  res.setHeader('Cache-Control', cacheControl);
  res.statusCode = status;
  res.end(JSON.stringify(body));
}

async function fetchCatalogJson(url) {
  const response = await fetch(url, {
    signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    headers: { 'User-Agent': `ShouldIRead/1.0 (${SITE_ORIGIN})` }
  });
  if (!response.ok) throw new Error(`Catalog returned ${response.status}`);
  return response.json();
}

module.exports = async function bookSearchHandler(req, res) {
  if (req.method !== 'GET') {
    res.setHeader('Allow', 'GET');
    return sendJson(res, 405, { error: 'Method not allowed' }, 'no-store');
  }

  const query = String(req.query.query || '').trim().slice(0, 160);
  const limit = Math.max(1, Math.min(8, Number.parseInt(req.query.limit, 10) || 6));
  const digitsOnly = query.replace(/[-\s]/g, '');
  const isIsbn = /^(97(8|9))?\d{9}(\d|X)$/i.test(digitsOnly);
  if (!query || (!isIsbn && query.length < 3)) {
    return sendJson(res, 400, { error: 'Enter at least three characters or a valid ISBN.' }, 'no-store');
  }

  const fields = 'key,title,author_name,first_publish_year,isbn,cover_i,cover_edition_key,edition_key,subject';
  const olParams = new URLSearchParams({ fields, limit: String(limit) });
  if (isIsbn) olParams.set('isbn', digitsOnly);
  else olParams.set('q', query);
  const gbQuery = isIsbn ? `isbn:${digitsOnly}` : query;
  const googleParams = new URLSearchParams({ q: gbQuery, maxResults: String(limit) });
  if (process.env.GOOGLE_BOOKS_API_KEY) googleParams.set('key', process.env.GOOGLE_BOOKS_API_KEY);
  const providers = [
    fetchCatalogJson(`https://openlibrary.org/search.json?${olParams}`)
      .then(data => ({ provider: 'openLibrary', data, failed: false }))
      .catch(error => ({ provider: 'openLibrary', failed: true, error })),
    fetchCatalogJson(`https://www.googleapis.com/books/v1/volumes?${googleParams}`)
      .then(data => ({ provider: 'googleBooks', data, failed: false }))
      .catch(error => ({ provider: 'googleBooks', failed: true, error }))
  ];
  const pending = new Set(providers.map(provider => {
    let tracked;
    tracked = provider.then(result => ({ tracked, result }));
    return tracked;
  }));
  const results = {};
  const providerFailures = {};
  let successfulProviders = 0;
  let failedProviders = 0;

  while (pending.size) {
    const settled = await Promise.race(pending);
    pending.delete(settled.tracked);
    const { provider, data, failed } = settled.result;
    if (failed) {
      failedProviders += 1;
      providerFailures[provider] = settled.result.error?.name === 'TimeoutError'
        ? 'timeout'
        : (String(settled.result.error?.message || '').match(/Catalog returned (\d{3})/)?.[1]
          ? `http_${String(settled.result.error.message).match(/Catalog returned (\d{3})/)[1]}`
          : (settled.result.error?.name || 'network_error'));
      continue;
    }
    successfulProviders += 1;
    results[provider] = data;
    const hasBooks = provider === 'openLibrary' ? data?.docs?.length : data?.items?.length;
    if (hasBooks && pending.size) {
      const grace = new Promise(resolve => setTimeout(() => resolve(null), 220));
      const second = await Promise.race([...pending, grace]);
      if (second) {
        pending.delete(second.tracked);
        const { provider: secondProvider, data: secondData, failed: secondFailed } = second.result;
        if (secondFailed) {
          failedProviders += 1;
          providerFailures[secondProvider] = second.result.error?.name === 'TimeoutError'
            ? 'timeout'
            : (String(second.result.error?.message || '').match(/Catalog returned (\d{3})/)?.[1]
              ? `http_${String(second.result.error.message).match(/Catalog returned (\d{3})/)[1]}`
              : (second.result.error?.name || 'network_error'));
        }
        else {
          successfulProviders += 1;
          results[secondProvider] = secondData;
        }
      }
      break;
    }
  }

  const hasResults = Boolean(results.openLibrary?.docs?.length || results.googleBooks?.items?.length);
  if (!successfulProviders || (!hasResults && failedProviders)) {
    const body = { error: 'Catalog search is temporarily unavailable.' };
    if (req.query.debug === '1') body.providers = providerFailures;
    return sendJson(res, 503, body, 'no-store');
  }
  return sendJson(res, 200, results, 'public, max-age=30, s-maxage=300, stale-while-revalidate=3600');
};
