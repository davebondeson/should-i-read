const fs = require('node:fs');
const vm = require('node:vm');

const html = fs.readFileSync('index.html', 'utf8');
const scripts = [...html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)];
const inlineScripts = scripts.filter(([, attributes, body]) =>
  !/\bsrc\s*=/.test(attributes) && !/application\/ld\+json/i.test(attributes) && body.trim()
);

if (!inlineScripts.length) throw new Error('No inline application script found');
inlineScripts.forEach(([, , body], index) => new vm.Script(body, { filename: `index-inline-${index + 1}.js` }));
console.log(`Parsed ${inlineScripts.length} inline script(s).`);
