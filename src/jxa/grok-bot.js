// JXA automation for the Grok Bot desktop app on macOS. The counterpart of
// src/win/grok-bot.ps1 (same actions, same JSON), run by src/grok.js:
//
//   osascript -l JavaScript grok-bot.js <action> '<json args>'
//
// Prints one line of JSON: {"ok":true,"result":...} or {"ok":false,"error":"...","code":"..."}.
//
// The action "serve" keeps running instead and answers one request per line of
// stdin, {"action":"...","args":{...}}, with one line each on stdout: a caller
// that makes many requests keeps one process.
//
// It reads and drives the app through the macOS Accessibility API, the same way
// VoiceOver does, through System Events. The page's tree is read a level at a
// time (one Apple Event per property per level, not per element), then worked
// on as plain nodes shaped like the Windows script's: t (type), lt (role
// description), n (name), v (link address), k (children), up (parent).
//
// Background mode: the app keeps running hidden (Cmd-H, its Dock icon stays),
// started with Chromium switches that keep a hidden page rendering, so chats are
// read and written without it showing. The person bringing it up shows it; hiding
// or closing it hands it back. Nothing here takes the keyboard from the app the
// person is in.

ObjC.import('AppKit');
ObjC.import('ApplicationServices');

const se = Application('System Events');
let APP = 'Grok Bot';
let BUNDLE_ID = 'com.anysphere.sand';

// With these the page keeps running, and its tree up to date, while the app is
// hidden or covered.
const SWITCHES = ['--force-renderer-accessibility', '--disable-renderer-backgrounding', '--disable-background-timer-throttling', '--disable-backgrounding-occluded-windows'];

const MSG_RE = /^(.+) (\d{1,2}:\d{2}:\d{2}(?:\s?[AP]M)?)$/i;
const TIME_RE = /^\d{1,2}:\d{2}(?::\d{2})?(?:\s?[AP]M)?$/i;
const BULLET_RE = new RegExp('^\\s*(\\d+[.)]|[' + String.fromCharCode(0x2022, 0x25e6, 0x25aa, 0x2023, 0x2043) + '\\-])\\s*$');
const MIDDOT = String.fromCharCode(0xb7);
const NOT_BOTS = ['Toggle compact sidebar', 'Search', 'New Bot', 'New chat', 'Connect apps'];

// A definite answer (unknown Bot, no such choice): retrying will not help.
class Final extends Error { constructor(msg, code) { super(msg); this.code = code || 'error'; } }

// Set once a click or keystroke has reached the app: after that an action is
// never retried, so a flaky read cannot make it send the same message twice.
let committed = false;
// When the last action that clicked in the app ended: the app coming to the
// front soon after is its doing, later it is the person's.
let lastActionAt = 0;

const now = () => Date.now();
const sleep = s => delay(s);

function attr(el, name) {
  try { const v = el[name](); return v == null ? '' : String(v); } catch (e) { return ''; }
}
function axAttr(el, name) {
  try { const v = el.attributes.byName(name).value(); return v == null ? '' : String(v); } catch (e) { return ''; }
}

// ---- The app, its process and its window ----

function runningApp() {
  const byId = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(BUNDLE_ID);
  if (byId.count > 0) return byId.objectAtIndex(0);
  const all = $.NSWorkspace.sharedWorkspace.runningApplications;
  for (let i = 0; i < all.count; i++) {
    const app = all.objectAtIndex(i);
    if (ObjC.unwrap(app.localizedName) === APP) return app;
  }
  return null;
}

function appPath() {
  const ws = $.NSWorkspace.sharedWorkspace;
  const url = ws.URLForApplicationWithBundleIdentifier(BUNDLE_ID);
  if (url && !url.isNil()) return ObjC.unwrap(url.path);
  const p = ws.fullPathForApplication(APP);
  return p && !p.isNil() ? ObjC.unwrap(p) : null;
}

function proc() {
  const p = se.processes.byName(APP);
  if (!p.exists()) throw new Final(`${APP} is not running. Open the ${APP} app and try again.`, 'not_running');
  return p;
}

function win() {
  const p = proc();
  if (p.windows.length === 0) throw new Final(`${APP} has no open window. Open its window and try again.`, 'no_window');
  return p.windows[0];
}

const isHidden = () => { const a = runningApp(); return Boolean(a && a.hidden); };
const isFront = () => { const a = runningApp(); return Boolean(a && a.active); };

function frontApp() { return $.NSWorkspace.sharedWorkspace.frontmostApplication; }

// Gives the keyboard back to the app that had it, when this app took it.
function giveBack(prev) {
  const mine = runningApp();
  if (!prev || prev.isNil() || !mine) return;
  if (prev.processIdentifier === mine.processIdentifier) return;
  if (mine.active) prev.activateWithOptions($.NSApplicationActivateIgnoringOtherApps);
}

// Runs fn (a click in the app) and makes sure the person keeps the keyboard.
function keepFocus(fn) {
  const prev = frontApp();
  fn();
  for (let i = 0; i < 3; i++) {
    if (!isFront()) break;
    giveBack(prev);
    sleep(0.08);
  }
}

// Chromium builds the page's accessibility tree only when asked; Electron apps
// take AXManualAccessibility as that request.
function enableAccessibility() {
  const app = runningApp();
  if (!app) return;
  const el = $.AXUIElementCreateApplication(app.processIdentifier);
  $.AXUIElementSetAttributeValue(el, $('AXManualAccessibility'), $.NSNumber.numberWithBool(true));
}

