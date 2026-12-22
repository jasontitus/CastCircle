// node web_editor_bench.js <index.html> ; all network is blocked/stubbed.
const { chromium } = require('playwright'); const fs = require('fs');
(async () => {
  const html = fs.readFileSync(process.argv[2], 'utf8');
  const b = await chromium.launch(); const page = await b.newPage({ viewport: { width: 1400, height: 900 } });
  const errs = []; page.on('pageerror', e => errs.push(e.message));
  await page.route('**/*', r => {
    const u = r.request().url();
    if (u === 'http://localhost/') return r.fulfill({ contentType: 'text/html', body: html });
    if (u.includes('supabase-js')) return r.fulfill({ contentType: 'text/javascript', body: `window.supabase={createClient(){const q=new Proxy(function(){},{get:(t,k)=>k==='then'?(f=>f({data:[],error:null})):()=>q,apply:()=>q});return {auth:{getSession:async()=>({data:{session:null}}),getUser:async()=>({data:{user:null}}),onAuthStateChange(){return{data:{subscription:{unsubscribe(){}}}}}},from:()=>q,rpc:()=>q}}};` });
    return r.abort();
  });
  await page.goto('http://localhost/');
  for (const n of [1200, 4000]) for (const mode of ['HEAD', 'colour map']) {
    const res = await page.evaluate(([n, mode]) => {
      if (!window.__orig) { window.__orig = charColor; }
      const names = Array.from({ length: 30 }, (_, i) => 'CHARACTER ' + i);
      scriptLines = Array.from({ length: n }, (_, i) => ({ id: 'id' + i, act: 'ACT ' + (1 + Math.floor(i / (n / 5))), scene: 'SCENE ' + (1 + Math.floor(i / (n / 20))), lineNumber: i, character: names[(i * 7) % 30], text: 'Now is the winter of our discontent made glorious summer ' + i, lineType: 'dialogue', stageDirection: '' }));
      selectedIndices.clear(); showScreen('editor-screen');
      let m = null;
      if (mode === 'HEAD') charColor = window.__orig;
      else { charColor = name => { if (!m || m.src !== scriptLines) { m = { src: scriptLines, map: new Map(getCharacters().map(c => [c.name, c.color])) }; } return m.map.get(name) || '#888'; }; }
      const med = a => a.sort((x, y) => x - y)[a.length >> 1];
      const js = [], full = [];
      render();
      for (let i = 0; i < 5; i++) { m = null; const t = performance.now(); render(); js.push(performance.now() - t); document.body.offsetHeight; full.push(performance.now() - t); }
      const h = performance.now(); pushUndo(); const undo = performance.now() - h;
      return { js: med(js), full: med(full), undo };
    }, [n, mode]);
    console.log(`${n} lines, ${mode}: render JS ${res.js.toFixed(0)} ms, with layout ${res.full.toFixed(0)} ms, undo snapshot ${res.undo.toFixed(1)} ms`);
  }
  if (errs.length) console.log('page errors', errs.slice(0, 3));
  await b.close();
})();
