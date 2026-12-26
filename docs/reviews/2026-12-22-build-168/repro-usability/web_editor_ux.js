// Runs web-editor/index.html against an in-memory stand-in for supabase-js.
// Nothing leaves the machine: every request except the local file is stubbed or aborted.
const { chromium } = require('playwright');
const HTML = process.argv[2], OUT = process.argv[3];
const STUB = `
(() => {
  const log = window.__log = [];
  const mk = (pid, n) => Array.from({length:n},(_,i)=>({id:pid+'-'+i, production_id:pid, order_index:i, act:'ACT I', scene:'SCENE 1', line_number:i, character:['HAMLET','OPHELIA','POLONIUS'][i%3], line_text:pid+' line '+i+' spoken in full', line_type:'dialogue', stage_direction:''}));
  const db = window.__db = {
    productions:[{id:'p1',title:'Hamlet',organizer_id:'u1',status:'draft',join_code:'ABC234',created_at:'2'},{id:'p2',title:'Macbeth',organizer_id:'u1',status:'draft',join_code:'DEF567',created_at:'1'}],
    cast_members:[], script_lines:[...mk('p1',40),...mk('p2',12)], recordings:[] };
  function q(table){ let op='select', filt=[], payload=null, single=false, ord=null;
    const run = async () => { await new Promise(r=>setTimeout(r, window.__delay||5));
      const t = db[table] || (db[table]=[]); const ok = r => filt.every(f=>f(r));
      if(op!=='select') log.push(op+' '+table+' '+(payload?[].concat(payload).length:t.filter(ok).length)+' '+(payload?[].concat(payload)[0].production_id:''));
      if(op==='delete'){ db[table]=t.filter(r=>!ok(r)); return {data:null,error:null}; }
      if(op==='insert'){ if(window.__failInsert) return {data:null,error:{message:'new row violates row-level security policy'}}; if(table==='script_lines'){ const ids=new Set(db[table].map(r=>r.id)); if([].concat(payload).some(r=>ids.has(r.id))) { log.push('insert REJECTED: duplicate primary key'); return {data:null,error:{message:'duplicate key value violates unique constraint "script_lines_pkey"'}}; } } db[table].push(...[].concat(payload)); return {data:payload,error:null}; }
      let d=t.filter(ok); if(ord) d.sort((a,b)=>a[ord]>b[ord]?1:-1); return {data: single?(d[0]||null):d, error:null}; };
    const o={ select(){return o}, order(c){ord=c;return o}, eq(c,v){filt.push(r=>r[c]===v);return o}, is(c,v){filt.push(r=>(r[c]??null)===v);return o}, in(c,v){filt.push(r=>v.includes(r[c]));return o}, not(){return o}, limit(){return o},
      single(){single=true;return o}, maybeSingle(){single=true;return o}, insert(p){op='insert';payload=p;return o}, delete(){op='delete';return o}, update(p){op='update';payload=p;return o}, then(a,b){return run().then(a,b)} };
    return o; }
  window.supabase={createClient:()=>({ from:q, rpc:async()=>({data:[],error:null}), storage:{from:()=>({createSignedUrl:async()=>({data:null}),getPublicUrl:()=>({data:{publicUrl:''}})})},
    auth:{ getSession:async()=>({data:{session: window.__session? {user:{id:'u1',email:'director@example.com'}}:null}}),
      signUp:async({email})=>({data:{user:{id:'new',email},session:null},error:null}),
      signInWithPassword:async()=>({data:{user:null},error:{message:'Invalid login credentials'}}), signOut:async()=>({}) } })};
})();`;
(async () => {
  const b = await chromium.launch();
  const open = async (opt={}) => { const p = await b.newPage({viewport:opt.vp||{width:1280,height:800}, hasTouch: !!opt.touch});
    await p.route('**/*', r => { const u=r.request().url(); if(u.startsWith('file:')) return r.continue(); if(u.includes('supabase-js')) return r.fulfill({contentType:'text/javascript',body:STUB}); return r.abort(); });
    await p.addInitScript(s=>{window.__session=s}, opt.session!==false);
    p.dialogs=[]; p.on('dialog', d=>{p.dialogs.push(d.type()+': '+d.message()); d.accept(d.type()==='prompt'?'':undefined)});
    await p.goto('file://'+HTML); await p.waitForTimeout(300); return p; };
  const log=(...a)=>console.log('WEB',...a);
  // 1 sign-up with email confirmation
  let p=await open({session:false});
  log('auth: forgot-password text present =', /forgot|reset/i.test(await p.locator('#auth-screen').innerText()));
  log('auth: "Create Account" is reachable by keyboard =', await p.evaluate(()=>{const a=document.getElementById('auth-toggle-link');return a.tabIndex>=0 && a.hasAttribute('href')}));
  await p.click('#auth-toggle-link'); await p.fill('#auth-email','new@example.com'); await p.fill('#auth-password','a-long-password'); await p.click('#auth-submit'); await p.waitForTimeout(300);
  log('sign-up, no session -> screen:', (await p.locator('body').innerText()).split('\n').slice(0,3).join(' / '), '| mentions email confirmation =', /confirm|check your/i.test(await p.locator('body').innerText()));
  // 2 edit, switch production inside the 5 s autosave window
  p=await open(); await p.click('.production-item[data-id=p1]'); await p.waitForTimeout(300);
  await p.dblclick('.line-text[data-line-index="0"]'); await p.keyboard.type('EDITED BY THE DIRECTOR'); await p.keyboard.press('Enter');
  log('after edit indicator =', (await p.innerText('#save-indicator')).trim());
  await p.click('#btn-switch-production-editor'); await p.waitForTimeout(200); await p.click('.production-item[data-id=p2]'); await p.waitForTimeout(6000);
  log('switch: dialogs =', JSON.stringify(p.dialogs), 'writes =', JSON.stringify(await p.evaluate(()=>__log)));
  log('switch: p1 line 0 in cloud =', await p.evaluate(()=>__db.script_lines.find(l=>l.id==='p1-0')?.line_text));
  // 2b slow network: autosave fires while the other production is loading
  p=await open(); await p.click('.production-item[data-id=p1]'); await p.waitForTimeout(300);
  await p.dblclick('.line-text[data-line-index="0"]'); await p.keyboard.type('EDITED BY THE DIRECTOR'); await p.keyboard.press('Enter');
  await p.click('#btn-switch-production-editor'); await p.waitForTimeout(3600); await p.evaluate(()=>{window.__delay=1500}); await p.click('.production-item[data-id=p2]'); await p.waitForTimeout(12000);
  log('slow switch: writes =', JSON.stringify(await p.evaluate(()=>__log)), '| p2 lines in cloud =', JSON.stringify(await p.evaluate(()=>__db.script_lines.filter(l=>l.production_id==='p2').slice(0,2).map(l=>l.line_text))), await p.evaluate(()=>__db.script_lines.filter(l=>l.production_id==='p2').length), '| screen:', (await p.locator('body').innerText()).split('\n').slice(0,8).join(' / '));
  await p.screenshot({path:OUT+'/web_after_switch.png'});
  // 3 keyboard
  p=await open(); await p.click('.production-item[data-id=p1]'); await p.waitForTimeout(300);
  await p.click('.script-line[data-index="3"] .line-number'); await p.keyboard.press('Alt+ArrowDown'); await p.waitForTimeout(100);
  log('Alt+Down: line 3 now =', await p.innerText('.line-text[data-line-index="3"]'), '| selected index =', await p.evaluate(()=>[...selectedIndices]));
  const f=[]; await p.evaluate(()=>document.activeElement.blur()); for(let i=0;i<30;i++){ await p.keyboard.press('Tab'); f.push(await p.evaluate(()=>document.activeElement.id||document.activeElement.tagName)); }
  log('30 Tab presses focus:', [...new Set(f)].join(','));
  // 4 phone width
  p=await open({vp:{width:390,height:844},touch:true}); await p.screenshot({path:OUT+'/web_productions_phone.png'}); await p.click('.production-item[data-id=p1]'); await p.waitForTimeout(400);
  await p.screenshot({path:OUT+'/web_editor_phone.png'});
  for(const id of ['btn-save-cloud','btn-switch-production-editor','btn-signout-editor','btn-rename-char','btn-delete-selected']) { const bx=await p.locator('#'+id).boundingBox(); log('390px', id, bx?`x=${Math.round(bx.x)}..${Math.round(bx.x+bx.width)} h=${Math.round(bx.height)} ${bx.x+bx.width>390?'OFF-SCREEN':''}`:'NOT RENDERED'); }
  log('390px page can scroll sideways =', await p.evaluate(()=>{const s=document.scrollingElement; s.scrollLeft=500; return getComputedStyle(document.body).overflow+' scrollLeft='+s.scrollLeft}));
  p=await open(); await p.click('.production-item[data-id=p1]'); await p.waitForTimeout(400); await p.screenshot({path:OUT+'/web_editor_desktop.png'});
  await b.close();
})().catch(e=>{console.error(e);process.exit(1)});
