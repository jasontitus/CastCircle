// Drives web-editor/index.html in a headless browser against a stand-in for
// the server that keeps the real rules: writes only through the functions, at
// most 1,000 rows per read, stale and recorded lines refused. Every case about
// saving runs against the schema before and after 20261222120000. Nothing
// leaves the machine: all other requests are aborted.
//
//   node scripts/tests/web_editor_test.js [part of a test name]
//
// Needs Playwright with Chromium (npm install -g playwright; npx playwright
// install chromium).
const assert = require('node:assert/strict');
const path = require('node:path');
const { randomUUID } = require('node:crypto');

let chromium;
try {
  ({ chromium } = require('playwright'));
} catch (_) {
  try {
    const root = require('node:child_process').execSync('npm root -g', { encoding: 'utf8' }).trim();
    ({ chromium } = require(path.join(root, 'playwright')));
  } catch (__) {
    console.error('Playwright is missing. Run: npm install -g playwright && npx playwright install chromium');
    process.exit(1);
  }
}

const PAGE = path.resolve(__dirname, '../../web-editor/index.html');
const DIRECTOR = { id: 'd0000000-0000-4000-8000-000000000001', email: 'director@example.com' };
const ACTOR = { id: 'a0000000-0000-4000-8000-000000000002', email: 'actor@example.com' };
const PLAY = '10000000-0000-4000-8000-000000000001';
const OTHER_PLAY = '20000000-0000-4000-8000-000000000002';
const LONG_PLAY = '30000000-0000-4000-8000-000000000003';
const lineId = (production, i) => `${production.slice(0, 8)}-1111-4000-8000-${String(i).padStart(12, '0')}`;
const sceneId = (production, i) => `${production.slice(0, 8)}-5555-4000-8000-${String(i).padStart(12, '0')}`;

// ── The server ─────────────────────────────────────────

/// Argument names by function; `?` marks one with a default.
const FUNCTIONS = {
  replace_script: ['p_production_id', 'p_lines', 'p_scenes'],
  create_production: ['p_id', 'p_title', 'p_join_code'],
  create_cast_invitation: ['p_id', 'p_production_id', 'p_character_name', 'p_display_name', 'p_contact_info', 'p_role'],
  lookup_production_by_join_code: ['lookup_code'],
  fetch_cast_for_join: ['prod_id', 'code'],
  claim_cast_invitation: ['member_id', 'code'],
  join_production: ['prod_id', 'code', 'char_name?', 'display_name?'],
  delete_recording_metadata: ['p_production_id', 'p_line_id', 'p_user_id', 'p_audio_url', 'p_object_name'],
  claim_recording_cleanup: ['p_production_id', 'p_requested_by'],
  complete_recording_cleanup: ['p_cleanup_id'],
};
const fail = (message, code = 'P0001', details = null) => { throw { message, code, details }; };

class Server {
  constructor({ migrated = true } = {}) {
    this.migrated = migrated;
    this.offline = false;
    this.delay = 0;
    this.writes = [];     // one entry per accepted write
    this.refused = [];    // writes the rules turned away
    this.emails = [];
    this.files = new Set();
    this.cleanup = [];
    this.productions = [
      { id: PLAY, title: 'Hamlet', organizer_id: DIRECTOR.id, join_code: 'ABC234', created_at: '2' },
      { id: OTHER_PLAY, title: 'Macbeth', organizer_id: DIRECTOR.id, join_code: 'DEF567', created_at: '1' },
      { id: LONG_PLAY, title: 'Long play', organizer_id: DIRECTOR.id, join_code: 'GHJ234', created_at: '0' },
    ];
    this.cast_members = [];
    this.recordings = [];
    this.script_lines = [];
    this.script_scenes = [];
    this.seed(PLAY, 40);
    this.seed(OTHER_PLAY, 12);
    this.seed(LONG_PLAY, 1300);
    // As the app stores them: names and notes the lines do not carry, and a
    // boundary (12) that is not where the act and scene tags change (10).
    this.script_scenes = this.script_scenes.filter(s => s.production_id !== PLAY);
    [[0, 11, 'ACT I, The ramparts', 'Elsinore', 'Cold night'], [12, 24, 'ACT I, SCENE 2', 'SCENE 2', ''],
      [25, 39, 'ACT II, SCENE 3', 'SCENE 3', 'Two chairs']].forEach(([start, end, name, location, description], i) => {
      this.script_scenes.push({
        id: sceneId(PLAY, i), production_id: PLAY, sort_order: i, scene_name: name, act: i < 2 ? 'ACT I' : 'ACT II',
        location, description, start_line_index: start, end_line_index: end, characters: 'HAMLET,OPHELIA,POLONIUS',
      });
    });
    const shared = this.line(PLAY, 5);
    shared.character = 'HAMLET, OPHELIA';
    shared.multi_characters = ['HAMLET', 'OPHELIA'];
  }

  seed(production, count) {
    const names = ['HAMLET', 'OPHELIA', 'POLONIUS'];
    for (let i = 0; i < count; i++) {
      this.script_lines.push({
        id: lineId(production, i), production_id: production, order_index: i, act: i < 25 ? 'ACT I' : 'ACT II',
        scene: i < 10 ? 'SCENE 1' : i < 25 ? 'SCENE 2' : 'SCENE 3', line_number: i + 1, character: names[i % 3],
        line_text: `Line ${i} spoken in full`, line_type: 'dialogue', stage_direction: '', multi_characters: null,
      });
    }
    Object.assign(this.production(production), {
      script_revision: randomUUID(), script_line_count: count, script_scene_count: 0,
    });
  }