// ---- One snapshot of the page, read a level at a time ----

const PROPS = ['role', 'roleDescription', 'name', 'description', 'value'];

function typeOf(role, rd) {
  if (rd === 'list item') return 'ListItem';
  switch (role) {
    case 'AXButton': case 'AXPopUpButton': case 'AXMenuButton': case 'AXCheckBox': return 'Button';
    case 'AXStaticText': return 'Text';
    case 'AXHeading': return 'Text';
    case 'AXLink': return 'Hyperlink';
    case 'AXList': return 'List';
    case 'AXTextArea': case 'AXTextField': return 'Edit';
    case 'AXImage': return 'Image';
    case 'AXWebArea': return 'Document';
    case 'AXRadioButton': return 'TabItem';
    case 'AXTabGroup': return 'Tab';
    default: return 'Group';
  }
}

function makeNode(vals, up, path) {
  const role = vals.role || '';
  const rd = String(vals.roleDescription || '').toLowerCase();
  const t = typeOf(role, rd);
  const text = t === 'Text' && role === 'AXStaticText';
  const name = text ? (vals.value || vals.name || vals.description) : (vals.name || vals.description || '');
  return { t, lt: role === 'AXHeading' ? 'heading' : rd, n: String(name == null ? '' : name), role, v: '', k: [], up, path };
}

// The specifier of a node, from the web area it was read under.
let rootSpec = null;
function specOf(node) {
  let s = rootSpec;
  for (const i of node.path) s = s.uiElements[i];
  return s;
}

function at(arr, path) {
  let a = arr;
  for (const i of path) { if (!Array.isArray(a)) return undefined; a = a[i]; }
  return a;
}

function webArea() {
  const w = win();
  // The web area is a few levels under the window: found by walking.
  const q = [[w, 0]];
  while (q.length) {
    const [el, d] = q.shift();
    if (attr(el, 'role') === 'AXWebArea') return el;
    if (d >= 10) continue;
    let kids = [];
    try { kids = el.uiElements(); } catch (e) {}
    for (const k of kids) q.push([k, d + 1]);
  }
  return null;
}

function snapshot() {
  const area = webArea();
  if (!area) return null;
  rootSpec = area;
  const root = makeNode({ role: 'AXWebArea', roleDescription: 'document', name: attr(area, 'name') }, null, []);
  let level = [root];
  let spec = area;
  for (let d = 0; d < 40 && level.length; d++) {
    spec = spec.uiElements;
    const vals = {};
    for (const p of PROPS) {
      try { vals[p] = spec[p](); } catch (e) { vals[p] = null; }
    }
    const next = [];
    for (const n of level) {
      const roles = at(vals.role, n.path);
      if (!Array.isArray(roles)) continue;
      for (let i = 0; i < roles.length; i++) {
        const v = {};
        for (const p of PROPS) { const a = at(vals[p], n.path); v[p] = Array.isArray(a) ? a[i] : null; }
        const kid = makeNode(v, n, n.path.concat([i]));
        n.k.push(kid);
        next.push(kid);
      }
    }
    level = next;
  }
  return root;
}

function page(snap) {
  if (!snap || snap.k.length === 0) {
    enableAccessibility();
    throw new Final(`macOS cannot read ${APP}'s window yet. Allow the app this runs in under System Settings, Privacy & Security, Accessibility, then try again.`, 'needs_relaunch');
  }
  return snap;
}

function find(node, pred) {
  const q = [node];
  while (q.length) { const x = q.shift(); if (pred(x)) return x; for (const k of x.k) q.push(k); }
  return null;
}
function findAll(node, pred) {
  const out = [], st = [node];
  while (st.length) { const x = st.pop(); if (pred(x)) out.push(x); for (let i = x.k.length - 1; i >= 0; i--) st.push(x.k[i]); }
  return out;
}
const textOf = node => findAll(node, x => x.t === 'Text' && x.n && x.k.length === 0).map(x => x.n);

function press(node) {
  committed = true;
  keepFocus(() => specOf(node).actions.byName('AXPress').perform());
}

// ---- The sidebar ----

function sidebar(doc) {
  const s = find(doc, x => x.n === 'Bot list') || find(doc, x => x.n === 'Bots' && x.t === 'Group');
  if (!s) {
    // A dialog (the app's settings) covers the sidebar: it is closed, and the
    // action tried again.
    const close = find(doc, x => x.t === 'Button' && x.n === 'Close dialog');
    if (close) { press(close); sleep(0.4); }
    throw new Error('Could not find the bot list in the sidebar');
  }
  return s;
}

