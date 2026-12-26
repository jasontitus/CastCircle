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
const fs = require('node:fs');
const path = require('node:path');
const { createHash, randomUUID } = require('node:crypto');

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
const SITE = 'https://castcircle-app.web.app/';
// Every case runs with the headers the page is hosted with, so a rule that
// stops something the page needs shows up here.
const HEADERS = Object.fromEntries((JSON.parse(fs.readFileSync(path.resolve(__dirname, '../../firebase.json'), 'utf8'))
  .hosting.headers ?? []).flatMap(rule => rule.headers).map(h => [h.key.toLowerCase(), h.value]));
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
  remove_cast_member: ['p_production_id', 'p_member_id'], // only when migrated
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
    this.sessions = [];   // one per open page, as { user }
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
      display_name: name, contact_info: null, role: 'actor', created_at: String(this.cast_members.length).padStart(4, '0'),
    });
    return this.cast_members.at(-1);
  }
  isMember(production, user) {
    return this.production(production)?.organizer_id === user?.id ||
      this.cast_members.some(m => m.production_id === production && m.user_id === user?.id);
  }

  query({ table, op, filters, order, range, single, returning, rows: values }, user) {
    const matches = row => filters.every(([kind, column, value]) =>
      kind === 'in' ? value.includes(row[column]) : row[column] === value);
    if (op !== 'select') {
      // The policies: no direct writes to scripts, productions or recordings.
      const allowed = ['delete', 'update'].includes(op) && table === 'cast_members';
      if (!allowed) {
        this.refused.push(`${op} ${table}`);
        if (op === 'delete') return []; // a delete the policies filter out is silent
        fail(`new row violates row-level security policy for table "${table}"`, '42501');
      }
      const gone = this.cast_members.filter(m => matches(m) &&
        (this.production(m.production_id).organizer_id === user?.id || m.user_id === user?.id));
      if (op === 'update') {
        for (const member of gone) {
          Object.assign(member, values);
          // One person has one row per part; two that become the same are folded.
          this.cast_members = this.cast_members.filter(m => m === member || !member.user_id ||
            m.user_id !== member.user_id || m.production_id !== member.production_id || m.character_name !== member.character_name);
        }
        if (gone.length) this.writes.push('update cast_members');
        return returning ? gone : null;
      }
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
    const missing = name === 'remove_cast_member' && !this.migrated;
    if (missing || !signature.length || Object.keys(args).some(a => !known.includes(a)) ||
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
    const taken = [[lines, this.script_lines], [scenes, this.script_scenes]].flatMap(([sent, stored]) =>
      sent.map(row => row.id).filter(sentId => stored.some(row => row.id === sentId && row.production_id !== id)));
    if (taken.length) {
      fail('Script payload contains ids owned by another production',
        ...(this.migrated ? ['CC004', JSON.stringify(taken)] : []));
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
    const sent = this.cast_members.find(m => m.id === args.p_id); // an answer got lost
    if (sent) return sent;
    const row = Object.assign(this.addMember(null, args.p_character_name, args.p_display_name), args.p_id && { id: args.p_id }, { contact_info: args.p_contact_info });
    this.writes.push('create_cast_invitation');
    return row;
  }

  remove_cast_member({ p_production_id, p_member_id }, user) {
    const production = this.production(p_production_id);
    if (production?.organizer_id !== user.id) fail('Only the production organizer may remove cast members');
    const member = this.cast_members.find(m => m.id === p_member_id && m.production_id === p_production_id);
    this.cast_members = this.cast_members.filter(m => m !== member);
    if (member?.user_id && !this.cast_members.some(m => m.production_id === p_production_id && m.user_id === member.user_id)) {
      production.join_code = 'NEW567';
      this.writes.push('remove_cast_member');
    }
    if (this.loseReply) { this.loseReply = false; fail('Failed to fetch', ''); }
    return { removed: !!member, join_code: production.join_code };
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
    if (op === 'signUp') {
      // An address that has an account looks the same, except for this list.
      const known = [DIRECTOR, ACTOR].some(u => u.email === args.email);
      return { user: { id: randomUUID(), email: args.email, identities: known ? [] : [{}] }, session: null };
    }
    if (op === 'getSession') return { session: state.user ? { user: state.user } : null };
    if (op === 'signInWithPassword') {
      const user = [DIRECTOR, ACTOR].find(u => u.email === args.email && args.password === 'correct horse battery');
      if (args.email === 'unconfirmed@example.com') fail('Email not confirmed', 'email_not_confirmed');
      if (!user) fail('Invalid login credentials', 'invalid_credentials');
      state.user = user;
      return { user, session: { user } };
    }
    if (op === 'signOut') {
      const { scope = 'global' } = args ?? {}; // the default of supabase-js
      const ended = scope === 'local' ? [state] : this.sessions.filter(s => s.user?.id === state.user?.id);
      ended.forEach(s => { s.user = null; });
      return null;
    }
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
    // supabase-js reads the session from the browser, without the network.
    if (this.offline && request.op !== 'getSession') return { data: null, error: { message: 'TypeError: Failed to fetch' } };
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
function clientStub({ recovery }) {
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
  let listener = () => {};
  const announce = (event, user) => listener(event, user ? { user } : null);
  // What supabase-js does when another tab of the same browser signs in or out.
  window.__fromOtherTab = announce;
  window.Audio = class extends EventTarget {
    constructor(url) { super(); window.__audio = this; window.__played = url; this.currentTime = 0; this.duration = 2; }
    play() { return Promise.resolve(); }
    pause() {}
  };
  window.supabase = {
    createClient: (_url, _key, options) => {
      window.__clientOptions = options;
      window.__addressRead = location.href;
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
          getSession: () => auth('getSession'),
          signUp: args => auth('signUp', args),
          signInWithPassword: async args => {
            const result = await auth('signInWithPassword', args);
            if (result.data) announce('SIGNED_IN', result.data.user);
            return result;
          },
          updateUser: args => auth('updateUser', args),
          signOut: async args => {
            const result = await auth('signOut', args);
            announce('SIGNED_OUT', null);
            return result;
          },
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
async function visit(server, { user = DIRECTOR, search = '', offline = false, width = 1280, height = 800, recovery = null, answer = () => true, storage = {} } = {}) {
  const context = await browser.newContext({ viewport: { width, height }, hasTouch: width < 768 });
  await context.addInitScript(items => {
    for (const [key, value] of Object.entries(items)) localStorage.setItem(key, value);
  }, storage);
  open.push(context);
  const page = await context.newPage();
  page.setDefaultTimeout(15000);
  const state = { user: recovery || user };
  page.state = state;
  server.sessions.push(state);
  page.dialogs = [];
  page.on('dialog', dialog => {
    page.dialogs.push(dialog.message());
    const reply = answer(dialog.message());
    return reply === false ? dialog.dismiss() : dialog.accept(typeof reply === 'string' ? reply : undefined);
  });
  page.on('pageerror', error => { page.crash = error; });
  await page.exposeFunction('__backend', request => server.handle(request, state));
  // page.route does not see sockets, and nothing may reach the real server.
  await context.routeWebSocket(/.*/, socket => socket.close());
  const library = `(${clientStub})(${JSON.stringify({ recovery })})`;
  await page.route('**/*', route => {
    const url = route.request().url();
    if (url.startsWith(SITE)) {
      return route.fulfill({
        contentType: 'text/html; charset=utf-8',
        headers: HEADERS,
        // The stand-in for supabase-js has a hash of its own.
        body: fs.readFileSync(PAGE, 'utf8').replace(/integrity="[^"]*"/, `integrity="${sha384(library)}"`),
      });
    }
    if (url.includes('supabase-js') && !offline) {
      return route.fulfill({ contentType: 'text/javascript', headers: { 'access-control-allow-origin': '*' }, body: library });
    }
    return route.abort();
  });
  await page.goto(SITE + search);
  return page;
}

const sha384 = text => `sha384-${createHash('sha384').update(text).digest('base64')}`;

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

/// Waits for something on the server's side; the assertion after it tells what is wrong.
async function until(condition) {
  for (let i = 0; i < 200 && !condition(); i++) await new Promise(r => setTimeout(r, 50));
}

/// Saves, and waits for the cast, which follows the script.
async function saveWithCast(page) {
  await save(page);
  await page.waitForFunction(() => !saveInFlight && !castIsBehind());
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

  // Saving that takes the other work out again, so it asks once more.
  await first.keyboard.press('Control+s');
  await first.waitForSelector('#choice-modal.open');
  assert.equal(server.line(PLAY, 1).line_text, 'From the other laptop');
  await first.click('text=Replace it with mine');
  await waitForSaved(first);
  assert.equal(server.line(PLAY, 0).line_text, 'From this laptop');
  assert.equal(server.line(PLAY, 1).line_text, spoken(1));
  await retype(first, 2, 'No further question');
  await save(first);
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

testBoth('after "Replace it with mine" a recorded line only the newer version had can be put back', async server => {
  const first = await visit(server);
  const second = await visit(server);
  await openPlay(first);
  await openPlay(second);
  await select(second, 12);
  await second.click('#btn-add-line');
  await second.fill('#edit-text', 'Written on the other laptop');
  await second.click('#btn-edit-save');
  await save(second);
  const added = server.line(PLAY, 13);
  assert.equal(added.line_text, 'Written on the other laptop');
  server.record(ACTOR, 13);
  server.recordings[0].line_id = added.id;

  await retype(first, 0, 'From this laptop');
  await first.keyboard.press('Control+s');
  await first.click('text=Replace it with mine');
  await first.waitForSelector('text=A line you removed has recordings');
  assert.match(await first.textContent('#choice-items'), /Written on the other laptop/);
  await first.click('text=Put the lines back');
  await waitForSaved(first);
  assert.equal(await first.isVisible('#choice-modal'), false);
  const ids = server.lines(PLAY).map(l => l.id);
  assert.equal(ids.length, 41);
  assert.equal(ids[13], added.id);
  assert.equal(server.line(PLAY, 0).line_text, 'From this laptop');
  assert.equal(await first.evaluate(() => isDirty), false);

  // Undo takes the line out again as an ordinary unsaved edit; redo returns it.
  await first.click('#btn-undo');
  assert.equal(await first.locator('.script-line').count(), 40);
  assert.equal(await lineText(first, 0), 'From this laptop');
  assert.equal(await first.locator('#save-indicator.saved').count(), 0);
  await first.click('#btn-redo');
  await save(first);
  assert.deepEqual(server.lines(PLAY).map(l => l.id), ids);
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
  assert.equal(server.lines(created.id).length, 21);
  assert.ok(server.lines(created.id).every(l => !['MR', 'MRS'].includes(l.character)));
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

/// Lines as a text file, the way the editor exports them.
const asText = lines => lines.map(l => `${l.character}. ${l.line_text}`).join('\n\n');

async function importText(page, text) {
  await page.click('#btn-import-new');
  await page.setInputFiles('#file-input', { name: 'script.txt', mimeType: 'text/plain', buffer: Buffer.from(text) });
  await page.waitForSelector('#editor-screen', { state: 'visible' });
}

testBoth('importing the script again keeps the recordings', async server => {
  for (const i of [8, 11, 14]) server.line(PLAY, i).line_text = 'Yes.';
  for (const i of [3, 5, 11, 20]) server.record(ACTOR, i);
  const before = structuredClone(server.lines(PLAY));
  const page = await visit(server);
  await openPlay(page);

  // The first "Yes." is cut, line 3 has other punctuation, 20 a corrected
  // word, and one line is new.
  const after = before.filter((_, i) => i !== 8);
  after[3] = { ...after[3], line_text: 'Line 3, spoken in FULL!' };
  after[19] = { ...after[19], line_text: 'Line 20 spoken in fill' };
  after.splice(30, 0, { character: 'OPHELIA', line_text: 'Completely new words' });
  await importText(page, asText(after));
  await save(page);
  assert.equal(await page.isVisible('#choice-modal'), false);
  const saved = server.lines(PLAY);
  const newId = saved[30].id;
  assert.deepEqual(saved.map(l => l.id), after.map((l, i) => i === 30 ? newId : l.id));
  assert.equal(before.some(l => l.id === newId), false);
  assert.equal(saved[3].line_text, 'Line 3, spoken in FULL!');
  assert.deepEqual(saved[5].multi_characters, ['HAMLET', 'OPHELIA']);
  assert.equal(server.recordings.length, 4);
});

test('importing the wrong file first does not lose the recorded lines', async () => {
  const server = new Server();
  server.record(ACTOR, 3);
  const page = await visit(server);
  await openPlay(page);
  await importText(page, 'HAMLET. Another play altogether.\n\nHAMLET. Line 3 spoken in full');
  await importText(page, asText(server.lines(PLAY)));
  await save(page);
  assert.deepEqual(server.lines(PLAY).map(l => l.id), Array.from({ length: 40 }, (_, i) => lineId(PLAY, i)));
});

test('importing a script without a recorded line asks about that line only', async () => {
  const server = new Server();
  server.record(ACTOR, 3);
  server.record(ACTOR, 4);
  const page = await visit(server);
  await openPlay(page);
  await importText(page, asText(server.lines(PLAY).filter((_, i) => i !== 3)));
  await page.keyboard.press('Control+s');
  await page.waitForSelector('text=A line you removed has recordings');
  assert.equal(await page.locator('#choice-items li').count(), 1);
  await page.click('text=Remove lines and recordings');
  await waitForSaved(page);
  assert.deepEqual(server.recordings.map(r => r.line_id), [lineId(PLAY, 4)]);
});

// The same cases as test/script_line_matching_test.dart, for the app.
test('imported lines are matched the way the app does it', async () => {
  const page = await visit(new Server());
  const ids = (before, after) => page.evaluate(([b, a]) => {
    const script = (prefix, lines) => lines.map(([character, text], i) => ({ id: prefix + i, character, text, lineType: 'dialogue' }));
    const imported = script('n', a);
    const idFor = matchLineIds(script('o', b), imported);
    return imported.map(l => idFor.get(l.id) ?? l.id);
  }, [before, after]);
  const same = [['A', 'One'], ['B', 'Two'], ['A', 'Three']];
  assert.deepEqual(await ids(same, same), ['o0', 'o1', 'o2']);
  assert.deepEqual(await ids([['A', 'To be, or not to be']], [['A', 'To  be or NOT to be!']]), ['o0']);
  assert.deepEqual(await ids([['A', 'Yes.']], [['B', 'Yes.']]), ['n0']);
  const yes = [['A', 'Yes.'], ['B', 'Are you sure?'], ['A', 'Yes.'], ['B', 'Really?'], ['A', 'Yes.']];
  assert.deepEqual(await ids(yes, yes.slice(2)), ['o2', 'o3', 'o4']);
  assert.deepEqual(await ids(yes, [['B', 'Hello'], ...yes]), ['n0', 'o0', 'o1', 'o2', 'o3', 'o4']);
  assert.deepEqual((await ids([['A', 'Yes.']], [['A', 'Yes.'], ['A', 'Yes.']])).sort(), ['n1', 'o0']);
  const moved = [['A', 'First speech here'], ['B', 'Second speech here'], ['A', 'Third speech here']];
  assert.deepEqual(await ids(moved, [moved[2], moved[0], moved[1]]), ['o2', 'o0', 'o1']);
  const typo = text => [['A', 'Start'], ['B', text], ['A', 'End']];
  assert.deepEqual(await ids(typo('The quick brwn fox jumps over it'), typo('The quick brown fox jumps over it')), ['o0', 'o1', 'o2']);
  assert.deepEqual(await ids(typo('The quick brwn fox jumps over it'), typo('Something else entirely')), ['o0', 'n1', 'o2']);
  // Names that changed
  assert.deepEqual(await ids(
    [['MANDERS', 'Well?'], ['MRS', 'Alving. Yes.'], ['MANDERS', 'And then?'], ['MRS', 'Alving (coldly). I left him.'], ['MRS', 'Alving. Yes.']],
    [['MANDERS', 'Well?'], ['MRS. ALVING', 'Yes.'], ['MANDERS', 'And then?'], ['MRS. ALVING', 'I left him.'], ['MRS. ALVING', 'Yes.']],
  ), ['o0', 'o1', 'o2', 'o3', 'o4']);
  assert.deepEqual(await ids(
    [['HAMLET', 'Who is there?'], ['SOLDIER', 'Ay, my lord.'], ['SOLDIER', 'It is the ghost.'], ['HAMLET', 'Where?'], ['SOLDIER', 'Ay, my lord.']],
    [['HAMLET', 'Who is there?'], ['SOLDIER 1', 'Ay, my lord.'], ['SOLDIER 2', 'It is the ghost.'], ['HAMLET', 'Where?'], ['SOLDIER 1', 'Ay, my lord.']],
  ), ['o0', 'o1', 'o2', 'o3', 'o4']);
  const hat = [['NINA', 'Are you coming?'], ['SORIN', 'I left my hat behind.'], ['NINA', 'Hurry then.'], ['SORIN', 'Coming.']];
  assert.deepEqual(await ids(hat, [hat[0], ['NINA', hat[1][1]], hat[2], hat[3]]), ['o0', 'n1', 'o2', 'o3']);
  assert.deepEqual(await ids(hat, [hat[0], ['LADY SORIN', hat[1][1]], hat[2], hat[3]]), ['o0', 'n1', 'o2', 'o3']);
  assert.deepEqual(await ids([['HAMLET', 'Who?'], ['SOLDIER', 'I.'], ['HAMLET', 'Come.']],
    [['HAMLET', 'Who?'], ['SOLDIER 1', 'I.'], ['SOLDIER 2', 'I.'], ['HAMLET', 'Come.']]), ['o0', 'n1', 'n2', 'o2']);
  assert.deepEqual(await ids([['HAMLET', 'Words, words.'], ['OPHELIA', 'Yes.']],
    [['NORA', 'The tree, Helene.'], ['HELENE', 'Yes.']]), ['n0', 'n1']);
  assert.deepEqual(await ids([['REGINA', 'Go. Engstrand (nearer). Not yet.'], ['MANDERS', 'Ah!']],
    [['REGINA', 'Go.'], ['ENGSTRAND', 'Not yet.'], ['MANDERS', 'Ah!']]), ['n0', 'n1', 'o1']);
  const long = Array.from({ length: 4000 }, (_, i) => [`C${i % 9}`, i % 5 === 0 ? 'Yes.' : `Line ${i}`]);
  const started = Date.now();
  assert.ok((await ids(long, [...long.slice(0, 1000), ...long.slice(1010)])).every(id => id.startsWith('o')));
  assert.ok(Date.now() - started < 5000);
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

testBoth('removing somebody who has joined changes the join code', async server => {
  const page = await visit(server);
  server.addMember(ACTOR, 'HAMLET', 'Ann');
  server.addMember(ACTOR, 'OPHELIA', 'Ann');
  await openPlay(page);
  await page.click('[data-nav=cast]');
  await page.waitForSelector('.cast-member-item');
  // One of two parts: she stays, and so does the code.
  await page.click('[data-remove-member]');
  await waitForToast(page, 'Removed');
  assert.equal(server.production(PLAY).join_code, 'ABC234');
  assert.doesNotMatch(page.dialogs.at(-1), /join code/);
  await page.waitForFunction(() => document.querySelectorAll('.cast-member-item').length === 1);
  await page.click('[data-remove-member]');
  assert.match(page.dialogs.at(-1), /join code changes/);
  await waitForToast(page, server.migrated ? 'is now NEW567' : 'still the same');
  assert.equal(server.cast_members.length, 0);
  const code = server.migrated ? 'NEW567' : 'ABC234';
  await page.waitForFunction(c => document.getElementById('cast-join-code').textContent === c, code);
  assert.equal(await page.textContent('#topbar-join-code'), code);
  assert.match(await page.textContent('#cast-share-link'), new RegExp(code));
});

testBoth('removing an invitation says that the join code still works', async server => {
  const page = await visit(server);
  server.addMember({ id: null }, 'HAMLET', 'Ann');
  server.addMember({ id: null }, 'OPHELIA', 'Bob');
  await openPlay(page);
  await page.click('[data-nav=cast]');
  await page.waitForSelector('.cast-member-item');
  await page.click('[data-remove-member]');
  await waitForToast(page, 'can still join');
  assert.equal(server.production(PLAY).join_code, 'ABC234');
  await page.waitForFunction(() => document.querySelectorAll('.cast-member-item').length === 1);
  if (!server.migrated) return;
  // Bob joined after the list was loaded.
  server.cast_members[0].user_id = ACTOR.id;
  await page.click('[data-remove-member]');
  await waitForToast(page, 'is now NEW567');
  assert.equal(await page.textContent('#topbar-join-code'), 'NEW567');
});

test('the new join code is shown also when the answer to a removal got lost', async () => {
  const server = new Server();
  server.addMember(ACTOR, 'HAMLET', 'Ann');
  const page = await visit(server);
  await openPlay(page);
  await page.click('[data-nav=cast]');
  await page.waitForSelector('.cast-member-item');
  server.loseReply = true;
  await page.click('[data-remove-member]');
  await page.waitForFunction(() => document.getElementById('cast-join-code').textContent === 'NEW567');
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
  assert.equal(await page.evaluate(() => isDirty || inlineEdit !== null), false);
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
  await until(() => server.files.size === 1 && !server.cleanup.length);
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

test('splitting a line keeps every word', async () => {
  const server = new Server();
  const text = 'Go home, I say. Don\u2019t wait for me \u2014 I say it twice';
  server.line(PLAY, 3).line_text = text;
  const answers = [];
  const page = await visit(server, { answer: () => answers.shift() ?? false });
  await openPlay(page);
  const split = async (...typed) => {
    answers.push(...typed);
    // Still selected after a split that was called off; a click would end that.
    if (!await page.$('.script-line.selected[data-index="3"]')) await select(page, 3);
    await page.click('#btn-split-line');
    assert.deepEqual(answers, []);
    const lines = [await lineText(page, 3), await lineText(page, 4)];
    assert.equal(page.dialogs.length, typed.length);
    page.dialogs.length = 0;
    return lines;
  };
  const undo = () => page.click('#btn-undo');
  const whole = [text, 'Line 4 spoken in full'];
  // The first words are enough; the rest of the line comes along.
  assert.deepEqual(await split('Don\u2019t wait'), ['Go home, I say.', 'Don\u2019t wait for me \u2014 I say it twice']);
  await undo();
  // Typed with other quotation marks, spacing and case.
  assert.deepEqual(await split("don't  wait for me -"), ['Go home, I say.', 'Don\u2019t wait for me \u2014 I say it twice']);
  await undo();
  // Words that are there twice, or not at all, are asked for again.
  assert.deepEqual(await split('I say', 'I say it'), ['Go home, I say. Don\u2019t wait for me \u2014', 'I say it twice']);
  await undo();
  assert.deepEqual(await split('not in it', false), whole);
  assert.deepEqual(await split('Go home', false), whole);
  assert.deepEqual(await split(false), whole);
  // Typed to the end, it is clear which one is meant.
  assert.deepEqual(await split('twice'), ['Go home, I say. Don\u2019t wait for me \u2014 I say it', 'twice']);
  await save(page);
  assert.equal(server.line(PLAY, 4).character, server.line(PLAY, 3).character);
  assert.equal(server.line(PLAY, 4).line_text, 'twice');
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

test('signing out here leaves the other devices signed in', async () => {
  const server = new Server();
  const phone = await visit(server);
  const laptop = await visit(server);
  await openPlay(phone);
  await laptop.click('#production-screen button:has-text("Sign Out")');
  await laptop.waitForSelector('#auth-screen', { state: 'visible' });
  assert.equal(laptop.state.user, null);
  assert.deepEqual(phone.state.user, DIRECTOR);
  await retype(phone, 0, 'Still signed in');
  await save(phone);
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

// The text of a line is typed in place, and whatever is pressed next redraws
// the script. Nothing typed may get lost, and autosave has to go on.
const typeInto = async (page, index, text) => {
  await page.dblclick(`.line-text[data-line-index="${index}"]`);
  await page.keyboard.type(text);
};
const leavingTheLine = {
  'the delete button of a row above': async page => {
    await page.hover('.script-line[data-index="1"]');
    await page.click('.script-line[data-index="1"] [data-action=delete]');
  },
  'the edit button of the row itself': async page => {
    await page.click('.script-line[data-index="4"] [data-action=edit]');
    assert.equal(await page.inputValue('#edit-text'), 'Typed in place');
    await page.click('#btn-edit-save');
  },
  '+ Line': async page => {
    await page.click('#btn-add-line');
    await page.click('#btn-edit-cancel');
  },
  'a character filter': page => page.click('.char-item >> nth=0'),
  'the search box': async page => {
    await page.click('#search-box');
    await page.keyboard.type('spoken');
  },
};
for (const [name, press] of Object.entries(leavingTheLine)) {
  test(`typing in a line, then pressing ${name}, keeps the text`, async () => {
    const server = new Server();
    const page = await visit(server);
    await openPlay(page);
    await typeInto(page, 4, 'Typed in place');
    await press(page);
    await waitForSaved(page); // by itself
    assert.equal(server.lines(PLAY).find(l => l.id === lineId(PLAY, 4)).line_text, 'Typed in place');
    assert.equal(server.lines(PLAY).filter(l => l.line_text === 'Typed in place').length, 1);
    // Later edits still save by themselves.
    await page.fill('#search-box', '');
    if (await page.locator('.char-item.active').count()) await page.click('#btn-show-all');
    await typeInto(page, 0, 'And another');
    await page.keyboard.press('Enter');
    await waitForSaved(page);
    assert.equal(server.line(PLAY, 0).line_text, 'And another');
  });
}

test('a slow press on a row button works while a line is being typed', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await typeInto(page, 4, 'Typed in place');
  await page.hover('.script-line[data-index="1"]');
  await page.hover('.script-line[data-index="1"] [data-action=delete]');
  await page.mouse.down();
  await page.waitForTimeout(300);
  await page.mouse.up();
  assert.equal(await page.locator('.script-line').count(), 39);
  assert.equal(await lineText(page, 3), 'Typed in place');
});

test('undo and redo with a line being typed', async () => {
  const page = await visit(new Server());
  await openPlay(page);
  await retype(page, 1, 'First edit');
  await typeInto(page, 4, 'Typed in place');
  await page.click('#btn-undo');
  assert.equal(await lineText(page, 4), spoken(4));
  assert.equal(await lineText(page, 1), 'First edit');
  await page.click('#btn-redo');
  assert.equal(await lineText(page, 4), 'Typed in place');
});

test('a recording that ends does not interrupt typing', async () => {
  const server = new Server();
  server.record(ACTOR, 3);
  const page = await visit(server);
  await openPlay(page);
  await page.click('.play-recording-btn');
  await page.waitForFunction(() => window.__played);
  await typeInto(page, 4, 'Half a');
  await page.evaluate(() => window.__audio.dispatchEvent(new Event('ended')));
  assert.equal(await page.locator('.is-playing').count(), 0);
  await page.keyboard.type(' sentence');
  await page.keyboard.press('Enter');
  assert.equal(await lineText(page, 4), 'Half a sentence');
  await waitForSaved(page);
  assert.equal(server.line(PLAY, 4).line_text, 'Half a sentence');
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
  const page = await visit(new Server(), { user: null, recovery: ACTOR, search: `${RESET}#access_token=x&type=recovery` });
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

test('a reset link opened in another tab leaves this one alone', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await retype(page, 0, 'Not saved yet');
  await page.evaluate(user => window.__fromOtherTab('PASSWORD_RECOVERY', user), DIRECTOR);
  assert.equal(await page.isVisible('#editor-screen'), true);
  assert.equal(await page.isVisible('#reset-screen'), false);
  await save(page);
  assert.equal(server.line(PLAY, 0).line_text, 'Not saved yet');
  // An old reset page without a link of its own does not get a form either.
  const expired = await visit(server, { search: RESET });
  await expired.waitForSelector('#reset-expired', { state: 'visible' });
  await expired.evaluate(user => window.__fromOtherTab('PASSWORD_RECOVERY', user), ACTOR);
  assert.equal(await expired.isVisible('#reset-form'), false);
});

test('when another tab signs in as someone else, this script is kept but not saved', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await retype(page, 0, 'By the director');
  page.state.user = ACTOR; // one session per browser
  await page.evaluate(user => window.__fromOtherTab('PASSWORD_RECOVERY', user), ACTOR);
  await page.waitForSelector('#choice-modal.open');
  assert.match(await page.textContent('#choice-message'), /actor@example\.com/);
  await page.click('text=Stay on this page');
  await page.waitForTimeout(5500); // longer than the autosave pause
  assert.equal(await lineText(page, 0), 'By the director');
  assert.deepEqual([server.writes, server.refused], [[], []]);
  await page.keyboard.press('Control+s');
  await page.waitForSelector('#choice-modal.open');
  assert.deepEqual(server.writes, []);

  // Back as the director, the edit saves by itself.
  page.state.user = DIRECTOR;
  await page.evaluate(user => window.__fromOtherTab('SIGNED_IN', user), DIRECTOR);
  await waitForSaved(page);
  assert.equal(await page.isVisible('#choice-modal'), false);
  assert.equal(server.line(PLAY, 0).line_text, 'By the director');
});

test('a changed session is noticed before saving, also without an announcement', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await retype(page, 0, 'By the director');
  page.state.user = ACTOR;
  await page.keyboard.press('Control+s');
  await page.waitForSelector('#choice-modal.open');
  assert.deepEqual(server.writes, []);
  await page.click('text=Continue as actor@example.com');
  await page.waitForSelector('#production-screen', { state: 'visible' });
  assert.match(page.dialogs[0], /aren't saved/);
  assert.equal(await page.textContent('#user-email-display'), 'actor@example.com');
});

test('the sign-in form is empty for the next person', async () => {
  const page = await visit(new Server(), { user: null });
  await page.fill('#auth-email', DIRECTOR.email);
  await page.fill('#auth-password', 'correct horse battery');
  await page.click('[data-toggle-password="auth-password"]');
  await page.click('#auth-submit');
  await page.waitForSelector('#production-screen', { state: 'visible' });
  assert.equal(await page.inputValue('#auth-password'), '');
  await page.click('#btn-signout-production');
  await page.waitForSelector('#auth-screen', { state: 'visible' });
  assert.equal(await page.inputValue('#auth-email'), '');
  assert.equal(await page.inputValue('#auth-password'), '');
  assert.equal(await page.getAttribute('#auth-password', 'type'), 'password');
  assert.equal(await page.textContent('[data-toggle-password="auth-password"]'), 'Show');
});

test('signing out in another tab keeps the open script', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await retype(page, 0, 'By the director');
  page.state.user = null;
  await page.evaluate(() => window.__fromOtherTab('SIGNED_OUT', null));
  await page.waitForSelector('text=You were signed out');
  await page.keyboard.press('Escape');
  assert.equal(await lineText(page, 0), 'By the director');
  assert.deepEqual(server.writes, []);
});

test('without an open script the page follows the other tab', async () => {
  const page = await visit(new Server());
  await page.waitForSelector('.production-item');
  page.state.user = ACTOR;
  await page.evaluate(user => window.__fromOtherTab('SIGNED_IN', user), ACTOR);
  await page.waitForFunction(() => document.getElementById('user-email-display').textContent === 'actor@example.com');
  page.state.user = null;
  await page.evaluate(() => window.__fromOtherTab('SIGNED_OUT', null));
  await page.waitForSelector('#auth-screen', { state: 'visible' });
});

test('the new password never goes to somebody who signed in meanwhile', async () => {
  const page = await visit(new Server(), { user: null, recovery: ACTOR, search: `${RESET}#access_token=x&type=recovery` });
  await page.fill('#reset-password', 'a new long password');
  page.state.user = DIRECTOR;
  await page.click('#reset-submit');
  await page.waitForSelector('#reset-expired', { state: 'visible' });
  assert.equal(page.state.password, undefined);
});

test('email links that end up on the front page say what happened', async () => {
  const server = new Server();
  for (const search of ['#error=access_denied&error_code=otp_expired', '?error=access_denied']) {
    const page = await visit(server, { user: null, search });
    await page.waitForSelector('#auth-screen', { state: 'visible' });
    await page.waitForFunction(() => document.getElementById('auth-error').textContent);
    assert.match(await page.textContent('#auth-error'), /expired or was already used/);
  }
  const confirmed = await visit(server, { user: null, search: '?code=abc' });
  await confirmed.waitForSelector('#auth-screen', { state: 'visible' });
  await confirmed.waitForFunction(() => document.getElementById('auth-error').textContent);
  assert.equal(await confirmed.textContent('#auth-error'), 'Email confirmed. Go back to the app and sign in.');
  assert.equal(new URL(confirmed.url()).search, '');
  const signedIn = await visit(server, { search: '#error=access_denied&error_code=otp_expired' });
  await waitForToast(signedIn, 'expired or was already used');
  assert.equal(await signedIn.isVisible('#production-screen'), true);
});

// ── U21–U23, F16 ───────────────────────────────────────

test('no screen is higher than what the browser toolbar leaves', async () => {
  const page = await visit(new Server(), { width: 390, height: 844 });
  // 100vh ignores the toolbar; there is none here, so look at the rule.
  assert.deepEqual(await page.evaluate(() => SCREENS.filter(id =>
    parseFloat(getComputedStyle(document.getElementById(id)).minHeight) > 0)), []);
});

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

test('signing up with an address that has an account leads to signing in', async () => {
  const page = await visit(new Server(), { user: null });
  await page.click('#auth-toggle-link');
  await page.fill('#auth-email', DIRECTOR.email);
  await page.fill('#auth-password', 'some other password');
  await page.click('#auth-submit');
  await page.waitForFunction(() => document.getElementById('auth-error').textContent);
  assert.equal(await page.textContent('#auth-error'), 'You may already have an account. Sign in, or use Forgot password.');
  assert.equal(await page.isVisible('#auth-confirm'), false);
  assert.equal(await page.textContent('#auth-submit'), 'Sign In');
  assert.equal(await page.inputValue('#auth-email'), DIRECTOR.email);
  assert.equal(await page.isVisible('#btn-forgot-password'), true);
});

test('signing in before confirming the email offers to send the link again', async () => {
  const server = new Server();
  const page = await visit(server, { user: null });
  await page.fill('#auth-email', 'unconfirmed@example.com');
  await page.fill('#auth-password', 'a long password');
  await page.click('#auth-submit');
  await page.waitForSelector('#auth-confirm', { state: 'visible' });
  await page.click('#btn-resend-confirm');
  await page.waitForFunction(() => document.getElementById('confirm-status').textContent === 'Sent again.');
  assert.deepEqual(server.emails, [['resend', 'unconfirmed@example.com']]);
});

test('passwords are sent exactly as typed', async () => {
  const server = new Server();
  const sent = [];
  const auth = server.auth;
  server.auth = function (request, ...rest) {
    if (request.args?.password) sent.push(request.args.password);
    return auth.call(this, request, ...rest);
  };
  const page = await visit(server, { user: null });
  await page.fill('#auth-email', DIRECTOR.email);
  await page.fill('#auth-password', '  spaces around it  ');
  await page.click('#auth-submit');
  await page.waitForFunction(() => document.getElementById('auth-error').textContent);
  await page.click('#auth-toggle-link');
  await page.fill('#auth-email', 'new@example.com');
  await page.click('#auth-submit');
  await page.waitForSelector('#auth-confirm', { state: 'visible' });
  const reset = await visit(server, { user: null, recovery: ACTOR, search: `${RESET}#access_token=x&type=recovery` });
  await reset.fill('#reset-password', '  spaces around it  ');
  await reset.click('#reset-submit');
  await reset.waitForSelector('#reset-done', { state: 'visible' });
  assert.deepEqual(sent, Array(3).fill('  spaces around it  '));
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

// ── Round 3: found by the adversarial review ───────────

const editDialog = async (page, index) => {
  await page.hover(`.script-line[data-index="${index}"]`);
  await page.click(`.script-line[data-index="${index}"] [data-action=edit]`);
};
/// Another device puts a line in front of the script.
async function insertElsewhere(server, page) {
  await openPlay(page);
  await page.evaluate(() => addLineAt(0));
  await page.fill('#edit-text', 'A new opening');
  await page.click('#btn-edit-save');
  await save(page);
}
const byId = (server, i) => server.lines(PLAY).find(l => l.id === lineId(PLAY, i));

testBoth('a line edited in the dialog is still the right one after the script moved', async server => {
  const page = await visit(server);
  await openPlay(page);
  await insertElsewhere(server, await visit(server));
  await editDialog(page, 10);
  // Any save that ends in a question, with the dialog open below it.
  await page.evaluate(() => { markDirty(); saveToCloud(false); });
  await page.click('text=Use the newer version');
  await page.fill('#edit-text', 'Corrected line ten');
  await page.click('#btn-edit-save');
  await save(page);
  assert.equal(byId(server, 9).line_text, spoken(9));
  assert.equal(byId(server, 9).character, 'HAMLET');
  assert.equal(byId(server, 10).line_text, 'Corrected line ten');
});

testBoth('the edit dialog changes only what was changed in it', async server => {
  const page = await visit(server);
  await openPlay(page);
  const other = await visit(server);
  await openPlay(other);
  await retype(other, 10, 'Reworded elsewhere');
  await save(other);
  await editDialog(page, 10);
  await page.evaluate(() => { markDirty(); saveToCloud(false); });
  await page.click('text=Use the newer version');
  await page.fill('#edit-direction', 'whispering');
  await page.click('#btn-edit-save');
  await save(page);
  assert.equal(byId(server, 10).line_text, 'Reworded elsewhere');
  assert.equal(byId(server, 10).stage_direction, 'whispering');
});

testBoth('putting recorded lines back does not redirect the edit dialog', async server => {
  server.record(ACTOR, 3);
  const page = await visit(server);
  await openPlay(page);
  await page.evaluate(() => deleteLine(3));
  await editDialog(page, 9); // line 10
  await page.evaluate(() => { saveToCloud(false); });
  await page.click('text=Put the lines back');
  await page.waitForSelector('#choice-modal', { state: 'hidden' });
  await page.fill('#edit-text', 'Corrected line ten');
  await page.click('#btn-edit-save');
  await save(page);
  assert.equal(byId(server, 9).line_text, spoken(9));
  assert.equal(byId(server, 10).line_text, 'Corrected line ten');
  assert.equal(byId(server, 11).line_text, spoken(11));
});

test('a line that is gone meanwhile keeps the dialog and its text', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await editDialog(page, 10);
  await page.fill('#edit-text', 'Words worth keeping');
  await page.evaluate(() => { scriptLines.splice(10, 1); });
  await page.click('#btn-edit-save');
  await waitForToast(page, 'no longer in the script');
  assert.equal(await page.inputValue('#edit-text'), 'Words worth keeping');
  assert.equal(await page.evaluate(() => scriptLines.length), 39);
});

const typingState = page => page.evaluate(() => ({
  text: document.activeElement.textContent,
  editable: document.activeElement.isContentEditable,
  caret: getSelection().focusOffset,
  row: Number(document.activeElement.dataset.lineIndex),
}));

testBoth('finished lines are saved while the next one is typed, without touching the cursor', async server => {
  const page = await visit(server);
  await openPlay(page);
  await retype(page, 0, 'Finished');
  await typeInto(page, 1, 'Half a sentence');
  for (let i = 0; i < 4; i++) await page.keyboard.press('ArrowLeft');
  await waitForSaved(page);
  assert.equal(server.line(PLAY, 0).line_text, 'Finished');
  assert.equal(server.line(PLAY, 1).line_text, spoken(1));
  assert.deepEqual(await typingState(page), { text: 'Half a sentence', editable: true, caret: 11, row: 1 });
  await page.keyboard.type('X');
  await page.keyboard.press('Enter');
  assert.equal(await lineText(page, 1), 'Half a sentXence');
  await waitForSaved(page);
});

test('going from line to line without a pause is saved on the way', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  for (let i = 0; i < 7 && !server.writes.length; i++) {
    await typeInto(page, i, `New text ${i}`);
    await page.waitForTimeout(2800);
    await page.keyboard.press('Enter');
  }
  await page.waitForTimeout(300);
  assert.ok(server.writes.length > 0);
});

testBoth('a question about saving waits until the line is finished', async server => {
  const page = await visit(server);
  const other = await visit(server);
  await openPlay(page);
  await openPlay(other);
  await retype(other, 5, 'From the other laptop');
  await save(other);
  await retype(page, 0, 'Finished');
  await typeInto(page, 1, 'Half a');
  await page.waitForFunction(() => /finish this line/i.test(document.getElementById('save-indicator').textContent));
  await page.waitForTimeout(6000);
  assert.equal(await page.isVisible('#choice-modal'), false);
  await page.keyboard.type(' sentence');
  assert.equal((await typingState(page)).text, 'Half a sentence');
  await page.keyboard.press('Enter');
  await page.click('text=Replace it with mine');
  await waitForSaved(page);
  assert.equal(server.line(PLAY, 1).line_text, 'Half a sentence');
});

test('news about the session waits until the line is finished', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await typeInto(page, 1, 'Half a');
  page.state.user = ACTOR;
  await page.evaluate(user => window.__fromOtherTab('SIGNED_IN', user), ACTOR);
  await page.waitForTimeout(3000);
  await page.keyboard.type(' sentence');
  assert.equal((await typingState(page)).text, 'Half a sentence');
  await page.keyboard.press('Enter');
  await page.waitForSelector('text=Someone else signed in');
  assert.deepEqual(server.writes, []);
});

/// The next save arrives, but its answer does not.
function loseReply(server) {
  const replace = server.replace_script;
  server.replace_script = function (...args) {
    replace.apply(this, args);
    server.replace_script = replace;
    fail('TypeError: Failed to fetch', '');
  };
}

testBoth('a save whose answer was lost, and then another edit, is not a conflict', async server => {
  const page = await visit(server);
  await openPlay(page);
  await retype(page, 0, 'First');
  loseReply(server);
  await page.keyboard.press('Control+s');
  await waitForToast(page, "Couldn't save");
  await retype(page, 1, 'Second');
  await waitForSaved(page); // by itself, and without a question
  assert.equal(await page.isVisible('#choice-modal'), false);
  assert.deepEqual([0, 1].map(i => server.line(PLAY, i).line_text), ['First', 'Second']);

  // Somebody else's save after the lost answer is a conflict all the same.
  await retype(page, 2, 'Third');
  loseReply(server);
  await page.keyboard.press('Control+s');
  await waitForToast(page, "Couldn't save");
  const other = await visit(server);
  await openPlay(other);
  await retype(other, 5, 'From the other laptop');
  await save(other);
  await retype(page, 3, 'Fourth');
  await page.keyboard.press('Control+s');
  await page.waitForSelector('text=This script was changed somewhere else');
});

const renaming = (from, into) => m => m.startsWith('Rename "') ? into : m.startsWith('Character to') ? from : true;

testBoth('renaming a character renames the part in the cast, and undo takes both back', async server => {
  server.addMember(ACTOR, 'HAMLET', 'Ann Actor');
  server.addMember(null, 'HAMLET', null);
  server.addMember({ id: randomUUID() }, 'OPHELIA', 'Olga');
  const parts = () => server.cast_members.map(m => m.character_name);
  const page = await visit(server, { answer: renaming('HAMLET', 'Prince') });
  await openPlay(page);
  await page.click('#btn-rename-char');
  assert.deepEqual(parts(), ['HAMLET', 'HAMLET', 'OPHELIA']); // not before the script
  await saveWithCast(page);
  assert.deepEqual(parts(), ['PRINCE', 'PRINCE', 'OPHELIA']);
  await page.click('#btn-undo');
  await saveWithCast(page);
  assert.deepEqual(parts(), ['HAMLET', 'HAMLET', 'OPHELIA']);
  await page.click('#btn-redo');
  await saveWithCast(page);
  assert.deepEqual(parts(), ['PRINCE', 'PRINCE', 'OPHELIA']);
});

testBoth('a rename that is undone before saving leaves the cast alone', async server => {
  server.addMember(ACTOR, 'HAMLET', 'Ann Actor');
  const page = await visit(server, { answer: renaming('HAMLET', 'Prince') });
  await openPlay(page);
  await page.click('#btn-rename-char');
  await page.click('#btn-undo');
  await saveWithCast(page);
  assert.deepEqual(server.writes, ['replace_script Hamlet']);
});

testBoth('when the cast cannot be renamed, the page says so and Save tries again', async server => {
  server.addMember(ACTOR, 'HAMLET', 'Ann Actor');
  const page = await visit(server, { answer: renaming('HAMLET', 'Prince') });
  await openPlay(page);
  await page.click('#btn-rename-char');
  const query = server.query;
  server.query = function (request, user) {
    if (request.op === 'update') fail('TypeError: Failed to fetch', '');
    return query.call(this, request, user);
  };
  await page.keyboard.press('Control+s');
  await waitForToast(page, 'cast still has the old name');
  assert.equal(server.line(PLAY, 0).character, 'PRINCE');
  server.query = query;
  await page.keyboard.press('Control+s');
  await waitForToast(page, 'The cast is up to date');
  assert.equal(server.cast_members[0].character_name, 'PRINCE');
});

test('a line is merged only with the next line of the same speaker in view', async () => {
  const server = new Server();
  server.line(PLAY, 1).character = 'HAMLET'; // lines 0 and 1
  server.line(PLAY, 1).stage_direction = 'aside';
  server.line(PLAY, 7).line_type = 'song'; // between two others of OPHELIA
  server.line(PLAY, 8).character = 'OPHELIA';
  const page = await visit(server);
  await openPlay(page);
  const lines = () => page.evaluate(() => scriptLines.length);

  await select(page, 1);
  await page.click('#btn-merge-down');
  await waitForToast(page, 'The next line has another character');
  await select(page, 7);
  await page.click('#btn-merge-down');
  await waitForToast(page, 'The next line is of another type');
  await page.fill('#search-box', 'Line 0 ');
  await select(page, 0);
  await page.click('#btn-merge-down');
  await waitForToast(page, 'The next line is hidden');
  assert.equal(await lines(), 40);

  await page.fill('#search-box', '');
  if (!await page.evaluate(() => selectedIndices.has(0))) await select(page, 0);
  await page.click('#btn-merge-down');
  await waitForToast(page, 'Merged');
  assert.equal(await lines(), 39);
  assert.equal(await lineText(page, 0), 'Line 0 spoken in full (aside) Line 1 spoken in full');
});

test('merging characters and giving all lines away moves the part as well', async () => {
  const server = new Server();
  server.addMember(ACTOR, 'HAMLET', 'Ann Actor');
  server.addMember({ id: randomUUID() }, 'OPHELIA', 'Olga');
  const page = await visit(server, { answer: m => m.startsWith('Character to merge') ? 'HAMLET' : m.startsWith('Merge "') ? 'POLONIUS' : true });
  await openPlay(page);
  await page.click('#btn-merge-chars');
  await page.click('.char-item:has-text("OPHELIA")');
  await page.click('#btn-reassign-char');
  await page.selectOption('#reassign-select', '__new__');
  await page.fill('#reassign-new-name', 'Nurse');
  await page.click('#btn-reassign-confirm');
  await saveWithCast(page);
  assert.deepEqual(server.cast_members.map(m => m.character_name), ['POLONIUS', 'NURSE']);
});

test('line breaks typed or pasted into a line keep the words apart', async () => {
  const server = new Server();
  const page = await visit(server);
  await page.context().grantPermissions(['clipboard-read', 'clipboard-write']);
  await openPlay(page);
  await page.dblclick('.line-text[data-line-index="0"]');
  await page.keyboard.type('To be or not');
  await page.keyboard.press('Shift+Enter');
  await page.keyboard.type('to be');
  await page.keyboard.press('Enter');
  assert.equal(await lineText(page, 0), 'To be or not to be');
  for (const [i, type] of ['text/plain', 'text/html'].entries()) {
    await page.evaluate(type => navigator.clipboard.write([new ClipboardItem({
      [type]: new Blob([type === 'text/plain' ? 'To be, or not to be,\nthat is' : '<p>To be, or not to be,</p><p>that is</p>'], { type }),
    })]), type);
    await page.dblclick(`.line-text[data-line-index="${i + 1}"]`);
    await page.keyboard.press('ControlOrMeta+v'); // Cmd on a Mac
    await page.keyboard.press('Enter');
    assert.equal(await lineText(page, i + 1), 'To be, or not to be, that is');
  }
  // Breaks written in the edit dialog are on purpose, and stay.
  await editDialog(page, 4);
  await page.fill('#edit-text', 'One\nTwo');
  await page.click('#btn-edit-save');
  await page.dblclick('.line-text[data-line-index="4"]');
  // End only scrolls on a Mac.
  await page.keyboard.press(process.platform === 'darwin' ? 'Meta+ArrowDown' : 'End');
  await page.keyboard.type(' three');
  await page.keyboard.press('Enter');
  assert.equal(await page.evaluate(() => scriptLines[4].text), 'One\nTwo three');
});

test('hidden lines are never selected', async () => {
  const page = await visit(new Server());
  const selected = () => page.evaluate(() => [...selectedIndices].sort((a, b) => a - b));
  await openPlay(page);
  await select(page, 0);
  await page.fill('#search-box', 'Line 1');
  assert.deepEqual(await selected(), []);
  await select(page, 1);
  await page.keyboard.press('Control+a');
  assert.deepEqual(await selected(), [1, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19]);
  await page.keyboard.press('Escape');
  await select(page, 1);
  await page.click('.script-line[data-index="11"] .line-number', { modifiers: ['Shift'] });
  assert.deepEqual(await selected(), [1, 10, 11]);
  await page.keyboard.press('Escape');
  await select(page, 1);
  await page.keyboard.press('ArrowDown');
  assert.deepEqual(await selected(), [10]);
  await page.keyboard.press('ArrowUp');
  assert.deepEqual(await selected(), [1]);
});

const withMarks = lines => lines.map((l, i) => {
  const before = lines[i - 1] ?? {};
  return (l.act !== before.act ? `${l.act}\n` : '') + (l.scene !== before.scene ? `${l.scene}\n` : '') + `${l.character}. ${l.line_text}`;
}).join('\n\n');
const sceneNotes = server => server.scenes(PLAY).map(s => [s.id, s.scene_name, s.location, s.description]);

testBoth('importing the script again keeps scene names and notes', async server => {
  // The stored boundary where the marks in a file are.
  Object.assign(server.scenes(PLAY)[0], { end_line_index: 9 });
  Object.assign(server.scenes(PLAY)[1], { start_line_index: 10 });
  const before = sceneNotes(server);
  const page = await visit(server);
  await openPlay(page);
  const lines = structuredClone(server.lines(PLAY));
  lines[3].line_text = 'Quite different words here';
  await importText(page, withMarks(lines));
  await save(page);
  assert.deepEqual(sceneNotes(server), before);

  // A file that names the scene differently wins, but the notes stay.
  await importText(page, withMarks(lines).replace('SCENE 3', 'SCENE 3A'));
  await save(page);
  assert.deepEqual(server.scenes(PLAY).map(s => [s.scene_name, s.description]),
    [['ACT I, The ramparts', 'Cold night'], ['ACT I, SCENE 2', ''], ['ACT II, SCENE 3A', 'Two chairs']]);
});

testBoth('a file without scene marks, such as our own export, keeps the scenes', async server => {
  const before = sceneNotes(server);
  const page = await visit(server);
  await openPlay(page);
  const lines = structuredClone(server.lines(PLAY));
  lines.splice(5, 0, { character: 'OPHELIA', line_text: 'Completely new words' });
  await importText(page, asText(lines));
  await save(page);
  assert.deepEqual(sceneNotes(server), before);
  assert.deepEqual(server.scenes(PLAY).map(s => [s.start_line_index, s.end_line_index]), [[0, 12], [13, 25], [26, 40]]);
  assert.equal(server.lines(PLAY)[5].scene, 'SCENE 1');

  // Another play does not take over the scenes of this one.
  await importText(page, 'ANNA. Hello there.\n\nBEN. Hello.\n\nANNA. Goodbye.');
  assert.deepEqual(await page.evaluate(() => scriptScenes.map(s => s.sceneName)), ['ACT I, Scene 1']);
});

testBoth('undo after "Use the newer version" does not replace it without asking', async server => {
  const page = await visit(server);
  const other = await visit(server);
  await openPlay(page);
  await openPlay(other);
  await retype(other, 1, 'From the other laptop');
  await save(other);
  await retype(page, 0, 'From this laptop');
  await page.keyboard.press('Control+s');
  await page.click('text=Use the newer version');
  await retype(page, 5, 'Later edit');
  await waitForSaved(page);
  await page.click('#btn-undo');
  await waitForSaved(page); // only the later edit is undone: no question
  await page.click('#btn-undo');
  await page.waitForSelector('#choice-modal.open');
  assert.equal(server.line(PLAY, 1).line_text, 'From the other laptop');
  await page.click('text=Go back to the newer version');
  await waitForToast(page, 'Loaded the newer version');
  assert.equal(await lineText(page, 1), 'From the other laptop');
  assert.equal(await page.evaluate(() => isDirty), false);
  assert.equal(server.line(PLAY, 1).line_text, 'From the other laptop');
});

test('ids that belong to another production are replaced, once, also while typing', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await page.click('[data-nav=scenes]');
  await page.click('.scene-item >> nth=1');
  await page.click('[data-nav=script]');
  const [line, open_, scene] = [lineId(OTHER_PLAY, 2), lineId(OTHER_PLAY, 7), sceneId(OTHER_PLAY, 0)];
  server.script_scenes.push({ ...server.scenes(PLAY)[0], id: scene, production_id: OTHER_PLAY });
  await page.evaluate(([line, open_, scene]) => {
    scriptLines[2].id = line;
    scriptLines[7].id = open_;
    const old = scriptScenes[1].id;
    scriptScenes[1].id = activeSceneId = scene;
    scriptLines.filter(l => l.sceneId === old).forEach(l => { l.sceneId = scene; });
  }, [line, open_, scene]);
  const other = structuredClone([server.lines(OTHER_PLAY), server.scenes(OTHER_PLAY)]);
  await retype(page, 0, 'Edited');
  await typeInto(page, 7, 'Half a');
  await waitForSaved(page); // in the background
  assert.equal(await page.evaluate(() => activeSceneId === scriptScenes[1].id), true);
  await page.keyboard.type(' sentence');
  await page.keyboard.press('Enter');
  await save(page);
  assert.equal(server.line(PLAY, 7).line_text, 'Half a sentence');
  assert.equal(server.lines(PLAY).length, 40);
  assert.deepEqual(sceneSummary(server).map(s => s[0]), ['ACT I, The ramparts', 'ACT I, SCENE 2', 'ACT II, SCENE 3']);
  assert.deepEqual([server.lines(OTHER_PLAY), server.scenes(OTHER_PLAY)], other);

  // Undo brings the old ids back; the lines keep the ids they were given.
  const ids = server.lines(PLAY).map(l => l.id);
  await page.click('#btn-undo');
  await save(page);
  assert.deepEqual(server.lines(PLAY).map(l => l.id), ids);

  // Not over and over, should the server keep refusing.
  let tries = 0;
  server.replace_script = () => { tries++; fail('taken', 'CC004', JSON.stringify([ids[0]])); };
  await retype(page, 1, 'Refused');
  await page.keyboard.press('Control+s');
  await waitForToast(page, "Couldn't save");
  assert.equal(tries, 2);
});

// ── Hosting ────────────────────────────────────────────

test('the page is hosted with rules that fit it', async () => {
  const html = fs.readFileSync(PAGE, 'utf8');
  const [, src, integrity] = html.match(/<script src="([^"]+)"\s+integrity="([^"]+)"\s+crossorigin="anonymous">/);
  assert.match(src, /@\d+\.\d+\.\d+\//); // one exact version
  assert.match(integrity, /^sha384-/);
  const policy = HEADERS['content-security-policy'];
  assert.match(policy, /frame-ancestors 'none'/);
  assert.match(policy, /connect-src https:\/\/(\S+\.supabase\.co) wss:\/\/\1;/);
  const scripts = policy.match(/script-src ([^;]+)/)[1].split(' ');
  assert.ok(!scripts.includes("'unsafe-inline'") && scripts.includes(src));
  require('node:child_process').execFileSync('node', [path.resolve(__dirname, '../web_editor_csp.js'), '--check']);

  const page = await visit(new Server());
  await page.waitForSelector('.production-item');
  assert.deepEqual(await page.evaluate(async () => {
    const blocked = [];
    document.addEventListener('securitypolicyviolation', e => blocked.push(`${e.effectiveDirective} ${e.blockedURI}`));
    const supabase = new URL(SUPABASE_URL).host;
    await fetch(`https://${supabase}/rest/v1/`).catch(() => {});
    const audio = document.createElement('audio');
    audio.src = `https://${supabase}/storage/v1/object/sign/recordings/take.m4a?token=x`;
    document.body.append(audio);
    downloadFile('script.txt', 'text', 'text/plain');
    await new Promise(r => setTimeout(r, 300));
    const allowed = [...blocked];
    await fetch('https://elsewhere.example/').catch(() => {});
    document.body.insertAdjacentHTML('beforeend', '<img src="data:," onerror="window.__ran = 1">');
    while (blocked.length < 2) await new Promise(r => setTimeout(r, 50));
    await new Promise(r => setTimeout(r, 300));
    return [allowed, window.__ran, blocked.length];
  }), [[], undefined, 2]);
});

const token = user => ['', JSON.stringify({ sub: user.id, email: user.email }), '']
  .map(part => Buffer.from(part).toString('base64url')).join('.');
const SESSION = { 'sb-vngpbmqymdaxxnvqptsk-auth-token': JSON.stringify({ user: DIRECTOR }) };

test('a link does not replace who is signed in without asking', async () => {
  const link = `#access_token=${token(ACTOR)}&refresh_token=x&type=magiclink`;
  const page = await visit(new Server(), { search: link, storage: SESSION });
  await page.waitForSelector('#choice-modal.open');
  assert.match(await page.textContent('#choice-message'), /director@example\.com.*actor@example\.com/s);
  assert.equal(await page.evaluate(() => !!window.__clientOptions), false); // nothing has read the link yet
  await page.click('text=Stay signed in as director@example.com');
  await page.waitForSelector('.production-item');
  assert.equal(new URL(page.url()).hash, '');

  const accepted = await visit(new Server(), { search: link, storage: SESSION });
  await accepted.click('text=Continue as actor@example.com');
  await accepted.waitForSelector('#production-screen', { state: 'visible' });
  assert.match(accepted.url(), /access_token/); // left for supabase-js
});

test('links for the person who is signed in, or for nobody yet, just work', async () => {
  const recovery = `${RESET}#access_token=${token(DIRECTOR)}&type=recovery`;
  for (const storage of [SESSION, {}]) {
    const page = await visit(new Server(), { user: null, recovery: DIRECTOR, search: recovery, storage });
    await page.waitForSelector('#reset-form', { state: 'visible' });
    const confirmed = await visit(new Server(), { search: `#access_token=${token(DIRECTOR)}&type=signup`, storage });
    await confirmed.waitForSelector('.production-item');
  }
  // A reset link for another account works too, after the question.
  const other = await visit(new Server(), {
    user: null, recovery: ACTOR, search: `${RESET}#access_token=${token(ACTOR)}&type=recovery`, storage: SESSION,
  });
  await other.click('text=Continue as actor@example.com');
  await other.waitForSelector('#reset-form', { state: 'visible' });
});

// ── Import: shared lines and strange files ─────────────

test('a new import recognises lines spoken together', async () => {
  const page = await visit(new Server());
  await openPlay(page);
  await importText(page, 'ANNA. Hello.\n\nBEN. Hello.\n\nANNA, BEN. Together now.\n\nANNA AND BEN. Again.\n\nANNA, CARLA. Not Carla, who has no lines.');
  assert.deepEqual(await page.evaluate(() => scriptLines.map(l => l.multiCharacters)),
    [[], [], ['ANNA', 'BEN'], ['ANNA', 'BEN'], []]);
});

test('files in other encodings keep their letters', async () => {
  const text = 'HAMLET. Don\u2019t go, caf\u00e9.\r\n\r\nOPHELIA. Yes.\r\n';
  const files = {
    'Windows-1252': Buffer.from(text.replace('\u2019', '\x92'), 'latin1'),
    'UTF-16': Buffer.from('\ufeff' + text, 'utf16le'),
    'UTF-16 big-endian': Buffer.from('\ufeff' + text, 'utf16le').swap16(),
    'UTF-8 with a mark': Buffer.from('\ufeff' + text),
    'UTF-8': Buffer.from(text),
  };
  const page = await visit(new Server());
  await openPlay(page);
  for (const [name, buffer] of Object.entries(files)) {
    await page.click('#btn-import-new');
    await page.setInputFiles('#file-input', { name: 'script.txt', mimeType: 'text/plain', buffer });
    await page.waitForSelector('#editor-screen', { state: 'visible' });
    assert.deepEqual(await page.evaluate(() => scriptLines.map(l => l.text)), ['Don\u2019t go, caf\u00e9.', 'Yes.'], name);
  }
});

/// What the page makes of a text file: "ANNA: Hello.", or the heading or
/// direction itself, each with its scene.
async function parsed(text) {
  const page = await visit(new Server());
  await openPlay(page);
  await importText(page, text);
  const lines = await page.evaluate(() => scriptLines.map(l => [l.character ? `${l.character}: ${l.text}` : l.text, `${l.act}/${l.scene}`]));
  return { lines: lines.map(l => l[0]), scenes: [...new Set(lines.map(l => l[1]))] };
}

test('a name on a line of its own is a cue, whatever stands before it', async () => {
  const { lines } = await parsed('ACT I\nSCENE 1\n\nFIRST WITCH.\nWhen shall we three meet\nagain?\n\n[Thunder]\n\n' +
    'SECOND WITCH.\nWhen the battle\u2019s lost \u2013\n\nMRS. BENNET.\nWho is there?\nFIRST WITCH.\nHush');
  assert.deepEqual(lines, ['ACT I', 'FIRST WITCH: When shall we three meet again? [Thunder]',
    'SECOND WITCH: When the battle\u2019s lost \u2013', 'MRS. BENNET: Who is there?', 'FIRST WITCH: Hush']);
});

test('a word in capitals on a line of its own stays in the speech', async () => {
  const { lines } = await parsed('ANNA. I told him,\nNEVER.\nHe went.\nBEN. So,\nANNA. Yes.\nBEN. Oh.');
  assert.deepEqual(lines, ['ANNA: I told him, NEVER. He went.', 'BEN: So,', 'ANNA: Yes.', 'BEN: Oh.']);
});

test('names with a digit, an apostrophe, a hyphen or an accent are characters', async () => {
  for (const name of ['SOLDIER 1', '1ST WITCH', "O'BRIEN", 'O\u2019BRIEN', 'MARY-ANN', 'JOS\u00c9', '\u00c9LISE', 'LIGNI\u00c8RE']) {
    const { lines } = await parsed(`ACT I\n\n${name}. Halt!\n\nANNA. Who, me?\n\n${name}. Yes. ANNA. Oh! ${name}. You.`);
    assert.deepEqual(lines, ['ACT I', `${name}: Halt!`, 'ANNA: Who, me?', `${name}: Yes.`, 'ANNA: Oh!', `${name}: You.`]);
  }
});

test('Mr. and Mrs. Bennet are two characters', async () => {
  const { lines } = await parsed('MRS. BENNET. My dear. Have you heard?\nMR. BENNET. No. MRS. BENNET. It is let!\nMR. BENNET. Who to?');
  assert.deepEqual(lines, ['MRS. BENNET: My dear. Have you heard?', 'MR. BENNET: No.', 'MRS. BENNET: It is let!', 'MR. BENNET: Who to?']);
});

test('a shout and a numbered heading are no characters', async () => {
  const { lines } = await parsed("ANNA. DON'T. Come back,\nDON\u2019T. Please. IT'S. Late.\nPAGE 12. BEN. Why?\nANNA. CAN'T. Say.");
  assert.deepEqual(lines, ["ANNA: DON'T. Come back, DON\u2019T. Please. IT'S. Late. PAGE 12.", 'BEN: Why?', "ANNA: CAN'T. Say."]);
});

test('a speech goes on after a direction on its own line', async () => {
  const { lines } = await parsed('ANNA. Hello\n(She sits.)\nHow are you?\n(The lights go down and\nthe curtain\nfalls.) Well?\n' +
    '(A bell\nBEN. Fine.\n\nACT II\n(It is\nnight.)\nANNA. Ah.');
  assert.deepEqual(lines, ['ANNA: Hello', '(She sits.)', 'ANNA: How are you? (The lights go down and the curtain falls.) Well? (A bell',
    'BEN: Fine.', 'ACT II', '(It is night.)', 'ANNA: Ah.']);
});

test('a direction that wraps after another one is a direction', async () => {
  const { lines } = await parsed('ANNA. Hello.\n(She sits.)\n(The lights go down and\nthe curtain falls.) Well?\nBEN. Fine.');
  assert.deepEqual(lines, ['ANNA: Hello.', '(She sits.)', '(The lights go down and the curtain falls.)', 'ANNA: Well?', 'BEN: Fine.']);
});

test('headings keep their titles and their scenes', async () => {
  for (const before of ['Hello.', 'Hello!', 'Hello?', 'Hello\n(He goes.)', 'Hello']) {
    for (const gap of ['\n', '\n\n', '\r\n']) {
      const { scenes } = await parsed(['ACT I, SCENE 1: THE HALL', `ANNA. ${before}`, 'SCENE 2: THE KITCHEN', `ANNA. ${before}`,
        'ACT I, SCENE 3', `ANNA. ${before}`, 'ACT II. The garden', `ANNA. ${before}`].join(gap));
      assert.deepEqual(scenes, ['ACT I/SCENE 1: THE HALL', 'ACT I/SCENE 2: THE KITCHEN', 'ACT I/SCENE 3', 'ACT II. The garden/'],
        JSON.stringify([before, gap]));
    }
  }
  // Acts and scenes that were added with a letter.
  const added = await parsed('ANNA. One.\nACT IB, SCENE 3A\nBEN. Two.\nSCENE 3B\nANNA. Three. We act\nin the\nscene in the garden.');
  assert.deepEqual(added.scenes, ['ACT I/', 'ACT IB/SCENE 3A', 'ACT IB/SCENE 3B']);
  // In the middle of a line, as from a document without line ends.
  const { scenes } = await parsed('ACT I. SCENE 1 ANNA. Hello. SCENE 2 BEN. Good day. (He goes.) ACT II SCENE 1 ANNA. Yes.');
  assert.deepEqual(scenes, ['ACT I./', 'ACT I./SCENE 1', 'ACT I./SCENE 2', 'ACT II/SCENE 1']);
});

test('an act printed again at the top of a page does not end the speech', async () => {
  const { lines, scenes } = await parsed('ACT I\nSCENE 2\nANNA. How do you\nACT I\nlike my\nACT I, SCENE 2\nplay,\nACT I 45\nBen?\n\nBEN. Well.');
  assert.deepEqual(lines, ['ACT I', 'ANNA: How do you like my play, Ben?', 'BEN: Well.']);
  assert.deepEqual(scenes, ['ACT I/', 'ACT I/SCENE 2']);
});

test('a direction between the name and the speech', async () => {
  const { lines } = await parsed('LIZA. No.\nMORELL (amused). Ah!\nHIGGINS [walking up and\ndown] Yes.\nMORELL [rising]\nI go.\n' +
    'LIZA. There was\nMORELL (30s) - my friend.\nHIGGINS. So.\nMORELL. Oh.\nALL (except LIZA). Hail!\nALL (together). Hail!');
  assert.deepEqual(lines, ['LIZA: No.', 'MORELL: (amused). Ah!', 'HIGGINS: [walking up and down] Yes.', 'MORELL: [rising] I go.',
    'LIZA: There was MORELL (30s) - my friend.', 'HIGGINS: So.', 'MORELL: Oh.', 'ALL: (except LIZA). Hail!', 'ALL: (together). Hail!']);
});

test('a name with a colon is a cue in a script that has them', async () => {
  const cue = await parsed("ANNA: Hello.\nO'BRIEN: Good day.\nTIME: 1920.\nBEN (to ANNA): Who?\nANNA: Him.\nBEN:\nOh.\nMAN #2: Me.");
  assert.deepEqual(cue.lines, ['ANNA: Hello.', "O'BRIEN: Good day. TIME: 1920.", 'BEN: (to ANNA): Who?', 'ANNA: Him.', 'BEN: Oh.', 'MAN #2: Me.']);
  const word = await parsed('ANNA. I saw a sign.\nWARNING: Danger.\nOPEN: No.\nBEN. Oh.');
  assert.deepEqual(word.lines, ['ANNA: I saw a sign. WARNING: Danger. OPEN: No.', 'BEN: Oh.']);
});

test('initials and titles belong to the name', async () => {
  const { lines } = await parsed('MRS. PEEL, a widow\n\nACT I\n\nJ.B. PRIEST. I met MRS.\nPEEL. She was out.\nMRS. PEEL. I was in!\nSir LUCIUS. Ah.\nANNA & BEN. We too.');
  assert.deepEqual(lines, ['ACT I', 'J.B. PRIEST: I met MRS. PEEL. She was out.', 'MRS. PEEL: I was in!', 'Sir LUCIUS: Ah.', 'ANNA & BEN: We too.']);
});

test('no line of a speech is dropped', async () => {
  const { lines } = await parsed('ANNA. I do not know if\nI\nwant to do it or\nno\n| x\nbut he was\nborn in 1912\nand died\n12 days later.\nBEN. Oh.\nWAR IS OVER. Come home.');
  assert.deepEqual(lines, ['ANNA: I do not know if I want to do it or no but he was born in 1912 and died 12 days later.', 'BEN: Oh. WAR IS OVER. Come home.']);
  // Unless it is the top of every page.
  const pages = await parsed([1, 2, 3].map(i => `ANNA. This goes over\nThe Seagull ${i}\nthe page.\nBEN. Yes ${i}.`).join('\n'));
  assert.deepEqual(pages.lines, [1, 2, 3].flatMap(i => ['ANNA: This goes over the page.', `BEN: Yes ${i}.`]));
});

test('acts with their number in words are headings', async () => {
  const { lines, scenes } = await parsed('ACT ONE\nSCENE ONE\nANNA. Yes.\nSCENE TWO: THE GARDEN\nBEN. No.\nSECOND ACT\nANNA. ACT\nONE of them. Oh.\nACT THE THIRD.\nBEN. So.');
  assert.deepEqual(scenes, ['ACT ONE/', 'ACT ONE/SCENE ONE', 'ACT ONE/SCENE TWO: THE GARDEN', 'ACT SECOND/', 'ACT THE THIRD./']);
  assert.ok(lines.includes('ANNA: ACT ONE of them. Oh.'), lines.join('\n'));
});

test('a heading with a period does not take the speech below it', async () => {
  const { lines } = await parsed('ACT I.\nANNA. Hi.\nACT II.\nBEN. So.\nANNA. I told him.\nNO.\nBEN. Oh.\nACT III.\nANNA. He.');
  assert.deepEqual(lines, ['ACT I.', 'ANNA: Hi.', 'ACT II.', 'BEN: So.', 'ANNA: I told him. NO.', 'BEN: Oh.', 'ACT III.', 'ANNA: He.']);
});

test('names written another way are said to be left out', async () => {
  const page = await visit(new Server());
  await openPlay(page);
  await importText(page, `Nora. ${'Come in, my dear. '.repeat(9)}\nHelmer. ${'Is that my lark? '.repeat(9)}\nANNA. Yes.`);
  await waitForToast(page, 'of the text was left out');
  await importText(page, 'ANNA. Yes, and more.\nBEN. No, thank you.');
  await waitForToast(page, 'Imported 2 lines');
  assert.doesNotMatch(await page.textContent('#toast'), /left out/);
});

test('text in capitals does not freeze the page', async () => {
  const page = await visit(new Server());
  await openPlay(page);
  for (const row of ['THE LIGHTS RISE, THE KING ENTERS, THE COURT BOWS, A TRUMPET SOUNDS', 'STOP! WHO GOES THERE, FRIEND OR FOE! SPEAK', '(A BELL) THE KING, THE QUEEN, THE COURT']) {
    const ms = await page.evaluate(text => {
      const start = performance.now();
      parseScript(text, 'caps.txt');
      return performance.now() - start;
    }, Array(3000).fill(row).join('\n'));
    assert.ok(ms < 2000, `${row}: ${Math.round(ms)} ms`);
  }
});

test('a file read after moving to another production is not imported there', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await page.click('#btn-import-new');
  await page.evaluate(() => {
    const read = File.prototype.arrayBuffer;
    File.prototype.arrayBuffer = async function () { await new Promise(r => setTimeout(r, 1000)); return read.call(this); };
  });
  await page.setInputFiles('#file-input', { name: 's.txt', mimeType: 'text/plain', buffer: Buffer.from('ANNA. Hello.') });
  await page.click('#btn-switch-production-import');
  await page.waitForSelector('.production-item');
  await page.waitForTimeout(1300);
  assert.equal(await page.isVisible('#production-screen'), true);
  assert.equal(await page.evaluate(() => scriptLines.length), 0);
});

// ── A server that does not answer ──────────────────────

/// Requests that match get no answer until the returned function is called.
function hold(server, matches) {
  const handle = server.handle;
  let release;
  const released = new Promise(r => { release = r; });
  server.handle = async function (request, state) {
    if (matches(request)) await released;
    return handle.call(this, request, state);
  };
  return () => { server.handle = handle; release(); };
}
const isSave = request => request.name === 'replace_script';

/// Edits a line, then loads the saved script while its download takes longer
/// than the pause before a save.
async function loadOverEdit(server, page) {
  await openPlay(page);
  await retype(page, 0, 'Not meant for the cast');
  await page.click('[data-nav=script]');
  await page.evaluate(() => showImportScreen());
  const release = hold(server, r => r.kind === 'query');
  await page.click('#btn-load-cloud');
  assert.match(page.dialogs.at(-1), /Load the saved script anyway/);
  await page.waitForTimeout(6000);
  return release;
}

testBoth('edits given up for the saved script never reach the cast', async server => {
  const page = await visit(server);
  const release = await loadOverEdit(server, page);
  release();
  await waitForToast(page, 'Loaded 40 lines');
  await page.waitForTimeout(6000);
  assert.deepEqual(server.writes, []);
  assert.equal(await lineText(page, 0), 'Line 0 spoken in full');
  // They are one Undo away, and count again from there.
  await page.click('#btn-undo');
  await waitForSaved(page);
  assert.equal(server.line(PLAY, 0).line_text, 'Not meant for the cast');
});

test('edits are saved after all when the saved script cannot be loaded', async () => {
  const server = new Server();
  const page = await visit(server);
  const release = await loadOverEdit(server, page);
  server.offline = true;
  release();
  await page.waitForFunction(() => !document.getElementById('busy').classList.contains('open'));
  assert.deepEqual(server.writes, []);
  server.offline = false;
  await until(() => server.writes.length);
  assert.equal(server.line(PLAY, 0).line_text, 'Not meant for the cast');
});

test('waiting for a save when leaving can be stopped', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await retype(page, 0, 'Slow save');
  const release = hold(server, isSave);
  await page.click('#btn-switch-production-editor');
  await page.click('text=Stay on this page');
  assert.equal(await page.isVisible('#busy'), false);
  assert.equal(await lineText(page, 0), 'Slow save');
  assert.deepEqual(page.dialogs, []);
  release();
  await waitForSaved(page);
  assert.equal(server.line(PLAY, 0).line_text, 'Slow save');

  // From then on its questions wait, like those of any save in the background.
  const other = await visit(server);
  await openPlay(other);
  await retype(other, 5, 'From the other laptop');
  await save(other);
  await retype(page, 1, 'Slow too');
  const releaseAgain = hold(server, isSave);
  await page.click('#btn-switch-production-editor');
  await page.click('text=Stay on this page');
  await typeInto(page, 2, 'Half a');
  releaseAgain();
  await page.waitForTimeout(1500);
  await page.keyboard.type(' sentence');
  assert.equal((await typingState(page)).text, 'Half a sentence');
  await page.keyboard.press('Enter');
  await page.waitForSelector('text=This script was changed somewhere else');
});

test('the Save button also saves the line being typed', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await typeInto(page, 0, 'Not finished');
  await page.evaluate(() => document.getElementById('btn-save-cloud').click()); // leaves the cursor where it is
  await waitForSaved(page);
  assert.equal(server.line(PLAY, 0).line_text, 'Not finished');
});

test('a request without an answer ends after a minute', async () => {
  const page = await visit(new Server());
  await page.waitForSelector('.production-item');
  await page.clock.install();
  await page.evaluate(() => {
    window.fetch = (_, { signal }) => new Promise((_, reject) => signal.addEventListener('abort', () => reject(signal.reason)));
    window.__clientOptions.global.fetch('https://x.example', {}).catch(e => { window.__ended = explain(e, "Couldn't save."); });
  });
  await page.clock.runFor(50000);
  assert.equal(await page.evaluate(() => window.__ended), undefined);
  await page.clock.runFor(20000);
  assert.equal(await page.evaluate(() => window.__ended), "Couldn't save. Check your internet connection.");

  // 3,000 lines on a slow connection get longer, but not forever.
  await page.evaluate(() => {
    window.__ended = undefined;
    window.__clientOptions.global.fetch('https://x.example', { body: 'x'.repeat(1200000) }).catch(e => { window.__ended = explain(e, "Couldn't save."); });
  });
  await page.clock.runFor(150000);
  assert.equal(await page.evaluate(() => window.__ended), undefined);
  await page.clock.runFor(40000);
  assert.equal(await page.evaluate(() => window.__ended), "Couldn't save. Check your internet connection.");
});

test('the keyboard cannot open a second production behind the first', async () => {
  const server = new Server();
  const page = await visit(server);
  await page.waitForSelector('.production-item');
  const release = hold(server, r => JSON.stringify(r).includes(OTHER_PLAY));
  server.delay = 60;
  await page.focus('.production-item:has-text("Hamlet")');
  await page.keyboard.press('Enter');
  await page.waitForSelector('#busy.open');
  await page.keyboard.press('Tab');
  await page.keyboard.press('Enter');
  await page.waitForSelector('#editor-screen', { state: 'visible' });
  release();
  await page.waitForTimeout(600);
  assert.equal(await page.evaluate(() => currentProductionTitle), 'Hamlet');
  // The same from code: only the last one asked for is shown.
  const late = hold(server, r => JSON.stringify(r).includes(OTHER_PLAY));
  await page.evaluate(([a, b]) => { selectProduction(a); setTimeout(() => selectProduction(b), 20); }, [OTHER_PLAY, PLAY]);
  await page.waitForFunction(() => currentProductionTitle === 'Hamlet');
  late();
  await page.waitForTimeout(600);
  assert.equal(await page.evaluate(() => currentProductionTitle), 'Hamlet');
});

// ── Messages ───────────────────────────────────────────

test('a session that ended is not blamed on another tab', async () => {
  const page = await visit(new Server());
  await openPlay(page);
  await page.evaluate(() => window.__fromOtherTab('SIGNED_OUT', null));
  await page.waitForSelector('text=You were signed out');
  assert.doesNotMatch(await page.textContent('#choice-message'), /signed out in another tab/);
});

testBoth('the name typed when taking a part is kept', async server => {
  server.addMember(null, 'HAMLET', null);
  server.addMember(null, 'OPHELIA', 'Olga');
  for (const [part, name] of [['HAMLET', 'Ann Actor'], ['OPHELIA', 'Olga']]) {
    const page = await visit(server, { user: ACTOR });
    await page.fill('#join-code-input', 'ABC234');
    await page.click('#btn-join-production');
    await page.click(`.join-char-item:has-text("${part}")`);
    await page.fill('#join-name', 'Ann Actor');
    await page.click('#btn-join-confirm');
    await page.waitForSelector('#editor-screen', { state: 'visible' });
    // A name the director wrote stays.
    assert.equal(server.cast_members.find(m => m.character_name === part).display_name, name);
  }
});

test('Ctrl+S saves the line being typed, and typing goes on', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await typeInto(page, 1, 'Half a sentence');
  for (let i = 0; i < 4; i++) await page.keyboard.press('ArrowLeft');
  await page.evaluate(() => addEventListener('keydown', e => {
    if (e.key === 's') setTimeout(() => { window.__prevented = e.defaultPrevented; });
  }, true));
  await save(page);
  await page.waitForFunction(() => window.__prevented !== undefined);
  assert.equal(await page.evaluate(() => window.__prevented), true);
  assert.equal(server.line(PLAY, 1).line_text, 'Half a sentence');
  assert.deepEqual(await typingState(page), { text: 'Half a sentence', editable: true, caret: 11, row: 1 });
  // Also from the search box.
  await page.keyboard.press('Enter');
  await retype(page, 2, 'Another');
  await page.click('#search-box');
  await save(page);
  assert.equal(server.line(PLAY, 2).line_text, 'Another');
});

// ── Saving: what had no test ───────────────────────────

testBoth('a save that failed is tried again by itself', async server => {
  const page = await visit(server);
  await openPlay(page);
  await page.clock.install();
  await retype(page, 0, 'Written on a train');
  server.offline = true;
  await page.clock.runFor(6000);
  await waitForToast(page, "Couldn't save");
  server.offline = false;
  await page.clock.runFor(20000);
  await page.evaluate(() => 0);
  assert.deepEqual(server.writes, []); // not at once
  await page.clock.runFor(12000);
  await waitForSaved(page);
  assert.equal(server.line(PLAY, 0).line_text, 'Written on a train');
});

testBoth('a save waits for the one that is running', async server => {
  const page = await visit(server);
  await openPlay(page);
  await retype(page, 0, 'First');
  const release = hold(server, isSave);
  let sent = 0;
  const handle = server.handle;
  server.handle = function (request, state) { if (isSave(request)) sent++; return handle.call(this, request, state); };
  await page.keyboard.press('Control+s');
  await until(() => sent);
  await retype(page, 1, 'Second');
  await page.click('#btn-switch-production-editor');
  await page.waitForTimeout(400);
  assert.equal(sent, 1);
  release();
  await page.waitForSelector('#production-screen', { state: 'visible' });
  assert.deepEqual(page.dialogs, []);
  assert.deepEqual(server.writes, ['replace_script Hamlet', 'replace_script Hamlet']);
  assert.deepEqual([0, 1].map(i => server.line(PLAY, i).line_text), ['First', 'Second']);
});

test('closing the page warns about edits, also in a line being typed', async () => {
  const server = new Server();
  const warned = async page => {
    page.removeAllListeners('dialog');
    const dialog = page.waitForEvent('dialog', { timeout: 1500 }).catch(() => null);
    page.close({ runBeforeUnload: true });
    const asked = await dialog;
    await asked?.dismiss();
    return asked?.type();
  };
  const page = await visit(server);
  await openPlay(page);
  await typeInto(page, 0, 'Half');
  assert.equal(await warned(page), 'beforeunload');
  await page.keyboard.press('Enter');
  assert.equal(await warned(page), 'beforeunload');
  await save(page);
  assert.equal(await warned(page), undefined);
});

testBoth('a script that is saved elsewhere while it loads is read again', async server => {
  const page = await visit(server);
  const query = server.query;
  let changes = 1;
  server.query = function (request, user) {
    const rows = query.call(this, request, user);
    if (request.table === 'script_scenes' && changes > 0) {
      changes--;
      this.line(PLAY, 0).line_text = 'Saved while loading';
      this.production(PLAY).script_revision = randomUUID();
    }
    return rows;
  };
  await openPlay(page);
  assert.equal(await lineText(page, 0), 'Saved while loading');
  await retype(page, 1, 'And edited'); // on the version just read
  await save(page);

  changes = Infinity;
  const other = await visit(server);
  await other.click('.production-item:has-text("Hamlet")');
  await waitForToast(other, 'being saved on another device');
  assert.equal(await other.isVisible('#editor-screen'), false);
});

testBoth('a save that stored a different number of lines is not called saved', async server => {
  const page = await visit(server);
  await openPlay(page);
  await retype(page, 0, 'Counted');
  const replace = server.replace_script;
  server.replace_script = function (...args) { const result = replace.apply(this, args); return { ...result, line_count: result.line_count - 1 }; };
  await page.keyboard.press('Control+s');
  await waitForToast(page, "Couldn't save");
  assert.equal(await page.evaluate(() => isDirty), true);
  assert.equal(await page.locator('#save-indicator.saved').count(), 0);
});

// ── Round 4: found by the second review ────────────────

test('sign-in data in the query is never used', async () => {
  // Every name that supabase-js 2.121.0 reads (parseParametersFromURL).
  const names = ['access_token', 'refresh_token', 'expires_in', 'expires_at', 'token_type', 'type',
    'provider_token', 'provider_refresh_token', 'code', 'sb_flow_id', 'error', 'error_code', 'error_description'];
  const page = await visit(new Server(), {
    search: `?production=${PLAY}&${names.map(n => `${n}=${n === 'access_token' ? token(ACTOR) : 'x'}`).join('&')}`, storage: SESSION,
  });
  await page.waitForSelector('#editor-screen', { state: 'visible' });
  assert.equal(await page.evaluate(() => window.__addressRead), `${SITE}?production=${PLAY}`);

  // A real link in the fragment still works next to it.
  const reset = await visit(new Server(), {
    user: null, recovery: DIRECTOR, storage: SESSION,
    search: `${RESET}&access_token=${token(ACTOR)}#access_token=${token(DIRECTOR)}&type=recovery`,
  });
  await reset.waitForSelector('#reset-form', { state: 'visible' });
  assert.equal(await reset.evaluate(() => window.__addressRead), `${SITE}${RESET}#access_token=${token(DIRECTOR)}&type=recovery`);

  // Of two in the fragment, supabase-js takes the last one.
  const twice = await visit(new Server(), {
    search: `#access_token=${token(DIRECTOR)}&access_token=${token(ACTOR)}&type=magiclink`, storage: SESSION,
  });
  await twice.waitForSelector('text=This link signs in someone else');
});

test('spaces and the cursor survive saving and redrawing while typing', async () => {
  const server = new Server();
  const page = await visit(server);
  await openPlay(page);
  await typeInto(page, 1, 'To be ');
  await save(page);
  assert.equal(server.line(PLAY, 1).line_text, 'To be');
  await page.keyboard.type('or not ');
  await page.evaluate(() => render()); // such as when a recording ends
  await page.keyboard.type('to be ');
  await page.keyboard.press('Enter');
  assert.equal(await lineText(page, 1), 'To be or not to be');
  await save(page);
  assert.equal(server.line(PLAY, 1).line_text, 'To be or not to be');

  for (const interrupt of [() => save(page), () => page.evaluate(() => render())]) {
    await typeInto(page, 2, '  Alas poor');
    for (let i = 0; i < 4; i++) await page.keyboard.press('ArrowLeft');
    await interrupt();
    await page.keyboard.type('X');
    await page.keyboard.press('Enter');
    assert.equal(await lineText(page, 2), 'Alas Xpoor');
  }

  // Escape goes back to what was saved, not to before.
  await typeInto(page, 3, 'Saved');
  await save(page);
  await page.keyboard.type(' and more');
  await page.keyboard.press('Escape');
  assert.equal(await lineText(page, 3), 'Saved');
  assert.equal(await page.evaluate(() => scriptLines[3].text), 'Saved');
});

test('undoing a merge gives back the part of someone who played both', async () => {
  for (const lost of [false, true]) {
    const server = new Server();
    server.addMember(ACTOR, 'HAMLET', 'Ann Actor');
    Object.assign(server.addMember(ACTOR, 'OPHELIA', 'Ann Actor'), { contact_info: 'ann@example.com' });
    server.addMember({ id: randomUUID() }, 'OPHELIA', 'Olga');
    const cast = () => server.cast_members.map(m => `${m.character_name} ${m.display_name}${m.user_id ? '' : ' (invited)'}`).sort();
    const page = await visit(server, { answer: m => m.startsWith('Character to merge') ? 'HAMLET' : m.startsWith('Merge "') ? 'OPHELIA' : true });
    await openPlay(page);
    await page.click('#btn-merge-chars');
    await saveWithCast(page);
    assert.deepEqual(cast(), ['OPHELIA Ann Actor', 'OPHELIA Olga']);
    await page.click('#btn-undo');
    if (lost) loseCastReply(server, 'create_cast_invitation');
    await page.keyboard.press('Control+s');
    if (lost) {
      await waitForToast(page, 'cast still has the old name');
      await page.keyboard.press('Control+s');
    }
    await waitForToast(page, 'Ann Actor has lost the part OPHELIA');
    assert.deepEqual(cast(), ['HAMLET Ann Actor', 'OPHELIA Ann Actor (invited)', 'OPHELIA Olga']);
    assert.equal(server.cast_members.find(m => !m.user_id).contact_info, 'ann@example.com');
  }
});

/// The next call of a function, or change of the cast, arrives without an answer.
function loseCastReply(server, name) {
  const handle = server[name];
  server[name] = function (...args) {
    const result = handle.apply(this, args);
    if (name === 'query' && args[0].op !== 'update') return result;
    server[name] = handle;
    fail('TypeError: Failed to fetch', '');
  };
}

testBoth('a cast rename whose answer was lost can still be undone', async server => {
  const parts = () => server.cast_members.map(m => m.character_name);
  server.addMember(ACTOR, 'HAMLET', 'Ann Actor');
  const page = await visit(server, { answer: renaming('HAMLET', 'Prince') });
  await openPlay(page);
  for (const retry of [true, false]) {
    await page.click('#btn-rename-char');
    loseCastReply(server, 'query');
    await page.keyboard.press('Control+s');
    await waitForToast(page, 'cast still has the old name');
    assert.deepEqual(parts(), ['PRINCE']);
    if (retry) {
      await page.keyboard.press('Control+s');
      await waitForToast(page, 'The cast is up to date');
    }
    await page.click('#btn-undo');
    await saveWithCast(page);
    assert.deepEqual(parts(), ['HAMLET']);
  }
});

testBoth('importing the file from before a rename or a merge takes the cast back too', async server => {
  const parts = () => server.cast_members.map(m => m.character_name);
  server.addMember(ACTOR, 'HAMLET', 'Ann Actor');
  const original = asText(server.lines(PLAY));
  let into = 'Ham';
  const page = await visit(server, { answer: m => m.startsWith('Rename "') ? into : m.startsWith('Character to') ? from() : true });
  const from = () => into === 'Prince' ? 'HAM' : 'HAMLET';
  await openPlay(page);
  const rename = async name => { into = name; await page.click('#btn-rename-char'); };

  await rename('Ham');
  await saveWithCast(page);
  await rename('Prince');
  await saveWithCast(page);
  assert.deepEqual(parts(), ['PRINCE']);
  await importText(page, asText(server.lines(PLAY))); // the renamed script changes nothing
  await saveWithCast(page);
  assert.deepEqual(parts(), ['PRINCE']);
  await importText(page, original);
  await saveWithCast(page);
  assert.equal(server.line(PLAY, 0).character, 'HAMLET');
  assert.deepEqual(parts(), ['HAMLET']);

  await rename('Ophelia'); // there already, so this merges the two
  await saveWithCast(page);
  assert.deepEqual(parts(), ['OPHELIA']);
  await importText(page, original);
  await saveWithCast(page);
  assert.deepEqual(parts(), ['HAMLET']);
});

testBoth('a new act in a file without scene marks gets a scene of its own', async server => {
  const before = sceneNotes(server);
  const page = await visit(server);
  await openPlay(page);
  const added = Array.from({ length: 60 }, (_, i) => `OPHELIA. Words of the third act, number ${i}`).join('\n\n');
  await importText(page, `${asText(server.lines(PLAY))}\n\nACT III\n\n${added}`);
  await save(page);
  assert.deepEqual(sceneNotes(server).slice(0, 3), before);
  assert.deepEqual(server.scenes(PLAY).slice(3).map(s => s.act), ['ACT III']);
  const lines = server.lines(PLAY);
  assert.deepEqual([39, 40, 41, 100].map(i => lines[i].act), ['ACT II', 'ACT III', 'ACT III', 'ACT III']);

  // Our own export has the headings of its acts, and nothing is new in it.
  await importText(page, lines.map(l => l.character ? `${l.character}. ${l.line_text}` : l.line_text).join('\n\n'));
  const scenes = sceneNotes(server);
  await save(page);
  assert.deepEqual(sceneNotes(server), scenes);

  // A new act in front of known ones leaves those alone.
  await importText(page, `ACT IV\n\nOPHELIA. A new beginning.\n\nACT III\n\n${added}`);
  await save(page);
  assert.deepEqual(sceneNotes(server).at(-1), scenes.at(-1));
  assert.equal(server.lines(PLAY)[1].act, 'ACT IV');
});

test('replacing a long script by a different one is quick', async () => {
  const page = await visit(new Server());
  await openPlay(page);
  const [ms, tries] = await page.evaluate(() => {
    const words = n => Array.from({ length: 12 }, (_, i) => `w${(n * 7919 + i * 104729) % 15013}`).join(' ');
    const script = start => Array.from({ length: 3000 }, (_, i) => ({
      id: `${start}-${i}`, lineType: 'dialogue', character: `C${i % 4}`, text: words(start + i), multiCharacters: [],
    }));
    savedLines = script(0);
    scriptLines = structuredClone(savedLines);
    scriptLines[5].text = 'Changed since the last save, so it is tried on its own';
    const imported = script(5000);
    imported[7] = { ...imported[7], character: 'C1', text: 'Changed since the last save, so it is tried on its own' };
    const match = matchLineIds;
    const counts = [];
    window.matchLineIds = (before, after) => { counts.push(before.length); return match(before, after); };
    const start = performance.now();
    const result = withKnownLineIds(imported);
    return [performance.now() - start, [counts, result[7].id]];
  });
  assert.deepEqual(tries, [[3000, 1], '0-5']); // lines tried once are not tried again
  assert.ok(ms < 2000, `${Math.round(ms)} ms`);
});

test('corrected lines are found the same way as by comparing all of them', async () => {
  const page = await visit(new Server());
  const differences = await page.evaluate(() => {
    let seed = 1;
    const random = n => { seed = (seed * 48271) % 2147483647; return seed % n; };
    const isCorrection = (a, b) => {
      if (a.lineType !== b.lineType || normalizeWords(a.character) !== normalizeWords(b.character)) return false;
      const left = normalizeWords(a.text).split(' ');
      const right = normalizeWords(b.text).split(' ');
      if (left.length < 4 || right.length < 4) return false;
      const rest = [...left];
      const shared = right.filter(w => rest.includes(w) && rest.splice(rest.indexOf(w), 1)).length;
      return 2 * shared / (left.length + right.length) >= 0.7;
    };
    const line = vocabulary => ({
      lineType: random(9) ? 'dialogue' : 'song', character: `C${random(3)}`,
      text: Array.from({ length: 1 + random(14) }, () => `w${random(vocabulary)}`).join(' '),
    });
    let [found, wrong] = [0, 0];
    for (let round = 0; round < 400; round++) {
      const vocabulary = 3 + random(40);
      const previous = Array.from({ length: 1 + random(30) }, () => line(vocabulary));
      const used = previous.map(() => random(4) === 0);
      const correctedBy = findCorrections(previous);
      for (let i = 0; i < 20; i++) {
        const other = { ...previous[random(previous.length)] };
        const words = other.text.split(' ');
        for (let k = random(4); k > 0; k--) words[random(words.length)] = `w${random(vocabulary)}`;
        other.text = words.join(' ');
        const start = random(previous.length);
        const end = start + random(previous.length - start + 1);
        const expected = previous.findIndex((l, k) => k >= start && k < end && !used[k] && isCorrection(l, other));
        if (expected >= 0) found++;
        if (correctedBy(other, start, end, used) !== expected) wrong++;
      }
    }
    return [found > 1000, wrong];
  });
  assert.deepEqual(differences, [true, 0]);
});

test('one cast change at a time, and leaving waits for it', async () => {
  const server = new Server();
  server.addMember(ACTOR, 'HAMLET', 'Ann Actor');
  const page = await visit(server, { answer: renaming('HAMLET', 'Prince') });
  await openPlay(page);
  await page.click('#btn-rename-char');
  const handle = server.handle;
  let refusals = 1;
  server.handle = function (request, state) {
    if (request.op === 'update' && refusals-- > 0) return { data: null, error: { message: 'TypeError: Failed to fetch' } };
    return handle.call(this, request, state);
  };
  await page.keyboard.press('Control+s');
  await waitForToast(page, 'cast still has the old name');
  let updates = 0;
  const refused = server.handle;
  server.handle = function (request, state) { if (request.op === 'update') updates++; return refused.call(this, request, state); };
  const release = hold(server, r => r.op === 'update');
  await page.keyboard.press('Control+s');
  await page.keyboard.press('Control+s');
  await page.click('#btn-switch-production-editor');
  await page.waitForTimeout(400);
  assert.equal(await page.isVisible('#editor-screen'), true);
  release();
  await page.waitForSelector('#production-screen', { state: 'visible' });
  assert.equal(server.cast_members[0].character_name, 'PRINCE');
  assert.equal(updates, 1);
});

test('signing in before the page is complete says what is wrong', async () => {
  const page = await visit(new Server(), { user: null, offline: true });
  await page.fill('#auth-email', DIRECTOR.email);
  await page.fill('#auth-password', 'long enough password');
  await page.click('#auth-submit');
  assert.match(await page.textContent('#auth-error'), /hasn't loaded completely/);
  await page.click('text=Forgot password');
  assert.match(await page.textContent('#auth-error'), /hasn't loaded completely/);
});

// ── Round 5: acts, names and composing ─────────────────

/// The play with a heading line for each act, as an import makes them.
function addHeadings(server) {
  const heading = (n, act, scene) => ({ ...server.line(PLAY, 0), id: `10000000-2222-4000-8000-00000000000${n}`,
    character: '', line_text: act, line_type: 'header', act, scene });
  const lines = server.lines(PLAY);
  const all = [heading(1, 'ACT I', 'SCENE 1'), ...lines.slice(0, 25), heading(2, 'ACT II', 'SCENE 3'), ...lines.slice(25)]
    .map((line, order_index) => ({ ...line, order_index }));
  server.script_lines = server.script_lines.filter(l => l.production_id !== PLAY).concat(all);
  server.production(PLAY).script_line_count = all.length;
  [[0, 12], [13, 25], [26, 41]].forEach(([start_line_index, end_line_index], i) =>
    Object.assign(server.scenes(PLAY)[i], { start_line_index, end_line_index }));
}
const exported = server => server.lines(PLAY).map(l => l.character ? `${l.character}. ${l.line_text}` : l.line_text).join('\n\n');
const words = (act, n = 30) => Array.from({ length: n }, (_, i) => `OPHELIA. New words for ${act}, number ${i}`).join('\n\n');
{
  const RAMPARTS = ['ACT I', 'ACT I, The ramparts', 'Elsinore', 'Cold night'];
  const SECOND = ['ACT I', 'ACT I, SCENE 2', 'SCENE 2', ''];
  const CHAIRS = ['ACT II', 'ACT II, SCENE 3', 'SCENE 3', 'Two chairs'];
  const inAct = (act, [old, name, ...rest]) => [act, name.replace(old, act), ...rest];
  const newScene = (act, number) => [act, `${act}, Scene ${number}`, '', ''];
  const cutLines = (text, ...numbers) => numbers.reduce((t, n) => t.replace(new RegExp(`\\w+\\. Line ${n} [^\\n]*(\\n\\n|$)`), ''), text);

  for (const [name, edit, expected] of [
    ['our own export', t => t, [[0, 12, RAMPARTS], [13, 25, SECOND], [26, 41, CHAIRS]]],
    ['one heading corrected', t => t.replace('ACT I\n', 'ACT I - THE RAMPARTS\n'),
      [[0, 12, inAct('ACT I - THE RAMPARTS', RAMPARTS)], [13, 25, inAct('ACT I - THE RAMPARTS', SECOND)], [26, 41, CHAIRS]]],
    ['all headings changed', t => t.replace('ACT II\n', 'ACT 2\n').replace('ACT I\n', 'ACT 1\n'),
      [[0, 12, inAct('ACT 1', RAMPARTS)], [13, 25, inAct('ACT 1', SECOND)], [26, 41, inAct('ACT 2', CHAIRS)]]],
    ['a heading corrected and many lines added', t => t.replace('ACT II\n', 'ACT 2\n').replace(/$/, `\n\n${words('ACT 2')}`),
      [[0, 12, RAMPARTS], [13, 25, SECOND], [26, 41, inAct('ACT 2', CHAIRS)], [42, 71, newScene('ACT 2', 4)]]],
    ['a heading added between two scenes', t => t.replace('HAMLET. Line 12 ', 'ACT IB\n\nHAMLET. Line 12 '),
      [[0, 12, RAMPARTS], [13, 26, inAct('ACT IB', SECOND)], [27, 42, CHAIRS]]],
    ['a heading added inside a scene', t => t.replace('HAMLET. Line 6 ', 'ACT IB\n\nHAMLET. Line 6 '),
      [[0, 6, RAMPARTS], [7, 13, inAct('ACT IB', RAMPARTS)], [14, 26, inAct('ACT IB', SECOND)], [27, 42, CHAIRS]]],
    ['a missing heading added and the next one renumbered',
      t => t.replace('ACT II\n', 'ACT III\n').replace('HAMLET. Line 6 ', 'ACT II\n\nHAMLET. Line 6 '),
      [[0, 6, RAMPARTS], [7, 13, inAct('ACT II', RAMPARTS)], [14, 26, inAct('ACT II', SECOND)], [27, 42, inAct('ACT III', CHAIRS)]]],
    ['a new act at the start', t => `ACT V\n\n${words('ACT V')}\n\n${t}`,
      [[0, 30, newScene('ACT V', 1)], [31, 43, RAMPARTS], [44, 56, SECOND], [57, 72, CHAIRS]]],
    ['a new act in the middle', t => t.replace('ACT II\n', `ACT V\n\n${words('ACT V')}\n\nACT II\n`),
      [[0, 12, RAMPARTS], [13, 25, SECOND], [26, 56, newScene('ACT V', 3)], [57, 72, CHAIRS]]],
    ['a new act at the end', t => `${t}\n\nACT V\n\n${words('ACT V')}`,
      [[0, 12, RAMPARTS], [13, 25, SECOND], [26, 41, CHAIRS], [42, 72, newScene('ACT V', 4)]]],
    ['a short new act', t => `${t}\n\nACT V\n\n${words('ACT V', 2)}`,
      [[0, 12, RAMPARTS], [13, 25, SECOND], [26, 41, CHAIRS], [42, 44, newScene('ACT V', 4)]]],
    ['a new act with a few lines from others',
      t => `${cutLines(t, 3, 4, 39)}\n\nACT V\n\nHAMLET. Line 39 spoken in full\n\n${words('ACT V', 10)}\n\nHAMLET. Line 3 spoken in full\n\nOPHELIA. Line 4 spoken in full\n\n${words('the end', 10)}`,
      [[0, 10, RAMPARTS], [11, 23, SECOND], [24, 38, CHAIRS], [39, 62, newScene('ACT V', 4)]]],
    ['a new act with a whole scene from another', t => {
      const scene = t.slice(t.indexOf('HAMLET. Line 12 '), t.indexOf('ACT II\n'));
      return `${t.replace(scene, '')}\n\nACT V\n\n${words('ACT V')}\n\n${scene}`;
    }, [[0, 12, RAMPARTS], [13, 28, CHAIRS], [29, 59, newScene('ACT V', 3)], [60, 72, inAct('ACT V', SECOND)]]],
    ['two acts swapped', t => {
      const second = t.indexOf('ACT II\n');
      return `${t.slice(second)}\n\n${t.slice(0, second)}`;
    }, [[0, 15, CHAIRS], [16, 28, RAMPARTS], [29, 41, SECOND]]],
  ]) {
    test(`scenes after importing: ${name}`, async () => {
      const server = new Server();
      addHeadings(server);
      const page = await visit(server);
      await openPlay(page);
      await importText(page, edit(exported(server)));
      await save(page);
      assert.deepEqual(server.scenes(PLAY).map(s =>
        [s.start_line_index, s.end_line_index, [s.act, s.scene_name, s.location, s.description]]), expected);
      // The act on each line is that of its scene.
      for (const s of server.scenes(PLAY)) {
        for (const line of server.lines(PLAY).slice(s.start_line_index, s.end_line_index + 1)) assert.equal(line.act, s.act);
      }
    });
  }
}

testBoth('after swapping two names, importing the same script leaves the cast alone', async server => {
  server.addMember(ACTOR, 'HAMLET', 'Ann Actor');
  server.addMember({ id: randomUUID() }, 'OPHELIA', 'Olga');
  const parts = () => server.cast_members.map(m => m.character_name);
  const original = asText(server.lines(PLAY));
  const page = await visit(server);
  await openPlay(page);
  const rename = steps => page.evaluate(steps => steps.forEach(([from, into]) => giveAllLines(from, into)), steps);
  await rename([['HAMLET', 'X'], ['OPHELIA', 'HAMLET'], ['X', 'OPHELIA']]);
  await saveWithCast(page);
  assert.deepEqual(parts(), ['OPHELIA', 'HAMLET']);
  await importText(page, asText(server.lines(PLAY)));
  await saveWithCast(page);
  assert.deepEqual(parts(), ['OPHELIA', 'HAMLET']);

  // A name that went on to somebody else: the file from before takes both back.
  await rename([['HAMLET', 'X'], ['OPHELIA', 'HAMLET'], ['X', 'OPHELIA']]);
  await rename([['HAMLET', 'YORICK'], ['OPHELIA', 'HAMLET']]);
  await saveWithCast(page);
  assert.deepEqual(parts(), ['YORICK', 'HAMLET']);
  await importText(page, asText(server.lines(PLAY)));
  await saveWithCast(page);
  assert.deepEqual(parts(), ['YORICK', 'HAMLET']);
  await importText(page, original);
  await saveWithCast(page);
  assert.deepEqual(parts(), ['HAMLET', 'OPHELIA']);
});

testBoth('importing the original after an unsaved rename keeps who shares a line', async server => {
  const original = asText(server.lines(PLAY));
  const page = await visit(server);
  await openPlay(page);
  await page.evaluate(() => giveAllLines('HAMLET', 'PRINCE'));
  await importText(page, original);
  await save(page);
  assert.equal(server.line(PLAY, 5).character, 'HAMLET, OPHELIA');
  assert.deepEqual(server.line(PLAY, 5).multi_characters, ['HAMLET', 'OPHELIA']);
});

test('leaving warns while the cast has not been renamed', async () => {
  const server = new Server();
  server.addMember(ACTOR, 'HAMLET', 'Ann Actor');
  let leave = false;
  const page = await visit(server, { answer: m => m.includes('Leave anyway') ? leave : true });
  await openPlay(page);
  const unloadAsks = () => page.evaluate(() => {
    const event = new Event('beforeunload', { cancelable: true });
    window.dispatchEvent(event);
    return event.defaultPrevented;
  });
  const query = server.query;
  server.query = function (request, user) {
    if (request.op === 'update') fail('TypeError: Failed to fetch', '');
    return query.call(this, request, user);
  };
  await page.evaluate(() => giveAllLines('HAMLET', 'PRINCE'));
  await page.keyboard.press('Control+s');
  await waitForToast(page, 'cast still has the old name');
  assert.equal(await unloadAsks(), true);
  await page.click('#btn-switch-production-editor');
  await page.waitForTimeout(300);
  assert.equal(await page.isVisible('#editor-screen'), true);
  assert.equal(page.dialogs.filter(m => m.includes('Leave anyway')).length, 1);
  server.query = query;
  await page.keyboard.press('Control+s');
  await waitForToast(page, 'The cast is up to date');
  assert.equal(await unloadAsks(), false);
  await page.click('#btn-switch-production-editor');
  await page.waitForSelector('#production-screen', { state: 'visible' });
  assert.equal(page.dialogs.filter(m => m.includes('Leave anyway')).length, 1);
});

test('a redraw waits until an accent has been typed', async () => {
  const page = await visit(new Server());
  await openPlay(page);
  await typeInto(page, 1, 'Caf');
  const input = await page.context().newCDPSession(page);
  await input.send('Input.imeSetComposition', { text: '´', selectionStart: 1, selectionEnd: 1 });
  await page.evaluate(() => { scriptTitle = 'Drawn again'; render(); }); // such as when a recording ends
  await input.send('Input.insertText', { text: 'é' });
  await page.waitForFunction(() => document.getElementById('script-title').textContent === 'Drawn again');
  await page.keyboard.type(' noir');
  await page.keyboard.press('Enter');
  assert.equal(await lineText(page, 1), 'Café noir');
});

// ── Round 6: names in between, and characters after a heading ──

for (const [name, steps, exportedAfter, expected] of [
  ['renamed twice, file from in between', [['HAMLET', 'PRINCE'], ['PRINCE', 'DANE']], 1, ['PRINCE', 'OPHELIA']],
  ['renamed twice, file from before', [['HAMLET', 'PRINCE'], ['PRINCE', 'DANE']], 0, ['HAMLET', 'OPHELIA']],
  ['renamed twice, file from now', [['HAMLET', 'PRINCE'], ['PRINCE', 'DANE']], 2, ['DANE', 'OPHELIA']],
  ['renamed three times, file from after the second', [['HAMLET', 'YORICK'], ['YORICK', 'PRINCE'], ['PRINCE', 'DANE']], 2, ['PRINCE', 'OPHELIA']],
  ['renamed, then merged', [['HAMLET', 'PRINCE'], ['PRINCE', 'OPHELIA']], 1, ['PRINCE', 'OPHELIA']],
  ['merged, then renamed', [['HAMLET', 'OPHELIA'], ['OPHELIA', 'DANE']], 1, ['OPHELIA', 'OPHELIA']],
  ['merged, then renamed, file from before', [['HAMLET', 'OPHELIA'], ['OPHELIA', 'DANE']], 0, ['HAMLET', 'OPHELIA']],
  ['two people renamed', [['HAMLET', 'PRINCE'], ['OPHELIA', 'LADY']], 1, ['PRINCE', 'OPHELIA']],
  ['a name passed on', [['HAMLET', 'PRINCE'], ['OPHELIA', 'HAMLET']], 1, ['PRINCE', 'OPHELIA']],
  ['a name passed on, file from before', [['HAMLET', 'PRINCE'], ['OPHELIA', 'HAMLET']], 0, ['HAMLET', 'OPHELIA']],
]) {
  test(`the cast follows an imported file: ${name}`, async () => {
    for (const saveEach of [true, false]) {
      const server = new Server();
      server.addMember(ACTOR, 'HAMLET', 'Ann Actor');
      server.addMember({ id: randomUUID() }, 'OPHELIA', 'Olga');
      const page = await visit(server);
      await openPlay(page);
      const files = [];
      const exportScript = async () => files.push(await page.evaluate(() => scriptLines.map(l => `${l.character}. ${l.text}`).join('\n\n')));
      await exportScript();
      for (const [from, into] of steps) {
        await page.evaluate(([from, into]) => giveAllLines(from, into), [from, into]);
        if (saveEach) await saveWithCast(page);
        await exportScript();
      }
      await saveWithCast(page);
      await importText(page, files[exportedAfter]);
      await saveWithCast(page);
      assert.deepEqual(server.cast_members.map(m => m.character_name), expected, saveEach ? 'each saved' : 'saved at the end');
    }
  });
}

test('a character who speaks only right after headings is found', async () => {
  const page = await visit(new Server());
  await openPlay(page);
  for (const [end, gap] of [['\n', ' '], ['\r\n', ' '], ['\n', '\t'], ['\n', '\u00a0']]) {
    await importText(page, ['ACT I', '', 'CHORUS. Two households.', '', `LADY${gap}ANNE. Hello there.`, '', 'ACT II', 'SCENE II', '', 'CHORUS. Now old desire.', '',
      `LADY${gap}ANNE. Again we meet.`].join(end));
    assert.deepEqual(await page.evaluate(() => scriptLines.filter(l => l.lineType === 'dialogue').map(l => [l.character, l.text])), [
      ['CHORUS', 'Two households.'], [`LADY${gap}ANNE`, 'Hello there.'], ['CHORUS', 'Now old desire.'], [`LADY${gap}ANNE`, 'Again we meet.'],
    ]);
  }
});

// ── Run ────────────────────────────────────────────────

// Most of the time goes into waiting, so the cases are spread over a few
// processes. With part of a name as argument, only the cases with it run.
const PARTS = 4;

(async () => {
  const wanted = process.argv[2] || '';
  const part = process.env.WEB_EDITOR_TEST_PART;
  if (!wanted && !part) {
    const { spawn } = require('node:child_process');
    const codes = await Promise.all(Array.from({ length: PARTS }, (_, i) => new Promise(resolve =>
      spawn(process.execPath, [__filename], { stdio: 'inherit', env: { ...process.env, WEB_EDITOR_TEST_PART: String(i) } })
        .on('close', resolve))));
    if (codes.some(code => code !== 0)) process.exit(1);
    console.log(`✓ all ${tests.length} web editor tests passed`);
    return;
  }
  const chosen = tests.filter(([name], i) => part ? i % PARTS === Number(part) : name.includes(wanted));
  // Whatever a page asks for beyond the routes above, sockets included, goes to
  // a proxy that is not there. Nothing can reach the real server.
  browser = await chromium.launch({ proxy: { server: 'http://127.0.0.1:9', bypass: '<-loopback>' } });
  let failed = 0;
  for (const [name, run] of chosen) {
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
  if (!part) console.log(`✓ ${chosen.length} web editor test(s) passed`);
})();