  production(id) { return this.productions.find(p => p.id === id); }
  line(production, i) { return this.lines(production)[i]; }
  lines(production) {
    return this.script_lines.filter(l => l.production_id === production).sort((a, b) => a.order_index - b.order_index);
  }
  scenes(production) {
    return this.script_scenes.filter(s => s.production_id === production).sort((a, b) => a.sort_order - b.sort_order);
  }
  record(user, i, { recordedAt = '2026-12-01T10:00:00Z' } = {}) {
    const line_id = lineId(PLAY, i);
    const name = `${PLAY}/${user.id}/HAMLET/${line_id}-take 1.m4a`;
    this.files.add(name);
    this.recordings.push({
      production_id: PLAY, line_id, user_id: user.id, duration_ms: 2000, recorded_at: recordedAt,
      audio_url: `https://example.supabase.co/storage/v1/object/public/recordings/${encodeURIComponent(name).replaceAll('%2F', '/')}`,
    });
  }
  addMember(user, character, name) {
    this.cast_members.push({
      id: randomUUID(), production_id: PLAY, user_id: user?.id ?? null, character_name: character,
      display_name: name, role: 'actor', created_at: String(this.cast_members.length).padStart(4, '0'),
    });
    return this.cast_members.at(-1);
  }
  isMember(production, user) {
    return this.production(production)?.organizer_id === user?.id ||
      this.cast_members.some(m => m.production_id === production && m.user_id === user?.id);
  }

  query({ table, op, filters, order, range, single, returning }, user) {
    const matches = row => filters.every(([kind, column, value]) =>
      kind === 'in' ? value.includes(row[column]) : row[column] === value);
    if (op !== 'select') {
      // The policies: no direct writes to scripts, productions or recordings.
      const allowed = op === 'delete' && table === 'cast_members';
      if (!allowed) {
        this.refused.push(`${op} ${table}`);
        if (op === 'delete') return []; // a delete the policies filter out is silent
        fail(`new row violates row-level security policy for table "${table}"`, '42501');
      }
      const gone = this.cast_members.filter(m => matches(m) &&
        (this.production(m.production_id).organizer_id === user?.id || m.user_id === user?.id));
      this.cast_members = this.cast_members.filter(m => !gone.includes(m));
      if (gone.length) this.writes.push('delete cast_members');
      return returning ? gone : null;
    }
    let rows = this[table].filter(r => matches(r) && this.isMember(table === 'productions' ? r.id : r.production_id, user));
    rows = [...rows].sort((a, b) => {
      for (const [column, ascending] of order) {
        if (a[column] !== b[column]) return (a[column] < b[column] ? -1 : 1) * (ascending ? 1 : -1);
      }
      return 0;
    });
    if (range) rows = rows.slice(range[0], range[1] + 1);
    rows = rows.slice(0, 1000); // max_rows, without any sign that more exist
    if (single) return rows[0] ?? null;
    return rows;
  }

  rpc(name, args, user) {
    const signature = [...(FUNCTIONS[name] || [])];
    if (name === 'replace_script' && this.migrated) signature.push('p_base_revision?', 'p_remove_recorded?');
    const known = signature.map(a => a.replace('?', ''));
    if (!signature.length || Object.keys(args).some(a => !known.includes(a)) ||
        signature.some(a => !a.endsWith('?') && !(a in args))) {
      fail(`Could not find the function public.${name}(${Object.keys(args).join(', ')}) in the schema cache`, 'PGRST202');
    }
    if (!user) fail('permission denied for function', '42501');
    return this[name](args, user);
  }

  replace_script({ p_production_id: id, p_lines: lines, p_scenes: scenes, p_base_revision: base, p_remove_recorded: remove = [] }, user) {
    const production = this.production(id);
    if (production?.organizer_id !== user.id) fail('Only the production organizer may replace its script');
    const unique = values => new Set(values).size === values.length;
    if (!lines.every((l, i) => l.production_id === id && l.order_index === i && Number.isInteger(l.line_number) &&
          ['dialogue', 'stageDirection', 'header', 'song'].includes(l.line_type) &&
          (l.multi_characters === null || Array.isArray(l.multi_characters))) || !unique(lines.map(l => l.id))) {
      fail('Invalid script line payload');
    }
    if (!scenes.every((s, i) => s.production_id === id && s.sort_order === i && s.start_line_index >= 0 &&
          s.end_line_index >= s.start_line_index && s.end_line_index < lines.length) || !unique(scenes.map(s => s.id))) {
      fail('Invalid script scene payload');
    }
    if (base && base !== production.script_revision) {
      fail('The script changed on another device', 'CC001', production.script_revision);
    }
    const kept = new Set(lines.map(l => l.id));
    const blocked = this.lines(id).filter(l => !kept.has(l.id) && !remove.includes(l.id) &&
      this.recordings.some(r => r.line_id === l.id));
    if (blocked.length) {
      if (!this.migrated) fail('Recorded script lines cannot be removed');
      fail('Recorded script lines cannot be removed', 'CC002', JSON.stringify(blocked.slice(0, 50).map(l => ({
        line_id: l.id, character: l.character, line_text: l.line_text,
        recorded_by: this.recordings.filter(r => r.line_id === l.id)
          .map(r => this.cast_members.find(m => m.user_id === r.user_id)?.display_name).filter(Boolean),
      }))));
    }
    for (const r of this.recordings.filter(r => remove.includes(r.line_id) && !kept.has(r.line_id))) this.dropRecording(r, user);
    this.script_lines = [...this.script_lines.filter(l => l.production_id !== id), ...structuredClone(lines)];
    this.script_scenes = [...this.script_scenes.filter(s => s.production_id !== id), ...structuredClone(scenes)];
    Object.assign(production, { script_revision: randomUUID(), script_line_count: lines.length, script_scene_count: scenes.length });
    this.writes.push(`replace_script ${production.title}`);
    return { revision: production.script_revision, line_count: lines.length, scene_count: scenes.length };
  }