// The Bots in the sidebar: name, folder, pinned, the start of the latest
// message, and what the app says about it (Main Bot, Working, Unread activity).
function bots(doc) {
  const side = sidebar(doc);
  const out = [];
  let folder = '';
  for (const b of findAll(side, x => x.t === 'Button' && x.n)) {
    if (NOT_BOTS.includes(b.n)) continue;
    if (b.lt === 'sortable') { folder = b.n; continue; }
    const inItem = b.up && b.up.t === 'ListItem';
    const pinned = b.up && b.up.n === 'Pinned Bots';
    if (!inItem && !pinned) {
      const sib = (b.up ? b.up.k : []).find(x => x !== b && find(x, y => y.t === 'List'));
      if (sib) { folder = b.n; continue; }
    }
    const texts = textOf(b);
    const name = texts.length ? texts[0] : b.n.split(',')[0].trim();
    const preview = texts.length > 1 ? texts[1] : '';
    let status = '';
    if (b.n.length > name.length && b.n.startsWith(name)) status = b.n.slice(name.length).replace(/^[\s,]+|[\s,]+$/g, '');
    const tags = status.split(/,\s*/).filter(Boolean);
    const main = tags.includes('Main Bot') || Boolean(find(b, x => x.t === 'Image' && x.n === 'Main Bot'));
    out.push({ name, folder: pinned ? '' : folder, pinned: Boolean(pinned), preview, main, working: tags.includes('Working'),
      unread: tags.some(t => t.startsWith('Unread')), status: tags.filter(t => t !== 'Main Bot').join(', '), node: b });
  }
  if (!out.length) throw new Error('The bot list in the sidebar is empty');
  return out;
}

const mainArea = doc => find(doc, x => x.lt === 'main');

function current(doc) {
  const h = find(doc, x => x.lt === 'heading' && x.n);
  return h ? h.n : '';
}

function botNode(doc, want) {
  const list = bots(doc);
  const w = String(want).trim().toLowerCase();
  const hit = list.find(b => b.name.toLowerCase() === w) || list.find(b => b.name.toLowerCase().startsWith(w)) || list.find(b => b.name.toLowerCase().includes(w));
  if (!hit) throw new Final(`No bot named "${want}". Available: ${list.map(b => b.name).join(', ')}`, 'no_bot');
  return hit;
}

// Opens a Bot's chat when it is not the open one, and returns a fresh snapshot
// once its messages have replaced the last chat's.
function openBot(want) {
  let doc = page(snapshot());
  const hit = botNode(doc, want);
  if (current(doc) !== hit.name) {
    const before = groups(doc).map(g => g.label).join('|');
    press(hit.node);
    let seen = null;
    for (let i = 0; i < 80; i++) {
      sleep(0.06);
      doc = page(snapshot());
      if (current(doc) !== hit.name) continue;
      const nowLabels = groups(doc).map(g => g.label).join('|');
      if (nowLabels && nowLabels !== before && nowLabels === seen) break;
      if (!nowLabels && i > 15) break;
      seen = nowLabels;
    }
  }
  return { name: hit.name, doc };
}

// Opens prev again after a look at another chat, unless the app is hidden
// (nobody sees which chat is open then).
function restore(prev, nowName) {
  if (!prev || prev === nowName) return;
  try {
    if (isHidden()) return;
    press(botNode(page(snapshot()), prev).node);
  } catch (e) {}
}

// Notes the app shows over the chat: a plan that cannot send, a chat that
// would not load.
function notices(doc) {
  const m = mainArea(doc);
  if (!m) return [];
  return findAll(m, x => x.lt === 'note' || x.lt === 'alert').map(x => textOf(x).join(' ').trim()).filter(Boolean);
}

const transcript = doc => find(doc, x => x.n === 'Conversation transcript') || mainArea(doc);

// The messages the chat has rendered, oldest first: articles labelled
// "<sender> <time>", and the card groups that follow them.
function groups(doc) {
  const t = transcript(doc);
  if (!t) return [];
  let arts = findAll(t, x => x.lt === 'article' && MSG_RE.test(x.n) && !(x.up && x.up.lt === 'article'));
  if (!arts.length) arts = findAll(t, x => x.t !== 'Button' && x.t !== 'Text' && MSG_RE.test(x.n) && !x.n.startsWith('Message actions'));
  const out = arts.map(g => { const m = MSG_RE.exec(g.n); return { node: g, label: g.n, sender: m[1].replace(/^Message from /, ''), time: m[2], cards: [] }; });
  for (const x of findAll(t, y => /^Message actions for .* message at /.test(y.n))) {
    const when = x.n.replace(/^.* message at /, '').trim();
    for (let i = out.length - 1; i >= 0; i--) if (out[i].time === when) { out[i].cards.push(x); break; }
  }
  return out;
}

// ---- Messages as Markdown ----

// A chip in a line of text (a pull request, a file): a button among the
// paragraph's words, drawn in place as its label. Its name may end with the
// site it is on in brackets, which the app shows as an icon.
// A row of answer buttons (a question's choices) has more buttons than words.
const isChip = x => {
  if (!(x.t === 'Button' && x.n && x.up)) return false;
  const words = x.up.k.filter(k => k.t === 'Text' && k.lt !== 'time' && (k.n || k.k.length)).length;
  const buttons = x.up.k.filter(k => k.t === 'Button' && k.n).length;
  return words > 0 && buttons <= words;
};
const chipLabel = s => s.replace(/\s\([A-Z][\w .]{0,20}\)$/, '').trim();
const isInline = x => (x.t === 'Text' || x.t === 'Hyperlink' || isChip(x)) && x.lt !== 'heading' && x.lt !== 'time';
const skipNode = x => x.t === 'Image' || x.lt === 'time' || (x.t === 'Button' && /^(Copy|More actions|Message actions|Open post)/.test(x.n));

function linkOf(x) {
  if (!x.v) x.v = axAttr(specOf(x), 'AXURL');
  return /^https?:\/\//.test(x.v) ? x.v : '';
}

