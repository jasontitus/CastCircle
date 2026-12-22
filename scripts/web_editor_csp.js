// The hosting rules in firebase.json allow only the script that is written in
// web-editor/index.html, by its hash. Run this after every change to it:
//
//   node scripts/web_editor_csp.js           write the current hash
//   node scripts/web_editor_csp.js --check   fail if it is out of date
//
// `firebase deploy` runs the check, as the page would not start otherwise.
const fs = require('node:fs');
const path = require('node:path');
const { createHash } = require('node:crypto');

const root = path.resolve(__dirname, '..');
const config = path.join(root, 'firebase.json');
const html = fs.readFileSync(path.join(root, 'web-editor/index.html'), 'utf8');
const [, source] = html.match(/<script src="([^"]+)"/);
const inline = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)]
  .map(([, script]) => `'sha256-${createHash('sha256').update(script).digest('base64')}'`);
const rule = `script-src ${[source, ...inline].join(' ')};`;

const current = fs.readFileSync(config, 'utf8');
const updated = current.replace(/script-src [^;]*;/, () => rule);
if (updated !== current && process.argv.includes('--check')) {
  console.error('firebase.json is out of date for web-editor/index.html. Run: node scripts/web_editor_csp.js');
  process.exit(1);
}
if (updated !== current) fs.writeFileSync(config, updated);
if (!updated.includes(rule)) {
  console.error('firebase.json has no script-src rule');
  process.exit(1);
}