  create_production({ p_id, p_title, p_join_code }, user) {
    if (this.productions.some(p => p.join_code === p_join_code)) fail('duplicate key value', '23505');
    this.productions.push({
      id: p_id, title: p_title, organizer_id: user.id, join_code: p_join_code, created_at: '3',
      script_revision: null, script_line_count: 0, script_scene_count: 0,
    });
    this.writes.push('create_production');
    return { id: p_id, title: p_title, organizer_id: user.id, join_code: p_join_code };
  }

  create_cast_invitation(args, user) {
    if (this.production(args.p_production_id)?.organizer_id !== user.id) fail('Only the production organizer may create invitations');
    const row = this.addMember(null, args.p_character_name, args.p_display_name);
    this.writes.push('create_cast_invitation');
    return row;
  }

  lookup_production_by_join_code({ lookup_code }) {
    const found = this.productions.find(p => p.join_code === lookup_code.toUpperCase());
    return found ? { id: found.id, title: found.title } : null;
  }
  fetch_cast_for_join({ prod_id, code }) {
    if (this.production(prod_id)?.join_code !== code) return [];
    return this.cast_members.filter(m => m.production_id === prod_id)
      .map(m => ({ id: m.id, character_name: m.character_name, role: m.role, is_claimed: !!m.user_id }));
  }
  claim_cast_invitation({ member_id, code }, user) {
    const member = this.cast_members.find(m => m.id === member_id);
    if (!member || this.production(member.production_id).join_code !== code) return 'invalid_code';
    if (member.user_id && member.user_id !== user.id) return 'already_claimed';
    member.user_id = user.id;
    this.writes.push('claim_cast_invitation');
    return 'claimed';
  }
  join_production({ prod_id, code, char_name = '', display_name = '' }, user) {
    if (this.production(prod_id)?.join_code !== code) fail('Invalid join code');
    this.writes.push('join_production');
    return this.addMember(user, char_name, display_name);
  }

  dropRecording(recording, requestedBy) {
    this.recordings = this.recordings.filter(r => r !== recording);
    const object_name = decodeURIComponent(recording.audio_url.split('/recordings/')[1]);
    this.cleanup.push({ id: randomUUID(), object_name, requested_by: requestedBy.id });
  }
  delete_recording_metadata(args, user) {
    if (args.p_user_id !== user.id) fail('Recordings may only be deleted by their owner');
    const recording = this.recordings.find(r => r.production_id === args.p_production_id &&
      r.line_id === args.p_line_id && r.user_id === args.p_user_id && r.audio_url === args.p_audio_url);
    if (!recording) return { deleted: false };
    this.dropRecording(recording, user);
    this.writes.push('delete_recording_metadata');
    return { deleted: true };
  }
  claim_recording_cleanup({ p_requested_by }, user) {
    return this.cleanup.filter(c => c.requested_by === user.id && p_requested_by === user.id)
      .map(({ id, object_name }) => ({ id, object_name }));
  }
  complete_recording_cleanup({ p_cleanup_id }) {
    const row = this.cleanup.find(c => c.id === p_cleanup_id);
    if (!row || this.files.has(row.object_name)) return false;
    this.cleanup = this.cleanup.filter(c => c !== row);
    return true;
  }

  storage({ op, names }, user) {
    if (op === 'sign') {
      if (!this.files.has(names[0])) fail('Object not found', '404');
      return { signedUrl: `https://signed.example/${names[0]}` };
    }
    const allowed = names.filter(n => this.files.has(n) && (n.split('/')[1] === user.id || this.cleanup.some(c => c.object_name === n)));
    allowed.forEach(n => this.files.delete(n));
    return allowed.map(name => ({ name }));
  }

  auth({ op, args }, state) {
    if (op === 'signUp') return { user: { id: randomUUID(), email: args.email }, session: null };
    if (op === 'signInWithPassword') {
      const user = [DIRECTOR, ACTOR].find(u => u.email === args.email && args.password === 'correct horse battery');
      if (!user) fail('Invalid login credentials', 'invalid_credentials');
      state.user = user;
      return { user, session: { user } };
    }
    if (op === 'signOut') { state.user = null; return null; }
    if (op === 'updateUser') {
      if (!state.user) fail('Auth session missing!');
      state.password = args.password;
      return { user: state.user };
    }
    this.emails.push([op, ...args]);
    return {};
  }

  async handle(request, state) {
    if (this.delay) await new Promise(r => setTimeout(r, this.delay));
    if (this.offline) return { data: null, error: { message: 'TypeError: Failed to fetch' } };
    try {
      return { data: structuredClone(this[request.kind === 'rpc' ? 'callRpc' : request.kind](request, state.user, state)), error: null };
    } catch (error) {
      if (!error.code && !(error.message && !error.stack)) throw error;
      return { data: null, error };
    }
  }
  callRpc({ name, args }, user) { return this.rpc(name, args, user); }
}
const authOf = Server.prototype.auth;
Server.prototype.auth = function (request, _user, state) { return authOf.call(this, request, state); };