function inline(x) {
  if (skipNode(x)) return '';
  if (isChip(x)) return `**${chipLabel(x.n)}**`;
  if (x.t === 'Hyperlink') {
    let label = x.k.map(inline).join('').trim() || x.n;
    const url = linkOf(x);
    return url ? `[${label}](${url})` : label;
  }
  if (x.k.length) return x.k.map(inline).join('');
  if (BULLET_RE.test(x.n) || x.t === 'Button') return '';
  return x.n;
}

function blocks(x, out) {
  if (skipNode(x)) return;
  if (x.lt === 'heading') { out.push('### ' + inline(x).trim()); return; }
  if (x.t === 'List') {
    let n = 0, ordered = false;
    for (const li of x.k) {
      if (li.t !== 'ListItem') continue;
      n++;
      const first = li.k.find(k => k.t === 'Text');
      if (first && /^\s*\d+[.)]\s*$/.test(first.n)) ordered = true;
      const kids = li.k.filter(k => !(k.t === 'Text' && BULLET_RE.test(k.n)));
      const inl = kids.filter(isInline).map(inline).join('').trim();
      out.push(`${ordered ? n + '.' : '-'} ${inl}`);
      for (const k of kids.filter(k => !isInline(k))) {
        const sub = [];
        blocks(k, sub);
        for (const l of sub) out.push('    ' + l.replace(/\n/g, '\n    '));
      }
    }
    out.push('');
    return;
  }
  if (isInline(x)) { const t = inline(x).trim(); if (t) out.push(t, ''); return; }
  let run = '';
  for (const k of x.k) {
    if (isInline(k)) { run += inline(k); continue; }
    if (run.trim()) out.push(run.trim(), '');
    run = '';
    blocks(k, out);
  }
  if (run.trim()) out.push(run.trim(), '');
}

const tidy = s => s.replace(/(\n\s*){3,}/g, '\n\n').replace(/^((?:-|\d+\.) .*)\n\n(?=(?:-|\d+\.) )/gm, '$1\n').trim();

function markdownOf(x) { const lines = []; blocks(x, lines); return tidy(lines.join('\n')); }

// A card a message carries, as data: a post (author, handle, when, text, the
// link it shows, its counts), a draft reply, or any other card by its title.
function cardOf(region) {
  const open = find(region, x => x.t === 'Button' && x.n.startsWith('Open post by '));
  const card = { kind: 'card', title: region.n, text: '' };
  if (region.n.startsWith('Draft reply')) card.kind = 'draft';
  else if (region.n.startsWith('Replied to')) card.kind = 'replied';
  else if (open) card.kind = 'post';
  if (open) {
    card.author = textOf(open)[0] || '';
    card.verified = Boolean(find(open, x => x.t === 'Image' && x.n.startsWith('Verified')));
    const site = / on (\S+)$/.exec(open.n);
    if (site) card.site = site[1];
  }
  const line = region.k.filter(x => x.t === 'Text' && !x.k.length).map(x => x.n).join('');
  const handle = /@(\S+)/.exec(line);
  if (handle) card.handle = handle[1];
  const ago = new RegExp(MIDDOT + '\\s*(.+)$').exec(line);
  if (ago) card.ago = ago[1].trim();
  const parts = [];
  for (const b of region.k.filter(x => x.t === 'Group' && find(x, y => y.t === 'Text'))) {
    const t = b.k.map(k => (k.t === 'Button' || k.t === 'Text' ? k.n : textOf(k).join(''))).join('').trim();
    if (t && t !== card.author) parts.push(t);
  }
  card.text = parts.join('\n\n');
  const preview = region.k.find(x => x.t === 'Button' && x !== open && textOf(x).length >= 2);
  if (preview) { const tt = textOf(preview); card.link = { site: tt[0], title: tt[1] }; }
  const stats = findAll(region, x => x.t === 'Image' && /^\S+ (replies|reply|reposts|repost|likes|like|views|view)$/.test(x.n)).map(x => x.n);
  if (stats.length) card.stats = stats;
  if (!card.text && card.kind !== 'post') card.text = markdownOf(region);
  return card;
}

function parseGroup(g) {
  // A line the app puts in the chat for a message from another exchange
  // ("Message from" and a button that opens it): a notice, not a reply.
  const open = find(g.node, x => x.t === 'Button' && x.n.startsWith('Open exchange with '));
  if (open && find(g.node, x => x.t === 'Text' && x.n === 'Message from') && !find(g.node, x => x !== g.node && x.lt === 'article')) {
    return { sender: open.n.replace(/^Open exchange with /, ''), time: g.time, text: '', kind: 'relay' };
  }
  const inner = find(g.node, x => x !== g.node && x.lt === 'article');
  const root = inner || g.node;
  const parts = root.k.filter(p => !(p.k.length === 1 && p.k[0].t === 'Text' && p.k[0].n === g.sender) && !(p.t === 'Text' && (p.n === g.sender || TIME_RE.test(p.n))));
  const own = [];
  for (const p of parts) if (!(p.lt === 'region' || find(p, x => x.lt === 'region'))) blocks(p, own);
  let text = tidy(own.join('\n'));
  if (!inner) text = tidy(text.split('\n').filter(l => !TIME_RE.test(l.trim()) && l.trim() !== g.sender).join('\n'));
  const cards = [], seen = {};
  const regions = findAll(g.node, x => x.lt === 'region');
  for (const grp of g.cards) regions.push(...findAll(grp, x => x.lt === 'region'));
  for (const r of regions) {
    const c = cardOf(r);
    const key = `${c.kind}|${c.author || ''}|${c.text}`;
    if (seen[key]) continue;
    seen[key] = true;
    cards.push(c);
  }
  const choices = [];
  for (const b of findAll(g.node, x => x.t === 'Button' && x.n)) {
    let inCard = false;
    for (let u = b.up; u && u !== g.node; u = u.up) if (u.lt === 'region' || u.t === 'Hyperlink') { inCard = true; break; }
    if (inCard || isChip(b) || b.n === 'Dismiss question' || /^(Copy|More actions|Open|Message actions|Replied to|Share|View )/.test(b.n)) continue;
    choices.push(b.n);
  }
  const m = { sender: g.sender, time: g.time, text };
  if (cards.length) m.cards = cards;
  if (choices.length) {
    const lines = text.split('\n').filter(l => l.trim());
    m.question = lines.length ? lines[lines.length - 1].trim() : '';
    m.choices = choices;
  }
  return m;
}