/// Takes the place of supabase-js. Every call goes to the Server above.
function clientStub({ session, recovery }) {
  const send = request => window.__backend(request);
  const query = table => {
    const q = { kind: 'query', table, op: 'select', filters: [], order: [], single: false };
    const builder = {
      select() { q.returning = true; return builder; },
      insert(rows) { q.op = 'insert'; q.rows = rows; return builder; },
      update(rows) { q.op = 'update'; q.rows = rows; return builder; },
      delete() { q.op = 'delete'; return builder; },
      eq(column, value) { q.filters.push(['eq', column, value]); return builder; },
      in(column, value) { q.filters.push(['in', column, value]); return builder; },
      order(column, { ascending = true } = {}) { q.order.push([column, ascending]); return builder; },
      range(from, to) { q.range = [from, to]; return builder; },
      maybeSingle() { q.single = true; return builder; },
      then(resolve, reject) { return send(q).then(resolve, reject); },
    };
    return builder;
  };
  const auth = (op, args) => send({ kind: 'auth', op, args });
  window.Audio = class extends EventTarget {
    constructor(url) { super(); window.__played = url; this.currentTime = 0; this.duration = 2; }
    play() { return Promise.resolve(); }
    pause() {}
  };
  window.supabase = {
    createClient: (_url, _key, options) => {
      window.__clientOptions = options;
      let listener = () => {};
      return {
        from: query,
        rpc: (name, args) => send({ kind: 'rpc', name, args }),
        storage: { from: () => ({
          createSignedUrl: name => send({ kind: 'storage', op: 'sign', names: [name] }),
          remove: names => send({ kind: 'storage', op: 'remove', names }),
        }) },
        auth: {
          onAuthStateChange: callback => { listener = callback; },
          initialize: async () => {
            if (recovery) setTimeout(() => listener('PASSWORD_RECOVERY', { user: recovery }), 0);
            return { error: null };
          },
          getSession: async () => ({ data: { session: session ? { user: session } : null } }),
          signUp: args => auth('signUp', args),
          signInWithPassword: args => auth('signInWithPassword', args),
          updateUser: args => auth('updateUser', args),
          signOut: () => auth('signOut'),
          resend: args => auth('resend', [args.email]),
          resetPasswordForEmail: (email, { redirectTo }) => auth('resetPasswordForEmail', [email, redirectTo]),
        },
      };
    },
  };
}

// ── Driving the page ───────────────────────────────────

let browser;
const open = [];

/// Opens the editor in a browser of its own, signed in as `user`.
async function visit(server, { user = DIRECTOR, search = '', width = 1280, height = 800, recovery = null, answer = () => true } = {}) {
  const context = await browser.newContext({ viewport: { width, height }, hasTouch: width < 768 });
  open.push(context);
  const page = await context.newPage();
  const state = { user: recovery || user };
  page.state = state;
  page.dialogs = [];
  page.on('dialog', dialog => {
    page.dialogs.push(dialog.message());
    const reply = answer(dialog.message());
    return reply === false ? dialog.dismiss() : dialog.accept(typeof reply === 'string' ? reply : undefined);
  });
  page.on('pageerror', error => { page.crash = error; });
  await page.exposeFunction('__backend', request => server.handle(request, state));
  await page.route('**/*', route => {
    const url = route.request().url();
    if (url.startsWith('file:')) return route.continue();
    if (url.includes('supabase-js')) {
      return route.fulfill({
        contentType: 'text/javascript',
        body: `(${clientStub})(${JSON.stringify({ session: user, recovery })})`,
      });
    }
    return route.abort();
  });
  await page.goto(`file://${PAGE}${search}`);
  return page;
}

async function openPlay(page, title = 'Hamlet') {
  await page.click(`.production-item:has-text("${title}")`);
  await page.waitForSelector('#editor-screen', { state: 'visible' });
}

async function retype(page, index, text) {
  await page.dblclick(`.line-text[data-line-index="${index}"]`);
  await page.keyboard.type(text);
  await page.keyboard.press('Enter');
}

const select = (page, index) => page.click(`.script-line[data-index="${index}"] .line-number`);
// Not innerText: rows use content-visibility, so one that has just been redrawn
// has no rendered text until the next frame.
const lineText = async (page, index) =>
  (await page.textContent(`.line-text[data-line-index="${index}"]`)).trim();
const waitForToast = (page, text) => page.waitForFunction(
  t => document.getElementById('toast').textContent.includes(t), text);
const waitForSaved = page => page.waitForSelector('#save-indicator.saved');

async function save(page) {
  await page.keyboard.press('Control+s');
  await waitForSaved(page);
}

/// Scenes as the cast sees them: name, notes, first and last line text.
function sceneSummary(server) {
  const lines = server.lines(PLAY);
  return server.scenes(PLAY).map(s => [s.scene_name, s.location, s.description,
    lines[s.start_line_index].line_text, lines[s.end_line_index].line_text]);
}

const tests = [];
const test = (name, run) => tests.push([name, run]);
/// Runs a case against the schema before and after the migration.
const testBoth = (name, run) => {
  test(`${name} [new schema]`, () => run(new Server()));
  test(`${name} [old schema]`, () => run(new Server({ migrated: false })));
};

// ── R7: saving, creating, inviting, joining ────────────

testBoth('saving keeps ids, scenes and shared lines', async server => {
  const scenes = structuredClone(server.scenes(PLAY));
  const lines = structuredClone(server.lines(PLAY));
  const page = await visit(server);
  await openPlay(page);
  await retype(page, 3, 'A better line');
  await save(page);
  assert.deepEqual(server.refused, []);
  assert.deepEqual(server.scenes(PLAY), scenes);
  lines[3].line_text = 'A better line';
  assert.deepEqual(server.lines(PLAY), lines);
  await retype(page, 4, 'And another');
  await save(page);
  assert.equal(server.line(PLAY, 4).line_text, 'And another');
});

test('an edit saves by itself after a pause', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await retype(page, 0, 'Saved without asking');
  await waitForSaved(page);
  assert.equal(server.line(PLAY, 0).line_text, 'Saved without asking');
});

test('a script longer than one page of rows arrives and saves complete', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page, 'Long play');
  assert.equal(await page.locator('.script-line').count(), 1300);
  await retype(page, 0, 'Changed');
  await save(page);
  assert.equal(server.lines(LONG_PLAY).length, 1300);
});

test('a script that arrives incomplete is not opened', async () => {
  const server = new Server();
  server.production(PLAY).script_line_count = 41;
  const page = await visit(server);
  await page.click('.production-item:has-text("Hamlet")');
  await waitForToast(page, 'Only part of this script arrived');
  assert.equal(await page.isVisible('#editor-screen'), false);
});

testBoth('a newer version elsewhere is never overwritten without asking', async server => {
  const first = await visit(server);
  const second = await visit(server);
  await openPlay(first);
  await openPlay(second);
  await retype(second, 1, 'From the other laptop');
  await save(second);

  await retype(first, 0, 'From this laptop');
  await first.keyboard.press('Control+s');
  await first.waitForSelector('#choice-modal.open');
  assert.equal(server.line(PLAY, 1).line_text, 'From the other laptop');
  assert.equal(server.line(PLAY, 0).line_text, 'Line 0 spoken in full');

  // Waiting changes nothing, and autosave does not ask again.
  await first.click('text=Decide later');
  await first.waitForTimeout(5500);
  assert.equal(await first.isVisible('#choice-modal'), false);
  assert.equal(server.line(PLAY, 0).line_text, 'Line 0 spoken in full');

  await first.keyboard.press('Control+s');
  await first.click('text=Use the newer version');
  await waitForToast(first, 'Loaded the newer version');
  assert.equal(await lineText(first, 1), 'From the other laptop');
  await first.click('#btn-undo');
  assert.equal(await lineText(first, 0), 'From this laptop');

  // Undoing is an edit on top of the newer version, so it may be saved.
  await save(first);
  assert.equal(server.line(PLAY, 0).line_text, 'From this laptop');
});

testBoth('"Replace it with mine" saves over the newer version', async server => {
  const first = await visit(server);
  const second = await visit(server);
  await openPlay(first);
  await openPlay(second);
  await retype(second, 1, 'From the other laptop');
  await save(second);
  await retype(first, 0, 'From this laptop');
  await first.keyboard.press('Control+s');
  await first.click('text=Replace it with mine');
  await waitForSaved(first);
  assert.equal(server.line(PLAY, 0).line_text, 'From this laptop');
  assert.equal(server.line(PLAY, 1).line_text, 'Line 1 spoken in full');
});

test('a save whose answer was lost is not reported as a conflict', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await retype(page, 0, 'Arrived all the same');
  const replace = server.replace_script;
  server.replace_script = function (...args) {
    replace.apply(this, args);
    server.replace_script = replace;
    fail('TypeError: Failed to fetch', 'x');
  };
  await page.keyboard.press('Control+s');
  await waitForToast(page, "Couldn't save");
  await page.keyboard.press('Control+s');
  await waitForSaved(page);
  assert.equal(await page.isVisible('#choice-modal'), false);
});

testBoth('removing a recorded line asks first and can be taken back', async server => {
  server.addMember(ACTOR, 'HAMLET', 'Ann Actor');
  server.record(ACTOR, 3);
  const scenes = sceneSummary(server);
  const page = await visit(server);
  await openPlay(page);
  await select(page, 3);
  await page.keyboard.press('Delete');
  await page.keyboard.press('Control+s');
  await page.waitForSelector('#choice-modal.open');
  const question = await page.innerText('#choice-modal');
  assert.match(question, /Line 3 spoken in full \(recorded by Ann Actor\)/);
  assert.equal(question.includes('Remove lines and recordings'), server.migrated);
  assert.equal(server.lines(PLAY).length, 40);

  await page.click('text=Put the lines back');
  await waitForSaved(page);
  assert.deepEqual(server.lines(PLAY).map(l => l.id), Array.from({ length: 40 }, (_, i) => lineId(PLAY, i)));
  assert.deepEqual(sceneSummary(server), scenes);
  assert.equal(server.recordings.length, 1);
});

test('a recorded line can be removed together with its recording', async () => {
  const server = new Server();
  server.record(ACTOR, 3);
  server.record(ACTOR, 4);
  const page = await visit(server);
  await openPlay(page);
  await select(page, 3);
  await page.keyboard.press('Delete');
  await page.keyboard.press('Control+s');
  await page.click('text=Remove lines and recordings');
  await waitForSaved(page);
  await page.waitForFunction(() => document.getElementById('stat-recorded').textContent === '1');
  assert.equal(server.lines(PLAY).length, 39);
  assert.deepEqual(server.recordings.map(r => r.line_id), [lineId(PLAY, 4)]);
  assert.equal(server.files.size, 1);
});

test('creating a production opens it for import, and the import can be saved', async () => {
  const server = new Server();
  const page = await visit(server);
  await page.fill('#new-production-title', 'Our Town');
  await page.click('#btn-create-production');
  await page.waitForSelector('#import-screen', { state: 'visible' });
  const created = server.productions.find(p => p.title === 'Our Town');
  assert.match(created.join_code, /^[A-HJ-NP-Z2-9]{6}$/);
  await page.click('#btn-load-sample');
  await save(page);
  assert.equal(server.lines(created.id).length, 19);
  assert.deepEqual(server.scenes(created.id).map(s => s.scene_name), ['ACT I, Scene 1', 'ACT II, SCENE 1']);
});

test('importing a file without dialogue leaves the script alone', async () => {
  const page = await visit(new Server());
  await openPlay(page);
  await page.click('#btn-import-new');
  await page.setInputFiles('#file-input', { name: 'notes.txt', mimeType: 'text/plain', buffer: Buffer.from('shopping list') });
  await waitForToast(page, 'No dialogue found');
  await page.click('#btn-back-to-script');
  assert.equal(await page.locator('.script-line').count(), 40);
});

test('inviting and removing a cast member', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await page.click('[data-nav=cast]');
  await page.click('#btn-add-invitation');
  await page.fill('#invite-char-name', 'hamlet');
  await page.click('#btn-invite-confirm');
  await page.waitForSelector('.cast-member-item');
  assert.equal(server.cast_members[0].character_name, 'HAMLET');
  await page.click('[data-remove-member]');
  await waitForToast(page, 'Removed');
  assert.equal(server.cast_members.length, 0);
});