// What the app shows beside the chat: the Bot's computer, routines and voice.
function details(doc) {
  const d = find(doc, x => x.n === 'Conversation details' && x.lt === 'complementary');
  if (!d) return null;
  const out = {};
  const comp = find(d, x => x.t === 'List' && x.n === 'Computer');
  if (comp) { const t = textOf(comp); out.computer = t.length > 1 ? t[1] : t[0]; }
  const rt = find(d, x => x.t === 'List' && x.n === 'Routines');
  if (rt) out.routines = rt.k.filter(x => x.t === 'ListItem').map(x => { const t = textOf(x); return { name: t[0] || '', state: t[1] || '' }; });
  const voice = find(d, x => x.t === 'Button' && x.n === 'Voice');
  if (voice) { const h = axAttr(specOf(voice), 'AXHelp') || axAttr(specOf(voice), 'AXValue'); if (h) out.voice = h; }
  return out;
}

const lastIndex = (gs, label) => { for (let i = gs.length - 1; i >= 0; i--) if (gs[i].label === label) return i; return -1; };

// The message a marker names. The app first shows a sent message with the time
// it was typed and then with its server's time, so a marker can go stale: then
// it is the person's last message with the same text, else their last one
// within a minute of the marker's time.
function findSent(gs, label, text) {
  const i = lastIndex(gs, label);
  if (i >= 0) return i;
  const want = String(text || '').replace(/\s+/g, ' ').trim();
  if (want) for (let k = gs.length - 1; k >= 0; k--) if (gs[k].sender === 'You' && parseGroup(gs[k]).text.replace(/\s+/g, ' ').trim() === want) return k;
  const m = MSG_RE.exec(label || '');
  const secs = t => { const x = /(\d+):(\d+):(\d+)\s?([AP]M)?/i.exec(t); if (!x) return null; let h = +x[1] % 12; if (x[4] && x[4].toUpperCase() === 'PM') h += 12; return h * 3600 + +x[2] * 60 + +x[3]; };
  if (m) {
    const at0 = secs(m[2]);
    for (let k = gs.length - 1; k >= 0; k--) if (gs[k].sender === 'You' && at0 != null && Math.abs(secs(gs[k].time) - at0) <= 60) return k;
  }
  return -1;
}

function promptBox(doc) {
  const p = find(doc, x => x.t === 'Edit' && x.n === 'Prompt');
  if (!p) throw new Error('Could not find the message box');
  return p;
}

// Puts text on the clipboard for the duration of fn, then puts back everything
// that was there before (every item, every type).
function withClipboard(text, fn) {
  const pb = $.NSPasteboard.generalPasteboard;
  const saved = [];
  const items = pb.pasteboardItems;
  for (let i = 0; items && !items.isNil() && i < items.count; i++) {
    const item = items.objectAtIndex(i);
    const types = item.types;
    const entry = [];
    for (let j = 0; j < types.count; j++) {
      const type = types.objectAtIndex(j);
      const data = item.dataForType(type);
      if (data && !data.isNil()) entry.push([type, data]);
    }
    if (entry.length) saved.push(entry);
  }
  pb.clearContents;
  pb.setStringForType($(text), $.NSPasteboardTypeString);
  pb.setStringForType($(''), $('org.nspasteboard.TransientType'));
  try { return fn(); } finally {
    pb.clearContents;
    if (saved.length) {
      pb.writeObjects($(saved.map(entry => {
        const item = $.NSPasteboardItem.alloc.init;
        for (const [type, data] of entry) item.setDataForType(data, type);
        return item;
      })));
    }
  }
}

function shell(cmd) { return Application.currentApplication().includeStandardAdditions = true, Application.currentApplication().doShellScript(cmd); }
const q = s => "'" + String(s).replace(/'/g, "'\\''") + "'";

// Whether the app was started with the switches background mode needs.
function switched() {
  const app = runningApp();
  if (!app) return false;
  try { return shell(`ps -o command= -p ${app.processIdentifier}`).includes('--disable-renderer-backgrounding'); } catch (e) { return false; }
}

function launch(hidden) {
  const path = appPath();
  if (!path) throw new Final(`${APP} is not installed.`, 'not_installed');
  shell(`open ${hidden ? '-g -j ' : ''}-a ${q(path)} --args ${SWITCHES.join(' ')}`);
}

function quitApp() {
  const app = runningApp();
  if (!app) return;
  app.terminate;
  for (let i = 0; i < 40 && runningApp(); i++) sleep(0.25);
  const left = runningApp();
  if (left) left.forceTerminate;
  for (let i = 0; i < 20 && runningApp(); i++) sleep(0.25);
}

function readable() { try { bots(page(snapshot())); return true; } catch (e) { return false; } }

function iconData(path) {
  try {
    const img = $.NSWorkspace.sharedWorkspace.iconForFile(path);
    img.size = $.NSMakeSize(64, 64);
    const rep = $.NSBitmapImageRep.imageRepWithData(img.TIFFRepresentation);
    const png = rep.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $());
    return 'data:image/png;base64,' + ObjC.unwrap(png.base64EncodedStringWithOptions(0));
  } catch (e) { return null; }
}