test('joining with a code shows only free parts, and the script is read-only', async () => {
  const server = new Server();
  server.addMember({ id: randomUUID() }, 'OPHELIA', 'Taken');
  server.addMember(null, 'HAMLET', null);
  const page = await visit(server, { user: ACTOR });
  await page.fill('#join-code-input', 'abc234');
  await page.click('#btn-join-production');
  await page.waitForSelector('#join-screen', { state: 'visible' });
  assert.deepEqual(await page.locator('.join-char-item .char-name').allInnerTexts(), ['HAMLET']);
  await page.click('.join-char-item');
  await page.click('#btn-join-confirm');
  await page.waitForSelector('#editor-screen', { state: 'visible' });
  assert.equal(server.cast_members[1].user_id, ACTOR.id);

  assert.equal(await page.isVisible('#btn-save-cloud'), false);
  await page.dblclick('.line-text[data-line-index="0"]');
  assert.equal(await page.evaluate(() => isDirty || inlineEditingIndex >= 0), false);
  assert.match(await page.innerText('#toast'), /Only the director/);
});

test('joining without a part sends the name', async () => {
  const server = new Server();
  const page = await visit(server, { user: ACTOR });
  await page.fill('#join-code-input', 'ABC234');
  await page.click('#btn-join-production');
  await page.fill('#join-name', 'Ann Actor');
  await page.click('#btn-join-no-char');
  await page.waitForSelector('#editor-screen', { state: 'visible' });
  assert.equal(server.cast_members[0].display_name, 'Ann Actor');
});

// ── R7: recordings ─────────────────────────────────────

test('only your own recording can be deleted, and its file goes too', async () => {
  const server = new Server();
  server.addMember(ACTOR, 'HAMLET', 'Ann Actor');
  server.record(ACTOR, 3);
  server.record(DIRECTOR, 3);
  const page = await visit(server);
  await openPlay(page);
  await page.click('[data-nav=recordings]');
  await page.waitForFunction(() => document.getElementById('recordings-list-pane').innerText.includes('Ann Actor'));
  assert.equal(await page.locator('.fp-rec-item').count(), 2);
  assert.equal(await page.locator('[data-rec-delete]').count(), 1);
  await page.hover('.fp-rec-item:has([data-rec-delete])');
  await page.click('[data-rec-delete]');
  await waitForToast(page, 'Recording deleted');
  await page.waitForTimeout(200);
  assert.deepEqual(server.recordings.map(r => r.user_id), [ACTOR.id]);
  assert.deepEqual([...server.files].map(f => f.split('/')[1]), [ACTOR.id]);
  assert.deepEqual(server.cleanup, []);
});

test('a recording that could not be deleted is not reported as deleted', async () => {
  const server = new Server();
  server.record(DIRECTOR, 3);
  const page = await visit(server);
  await openPlay(page);
  await page.click('[data-nav=recordings]');
  server.recordings[0].audio_url += '-newer-take'; // recorded again on a phone meanwhile
  await page.hover('.fp-rec-item');
  await page.click('[data-rec-delete]');
  await waitForToast(page, 'has changed');
  server.offline = true;
  await page.hover('.fp-rec-item');
  await page.click('[data-rec-delete]');
  await waitForToast(page, "Couldn't delete the recording");
  assert.equal(await page.locator('.fp-rec-item').count(), 1);
  assert.equal(server.recordings.length, 1);
});

test('playing uses a signed address, as the files are private', async () => {
  const server = new Server();
  server.record(ACTOR, 3);
  const page = await visit(server);
  await openPlay(page);
  await page.click('.play-recording-btn');
  await page.waitForFunction(() => window.__played);
  assert.equal(await page.evaluate(() => window.__played), `https://signed.example/${[...server.files][0]}`);
});

// ── Scenes ─────────────────────────────────────────────

const RAMPARTS = ['ACT I, The ramparts', 'Elsinore', 'Cold night'];
const SECOND = ['ACT I, SCENE 2', 'SCENE 2', ''];
const THIRD = ['ACT II, SCENE 3', 'SCENE 3', 'Two chairs'];
const spoken = i => `Line ${i} spoken in full`;

test('inserting and removing lines moves the scenes along', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await select(page, 11); // last line of the first scene
  await page.click('#btn-add-line');
  await page.fill('#edit-text', 'Inserted');
  await page.click('#btn-edit-save');
  await select(page, 2);
  await page.keyboard.press('Delete');
  await select(page, 25); // line 25, the first of the third scene
  await page.keyboard.press('Delete');
  await save(page);
  assert.deepEqual(sceneSummary(server), [
    [...RAMPARTS, spoken(0), 'Inserted'], [...SECOND, spoken(12), spoken(24)], [...THIRD, spoken(26), spoken(39)],
  ]);
  assert.equal(server.lines(PLAY)[11].scene, 'SCENE 2'); // tag of the line above it
});

test('a line moved over a boundary changes scene, and undo restores it', async () => {
  const server = new Server();
  const before = sceneSummary(server);
  const page = await visit(server);
  await openPlay(page);
  await select(page, 12);
  await page.keyboard.press('Alt+ArrowUp');
  await save(page);
  assert.deepEqual(sceneSummary(server), [
    [...RAMPARTS, spoken(0), spoken(11)], [...SECOND, spoken(13), spoken(24)], [...THIRD, spoken(25), spoken(39)],
  ]);
  await page.click('#btn-undo');
  await save(page);
  assert.deepEqual(sceneSummary(server), before);
});

test('renaming, splitting and merging scenes', async () => {
  const server = new Server();
  const page = await visit(server, { answer: message => message.startsWith('New scene name') ? 'SCENE 2B' : true });
  await openPlay(page);
  await select(page, 20);
  await page.click('[data-nav=scenes]');
  await page.click('.scene-item >> nth=0');
  await page.click('#btn-rename-scene');
  await page.fill('#scene-rename-input', 'The walls');
  await page.click('#btn-scene-rename-confirm');
  await page.click('#btn-split-scene');
  await save(page);
  assert.deepEqual(sceneSummary(server), [
    ['ACT I, The walls', 'Elsinore', 'Cold night', spoken(0), spoken(11)],
    [...SECOND, spoken(12), spoken(19)],
    ['ACT I, SCENE 2B', 'SCENE 2B', '', spoken(20), spoken(24)],
    [...THIRD, spoken(25), spoken(39)],
  ]);
  await page.click('.scene-item >> nth=1');
  await page.click('#btn-merge-scenes');
  await save(page);
  assert.deepEqual(sceneSummary(server).map(s => s[0]), ['ACT I, The walls', 'ACT I, SCENE 2', 'ACT II, SCENE 3']);
  assert.equal(server.line(PLAY, 24).scene, 'SCENE 2');
});

test('setting act and scene on lines makes or joins a scene', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  const setTags = async (from, to, act, scene) => {
    await page.click('[data-nav=script]');
    await page.keyboard.press('Escape');
    await select(page, from);
    await page.click(`.script-line[data-index="${to}"] .line-number`, { modifiers: ['Shift'] });
    await page.click('[data-nav=scenes]');
    await page.click('#btn-set-act-scene');
    await page.fill('#set-act-input', act);
    await page.fill('#set-scene-input', scene);
    await page.click('#btn-set-act-scene-confirm');
  };
  await setTags(37, 39, 'ACT II', 'SCENE 4');
  await setTags(23, 24, 'ACT II', 'SCENE 3');
  await save(page);
  assert.deepEqual(sceneSummary(server), [
    [...RAMPARTS, spoken(0), spoken(11)], [...SECOND, spoken(12), spoken(22)], [...THIRD, spoken(23), spoken(36)],
    ['ACT II, SCENE 4', 'SCENE 4', '', spoken(37), spoken(39)],
  ]);
});

test('renaming a character also changes the lines they share', async () => {
  const server = new Server();
  const page = await visit(server, { answer: m => m.startsWith('Rename "') ? 'Hamnet' : m.startsWith('Character to') ? 'HAMLET' : true });
  await openPlay(page);
  await page.click('#btn-rename-char');
  await save(page);
  assert.equal(server.line(PLAY, 5).character, 'HAMNET, OPHELIA');
  assert.deepEqual(server.line(PLAY, 5).multi_characters, ['HAMNET', 'OPHELIA']);
  assert.equal(server.scenes(PLAY)[0].characters, 'HAMNET,OPHELIA,POLONIUS');
});

// ── U3: leaving with unsaved edits ─────────────────────

testBoth('switching production saves the edit to the right one', async server => {
  const page = await visit(server);
  await openPlay(page);
  const other = structuredClone(server.lines(OTHER_PLAY));
  await retype(page, 0, 'Edited by the director');
  server.delay = 150;
  await page.click('#btn-switch-production-editor');
  await openPlay(page, 'Macbeth');
  await page.waitForTimeout(6000); // longer than the autosave pause
  assert.equal(server.line(PLAY, 0).line_text, 'Edited by the director');
  assert.deepEqual(server.lines(OTHER_PLAY), other);
  assert.deepEqual(server.writes, ['replace_script Hamlet']);
});

test('text still being typed is saved when leaving', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await page.dblclick('.line-text[data-line-index="0"]');
  await page.keyboard.type('Half a sentence');
  await page.click('#btn-signout-editor');
  await page.waitForSelector('#auth-screen', { state: 'visible' });
  assert.equal(server.line(PLAY, 0).line_text, 'Half a sentence');
});

test('when saving fails, leaving asks and staying keeps the edit', async () => {
  const server = new Server();
  const page = await visit(server, { answer: () => false });
  await openPlay(page);
  await retype(page, 0, 'Written on a train');
  server.offline = true;
  await page.click('#btn-switch-production-editor');
  await page.waitForFunction(() => !document.getElementById('busy').classList.contains('open'));
  assert.deepEqual(page.dialogs, ["Your last changes aren't saved. Leave without them?"]);
  assert.equal(await lineText(page, 0), 'Written on a train');
  assert.match(await page.innerText('#toast'), /Couldn't save.*Check your internet connection/);
  server.offline = false;
  await save(page);
  assert.equal(server.line(PLAY, 0).line_text, 'Written on a train');
});

test('an edit made during a save is saved as well', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await retype(page, 0, 'First');
  server.delay = 800;
  await page.keyboard.press('Control+s');
  await retype(page, 1, 'Second');
  await page.waitForTimeout(1200);
  assert.equal(await page.evaluate(() => isDirty), true);
  server.delay = 0;
  await waitForSaved(page);
  assert.equal(server.line(PLAY, 1).line_text, 'Second');
});

// ── U5: a new password ─────────────────────────────────

const RESET = '?reset-password=1';

test('"Forgot password?" sends a link to the reset page', async () => {
  const server = new Server();
  const page = await visit(server, { user: null });
  await page.fill('#auth-email', 'someone@example.com');
  await page.click('#btn-forgot-password');
  await page.waitForSelector('#auth-error.notice');
  assert.equal(await page.innerText('#auth-error'), "If that email has an account, we've sent a reset link.");
  assert.deepEqual(server.emails, [['resetPasswordForEmail', 'someone@example.com', 'https://castcircle-app.web.app/?reset-password=1']]);
  // A PKCE link could only be used by the browser or app that asked for it.
  assert.equal((await page.evaluate(() => window.__clientOptions)).auth.flowType, 'implicit');
});

test('the emailed link leads to a form that sets the password', async () => {
  const page = await visit(new Server(), { user: null, recovery: ACTOR, search: RESET });
  await page.waitForSelector('#reset-form', { state: 'visible' });
  await page.fill('#reset-password', 'too short');
  await page.click('#reset-submit');
  assert.match(await page.innerText('#reset-error'), /at least 12 characters/);
  assert.equal(page.state.password, undefined);
  await page.click('[data-toggle-password=reset-password]');
  assert.equal(await page.getAttribute('#reset-password', 'type'), 'text');
  await page.fill('#reset-password', 'a new long password');
  await page.click('#reset-submit');
  await page.waitForSelector('#reset-done', { state: 'visible' });
  assert.equal(page.state.password, 'a new long password');
  await page.click('#btn-reset-continue');
  await page.waitForSelector('#production-screen', { state: 'visible' });
  assert.equal(new URL(page.url()).search, '');
});