// ---- Actions ----

let A = {};

const actions = {
  // Never needs the page: what is installed and running.
  status() {
    const path = appPath();
    let version = null;
    if (path) {
      const bundle = $.NSBundle.bundleWithPath(path);
      const v = bundle && !bundle.isNil() ? bundle.objectForInfoDictionaryKey('CFBundleShortVersionString') : null;
      version = v && !v.isNil() ? ObjC.unwrap(v) : null;
    }
    const app = runningApp();
    let window = false;
    try { window = Boolean(app) && proc().windows.length > 0; } catch (e) {}
    return {
      platform: 'darwin', installed: Boolean(path), path, version, running: Boolean(app), window,
      pid: app ? app.processIdentifier : null, readable: Boolean(app) && window && readable(),
      accessibilitySwitch: switched(), background: Boolean(app) && isHidden(),
      accessibilityTrusted: Boolean($.AXIsProcessTrusted()), icon: path ? iconData(path) : null,
    };
  },

  // Quits the app and starts it again with the switches (shown).
  relaunch() {
    quitApp();
    launch(Boolean(A.background));
    for (let i = 0; i < 80; i++) {
      sleep(0.5);
      if (runningApp() && readable()) { if (A.background) runningApp().hide; return { relaunched: true, readable: true }; }
    }
    return { relaunched: true, readable: false };
  },

  // Background mode: on keeps the app running hidden (started, or restarted
  // with the switches a hidden page needs); off shows it and brings it to the
  // front.
  background() {
    const on = Boolean(A.on);
    const prev = frontApp();
    if (on && (!runningApp() || !switched())) {
      quitApp();
      launch(true);
      for (let i = 0; i < 80 && !(runningApp() && proc().windows.length); i++) sleep(0.25);
    }
    const app = runningApp();
    if (!app) throw new Final(`${APP} is not running.`, 'not_running');
    if (on) {
      app.hide;
      let ok = false;
      for (let i = 0; i < 60 && !(ok = readable()); i++) sleep(0.5);
      // A freshly started app may take the keyboard when ready: it goes back.
      for (let i = 0; i < 15; i++) { giveBack(prev); sleep(0.2); }
      return { background: true, readable: ok };
    }
    app.unhide;
    app.activateWithOptions($.NSApplicationActivateIgnoringOtherApps);
    return { background: false, readable: readable() };
  },

  // Keeps background mode out of the person's way: when they bring the app up
  // themselves it simply shows (macOS unhides an app it activates); when they
  // close its window or minimize it, it gets a window again and goes back to
  // hidden. Run every second or two.
  tend() {
    const app = runningApp();
    if (!app) return { state: 'closed' };
    if (app.hidden) return { state: 'background' };
    const quiet = now() - lastActionAt > 6000;
    let windows = 0;
    try { windows = proc().windows.length; } catch (e) {}
    if (!windows && quiet && !app.active) {
      shell(`open -g -a ${q(appPath())}`); // a window again, behind the app in front
      for (let i = 0; i < 20; i++) { sleep(0.25); try { if (proc().windows.length) break; } catch (e) {} }
      app.hide;
      return { state: 'background' };
    }
    try {
      const w = proc().windows[0];
      if (axAttr(w, 'AXMinimized') === 'true' && quiet) {
        w.attributes.byName('AXMinimized').value = false;
        app.hide;
        return { state: 'background' };
      }
    } catch (e) {}
    return { state: 'shown' };
  },

  // The plan and how much of its weekly allowance is used, as the account
  // menu and its usage settings show them. It opens and closes them, so it
  // runs only while the app is hidden, unless force.
  usage() {
    if (!A.force && !isHidden()) return { skipped: true };
    const doc = page(snapshot());
    const connect = find(doc, x => x.t === 'Button' && x.n === 'Connect apps');
    let account = null;
    if (connect && connect.up) {
      const sib = connect.up.k;
      for (let k = sib.indexOf(connect) - 1; k >= 0 && !account; k--) if (sib[k].t === 'Button' && sib[k].n) account = sib[k];
    }
    if (!account) throw new Error('Could not find the account menu');
    const item = () => find(page(snapshot()), x => /menu item/.test(x.lt) && /\d+% used$/.test(x.n));
    let mi = item();
    if (!mi) { press(account); for (let i = 0; i < 20 && !(mi = item()); i++) sleep(0.1); }
    if (!mi) throw new Error('The account menu shows no usage');
    const out = {};
    const m = /^(.*?)\s*(\d+)% used$/.exec(mi.n);
    if (m) { out.plan = m[1].trim(); out.percent = Number(m[2]); }
    press(mi);
    let meter = null, d2 = null;
    for (let i = 0; i < 30 && !meter; i++) { sleep(0.1); d2 = page(snapshot()); meter = find(d2, x => /^Weekly usage: \d+% used/.test(x.n)); }
    if (meter) {
      const p = /(\d+)% used/.exec(meter.n);
      if (p) out.percent = Number(p[1]);
      const reset = find(d2, x => x.t === 'Text' && /^Resets /.test(x.n));
      if (reset) out.resets = reset.n;
      const period = find(d2, x => x.t === 'Text' && /of your weekly limit/.test(x.n));
      const pm = period && new RegExp(MIDDOT + '\\s*(.+)$').exec(period.n);
      if (pm) out.period = pm[1].trim();
      const close = find(d2, x => x.t === 'Button' && x.n === 'Close dialog');
      if (close) press(close);
    }
    return out;
  },

  // A voice chat with a Bot, started or ended only when asked.
  voice() {
    const endRe = /^(End call|Hang up|End voice chat|Leave voice chat)$/;
    if (A.on) {
      const o = openBot(A.agent);
      if (find(o.doc, x => x.t === 'Button' && endRe.test(x.n))) return { agent: o.name, voice: true };
      let start = find(o.doc, x => x.t === 'Button' && x.n === 'Start voice chat');
      // The app offers voice chat only while the message box is empty (a
      // draft puts Send in its place). The draft is cleared only when asked.
      if (!start) {
        const box = promptBox(o.doc);
        const draft = String(specOf(box).value() || '').trim();
        if (draft && !A.clear) throw new Final(`${o.name} has an unsent message in its box ("${draft}"), and Grok Bot offers voice chat only when the box is empty`, 'draft');
        if (draft) {
          specOf(box).value = '';
          for (let i = 0; i < 15 && !start; i++) { delay(0.1); start = find(page(snapshot()), x => x.t === 'Button' && x.n === 'Start voice chat'); }
        }
      }
      if (!start) throw new Final(`${o.name}'s chat shows no voice chat button`, 'no_voice');
      press(start);
      let on = false;
      for (let i = 0; i < 40 && !on; i++) { sleep(0.15); on = Boolean(find(page(snapshot()), x => (x.t === 'Button' && endRe.test(x.n)) || x.n === 'Voice chat in progress')); }
      return { agent: o.name, voice: on };
    }
    const end = find(page(snapshot()), x => x.t === 'Button' && endRe.test(x.n));
    if (!end) return { voice: false };
    press(end);
    sleep(0.4);
    return { voice: Boolean(find(page(snapshot()), x => x.t === 'Button' && endRe.test(x.n))) };
  },

  list_agents() {
    const doc = page(snapshot());
    const list = bots(doc);
    const cur = current(doc);
    // A pinned Bot is listed by name only: the open chat gives its latest message.
    const openBotEntry = list.find(b => b.name === cur && !b.preview);
    if (openBotEntry) {
      const gs = groups(doc);
      if (gs.length) {
        const m = parseGroup(gs[gs.length - 1]);
        let t = m.text.replace(/\[([^\]]*)\]\([^)]*\)/g, '$1').replace(/[*_`>#]/g, '').replace(/\s+/g, ' ').trim();
        if (m.sender === 'You') t = 'You: ' + t;
        openBotEntry.preview = t.slice(0, 200);
      }
    }
    return {
      current: cur, agents: list.map(b => b.name),
      bots: list.map(({ node, ...b }) => b), notices: notices(doc),
    };
  },

  read() {
    // peek: a repeated look for a reply, which never switches the chat of an
    // app the person can see.
    if (A.peek && A.agent) {
      const d0 = page(snapshot());
      if (!isHidden() && current(d0) !== botNode(d0, A.agent).name) return { agent: String(A.agent), messages: [], skipped: true };
    }
    let prev = null, name, doc;
    if (A.agent) {
      if (A.restore) prev = current(page(snapshot()));
      const o = openBot(A.agent); name = o.name; doc = o.doc;
    } else { doc = page(snapshot()); name = current(doc); }
    const gs = groups(doc);
    const msgs = gs.slice(-(A.count || 10)).map(parseGroup);
    const res = { agent: name, messages: msgs, notices: notices(doc), details: details(doc),
      voice: Boolean(find(doc, x => (x.t === 'Button' && /^(End call|Hang up|End voice chat|Leave voice chat)$/.test(x.n)) || x.n === 'Voice chat in progress')) };
    restore(prev, name);
    return res;
  },

  // Opens a Bot's chat. With restore (putting the person's chat back) only
  // when the app is hidden.
  open() {
    if (A.restore && !isHidden()) return { agent: null };
    return { agent: openBot(A.agent).name };
  },

  // Messages after the one labelled marker. A wait never switches the chat of
  // an app the person can see.
  after() {
    const doc = A.agent && isHidden() ? openBot(A.agent).doc : page(snapshot());
    const gs = groups(doc);
    const i = findSent(gs, String(A.marker), A.text);
    return { found: i >= 0, messages: i >= 0 ? gs.slice(i + 1).map(parseGroup) : [], marker: i >= 0 ? gs[i].label : null };
  },

  send() {
    const message = String(A.message || '');
    if (!message.trim()) throw new Final('The message is empty', 'empty');
    const prev = current(page(snapshot()));
    const o = openBot(A.agent);
    let doc = o.doc;
    const blocked = notices(doc).find(n => /Upgrade your plan|doesn.t include/.test(n));
    if (blocked) throw new Final(`${APP} will not send messages from this account: ${blocked}`, 'plan');
    const seen = {};
    for (const g of groups(doc)) seen[g.label] = true;
    // The message goes into the box and out with its Send button, without the
    // keyboard or the app coming to the front. Typing it in is the fallback.
    let sent = false;
    try {
      const box = promptBox(doc);
      keepFocus(() => { specOf(box).value = message; });
      let btn = null;
      for (let i = 0; i < 40 && !btn; i++) { sleep(0.04); btn = find(page(snapshot()), x => x.t === 'Button' && x.n === 'Send message'); }
      if (btn) { press(btn); sent = true; }
    } catch (e) {}
    if (!sent) {
      const box = promptBox(page(snapshot()));
      Application(APP).activate();
      sleep(0.3);
      try { specOf(box).focused = true; } catch (e) {}
      committed = true;
      withClipboard(message, () => {
        se.keystroke('a', { using: 'command down' });
        se.keyCode(51);
        se.keystroke('v', { using: 'command down' });
        sleep(0.4);
      });
      se.keyCode(36);
    }
    for (let i = 0; i < 120; i++) {
      sleep(0.05);
      let gs = [];
      try { gs = groups(page(snapshot())); } catch (e) { continue; }
      for (let k = gs.length - 1; k >= 0; k--) {
        if (gs[k].sender === 'You' && !seen[gs[k].label]) return { agent: o.name, sent: true, time: gs[k].time, marker: gs[k].label, previous: prev };
      }
    }
    throw new Final(`Sent, but the message did not show up in the chat. Check ${APP} before sending it again.`, 'unconfirmed');
  },

  choose() {
    const prev = current(page(snapshot()));
    let name, doc;
    if (A.agent) { const o = openBot(A.agent); name = o.name; doc = o.doc; } else { doc = page(snapshot()); name = current(doc); }
    const t = transcript(doc);
    if (!t) throw new Error('No conversation is visible');
    const isChoice = x => x.t === 'Button' && x.n && x.n !== 'Dismiss question';
    const buttons = findAll(t, isChoice);
    if (!buttons.length) throw new Final('There is no open question with choices in this chat', 'no_question');
    const c = String(A.choice).trim();
    let btn = null;
    if (/^[A-Za-z]$/.test(c)) {
      const dismiss = find(t, x => x.t === 'Button' && x.n === 'Dismiss question');
      const pool = dismiss && dismiss.up ? findAll(dismiss.up, isChoice) : buttons;
      btn = pool[c.toUpperCase().charCodeAt(0) - 65];
    } else {
      const lc = c.toLowerCase();
      const rev = buttons.slice().reverse();
      btn = rev.find(b => b.n.toLowerCase().startsWith(lc)) || rev.find(b => b.n.toLowerCase().includes(lc));
    }
    if (!btn) throw new Final(`No choice matching "${A.choice}". Options: ${buttons.map(b => b.n).join(' / ')}`, 'no_choice');
    const gs = groups(doc);
    const marker = gs.length ? gs[gs.length - 1].label : null;
    press(btn);
    sleep(0.5);
    return { agent: name, chose: btn.n, marker, previous: prev };
  },
};

// Runs one action, with a few tries while the tree re-renders (never once a
// click or keystroke reached the app), and gives the keyboard back if the app
// took it.
function runAction(action, args) {
  A = args || {};
  if (A.appName) APP = A.appName;
  if (A.bundleId) BUNDLE_ID = A.bundleId;
  committed = false;
  const fn = actions[action];
  if (!fn) return { ok: false, error: 'Unknown action ' + action, code: 'bad_action' };
  const prev = frontApp();
  let err;
  for (let i = 0; i < 4; i++) {
    try {
      const result = fn();
      if (action !== 'tend' && action !== 'status' && action !== 'list_agents') lastActionAt = now();
      if (!(action === 'background' && !A.on)) giveBack(prev);
      return { ok: true, result };
    } catch (e) {
      err = e;
      if (e instanceof Final || committed) break;
      if (i === 0) enableAccessibility();
      sleep(0.3);
    }
  }
  return { ok: false, error: String((err && err.message) || err), code: (err && err.code) || 'error' };
}

// serve: one JSON request per line of stdin, one JSON line back on stdout.
function serve() {
  const stdin = $.NSFileHandle.fileHandleWithStandardInput;
  const stdout = $.NSFileHandle.fileHandleWithStandardOutput;
  let buf = '';
  for (;;) {
    const data = stdin.availableData;
    if (!data || data.length === 0) return;
    buf += ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding));
    let i;
    while ((i = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, i).trim();
      buf = buf.slice(i + 1);
      if (!line) continue;
      let out;
      try { const req = JSON.parse(line); out = runAction(String(req.action), req.args); } catch (e) { out = { ok: false, error: String(e.message || e), code: 'error' }; }
      stdout.writeData($(JSON.stringify(out) + '\n').dataUsingEncoding($.NSUTF8StringEncoding));
    }
  }
}

function run(argv) {
  if (argv[0] === 'serve') { serve(); return ''; }
  let args = {};
  try { args = argv[1] ? JSON.parse(argv[1]) : {}; } catch (e) {
    return JSON.stringify({ ok: false, error: 'Arguments must be JSON', code: 'error' });
  }
  return JSON.stringify(runAction(argv[0], args));
}