test('an expired link offers a new one and cannot change the password of who is signed in', async () => {
  const server = new Server();
  for (const search of [`${RESET}#error=access_denied&error_code=otp_expired`, `${RESET}&code=abc`]) {
    const page = await visit(server, { user: DIRECTOR, search });
    await page.waitForSelector('#reset-expired', { state: 'visible' });
    assert.equal(await page.isVisible('#reset-form'), false);
    await page.fill('#reset-email', 'someone@example.com');
    await page.click('text=Send a new link');
    await page.waitForFunction(() => document.getElementById('reset-email-status').textContent.includes("we've sent"));
  }
  assert.equal(server.emails.length, 2);
});

// ── U21–U23, F16 ───────────────────────────────────────

test('on a phone everything is within reach', async () => {
  const page = await visit(new Server(), { width: 390, height: 844 });
  await openPlay(page);
  const inView = async selector => {
    const box = await page.locator(selector).boundingBox();
    assert.ok(box && box.x >= 0 && box.x + box.width <= 390, `${selector} is off-screen`);
    assert.ok(box.height >= 44, `${selector} is ${box.height}px high`);
  };
  await inView('#btn-save-cloud');
  await page.click('#editor-screen .topbar-more');
  for (const id of ['btn-import-new', 'btn-export-md', 'btn-switch-production-editor', 'btn-signout-editor']) await inView(`#${id}`);
  await page.keyboard.press('Escape');
  await page.click('#btn-toggle-sidebar');
  await page.waitForTimeout(400);
  await inView('#btn-rename-char');
  await page.click('.char-item >> nth=0');
  await page.waitForTimeout(400);
  assert.equal(await page.locator('#editor-sidebar.collapsed').count(), 1);
  await page.click('#editor-screen .topbar-more');
  await page.click('#btn-switch-production-editor');
  await page.waitForSelector('#production-screen', { state: 'visible' });
});

test('the keyboard reaches everything and moves lines', async () => {
  const page = await visit(new Server());
  await openPlay(page);
  await select(page, 3);
  await page.keyboard.press('Alt+ArrowDown');
  assert.deepEqual(await page.evaluate(() => [...selectedIndices]), [4]);
  assert.equal(await lineText(page, 4), spoken(3));
  await page.keyboard.press('ArrowDown');
  assert.equal(await page.evaluate(() => document.activeElement.dataset.index), '5');
  await page.keyboard.press('Enter');
  await page.keyboard.type('Typed');
  await page.keyboard.press('Enter');
  assert.equal(await lineText(page, 5), 'Typed');

  const reached = new Set();
  await page.evaluate(() => document.activeElement.blur());
  for (let i = 0; i < 60; i++) {
    await page.keyboard.press('Tab');
    reached.add(await page.evaluate(() => document.activeElement.id || document.activeElement.className.split(' ')[0]));
  }
  for (const id of ['btn-save-cloud', 'btn-signout-editor', 'search-box', 'btn-undo', 'char-item', 'btn-show-all', 'script-line']) {
    assert.ok(reached.has(id), `Tab never reaches ${id}: ${[...reached]}`);
  }
  await page.focus('#btn-export-txt');
  await page.keyboard.press('Shift+Tab');
  assert.equal(await page.evaluate(() => document.activeElement.id), 'btn-export-md');
});

test('signing up says to check the email', async () => {
  const server = new Server();
  const page = await visit(server, { user: null });
  await page.focus('#auth-toggle-link');
  await page.keyboard.press('Enter');
  await page.fill('#auth-email', 'new@example.com');
  await page.fill('#auth-password', 'a long password');
  await page.click('#auth-submit');
  await page.waitForSelector('#auth-confirm', { state: 'visible' });
  assert.match(await page.innerText('#auth-confirm'), /Check your email.*new@example\.com/);
  await page.click('#btn-resend-confirm');
  await page.waitForFunction(() => document.getElementById('confirm-status').textContent === 'Sent again.');
  assert.deepEqual(server.emails, [['resend', 'new@example.com']]);
});

test('selecting a line does not rebuild the script', async () => {
  const page = await visit(new Server());
  await openPlay(page, 'Long play');
  await page.evaluate(() => { document.querySelector('.script-line').dataset.kept = '1'; });
  await select(page, 2);
  await page.keyboard.press('ArrowDown');
  assert.equal(await page.locator('[data-kept]').count(), 1);
  assert.equal(await page.locator('.script-line.selected').getAttribute('data-index'), '3');
  // The color lookup used to count every line again for every line.
  assert.equal(await page.evaluate(() => {
    let calls = 0;
    const original = getCharacters;
    getCharacters = () => { calls++; return original(); };
    render();
    getCharacters = original;
    return calls;
  }), 1);
});

// ── Run ────────────────────────────────────────────────

(async () => {
  const wanted = process.argv[2] || '';
  browser = await chromium.launch();
  let failed = 0;
  for (const [name, run] of tests.filter(([n]) => n.includes(wanted))) {
    try {
      await run();
      for (const context of open) for (const page of context.pages()) if (page.crash) throw page.crash;
      console.log(`  ok    ${name}`);
    } catch (error) {
      failed++;
      console.log(`  FAIL  ${name}\n${String(error?.stack || error).replace(/^/gm, '        ')}`);
    }
    while (open.length) await open.pop().close();
  }
  await browser.close();
  if (failed) {
    console.log(`✗ ${failed} web editor test(s) failed`);
    process.exit(1);
  }
  console.log('✓ all web editor tests passed');
})();
