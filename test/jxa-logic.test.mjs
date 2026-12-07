// Runs the macOS script (src/jxa/grok-bot.js) under Node against a pretend
// Grok Bot window: a fake System Events tree shaped like the app's (sidebar,
// chat with articles, a post card, details, message box). It checks the
// script's own logic (reading the tree a level at a time, Bots, messages,
// posts, sending, answering, finding a relabelled message, focus and
// background rules) without a Mac. What the real Accessibility API returns on a
// Mac is not checked here.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const SCRIPT = readFileSync(new URL('../src/jxa/grok-bot.js', import.meta.url), 'utf8');

// ---- A pretend app ----

function el(role, props = {}, kids = []) {
  const e = { kids, props: { role, roleDescription: '', name: '', description: '', value: '', ...props } };
  for (const p of ['role', 'roleDescription', 'name', 'description', 'value']) e[p] = () => e.props[p];
  Object.defineProperty(e, 'uiElements', { get: () => coll(e.kids) });
  e.actions = { byName: () => ({ perform: () => e.onPress && e.onPress() }) };
  e.attributes = { byName: n => ({ value: () => (e.props.attrs || {})[n] ?? null }) };
  return e;
}

// System Events' element lists: callable, indexable, and a property read over
// a list (or a list of lists) gives the values in the same shape.
function deep(n, f) { return Array.isArray(n) ? n.map(x => deep(x, f)) : f(n); }
function coll(nested) {
  const fn = () => nested;
  return new Proxy(fn, {
    get(_, key) {
      if (key === 'uiElements') return coll(deep(nested, e => e.kids));
      if (/^\d+$/.test(String(key))) return nested[Number(key)];
      if (['role', 'roleDescription', 'name', 'description', 'value'].includes(key)) return () => deep(nested, e => e[key]());
      return undefined;
    },
    apply() { return nested; },
  });
}

const text = v => el('AXStaticText', { value: v, roleDescription: 'text' });
const group = (props, kids) => el('AXGroup', { roleDescription: 'group', ...props }, kids);

function fakeApp() {
  const chats = {
    'Luna · Chief of Staff': [
      { sender: 'You', time: '11:47:51 AM', text: 'is this true?' },
      { sender: 'Luna · Chief of Staff', time: '11:48:14 AM', text: "It's partly true. The repo is real: ", link: ['Agent-Reach', 'https://github.com/Panniantong/Agent-Reach'], post: true },
    ],
    'Reach · X Chief': [{ sender: 'Reach · X Chief', time: '9:00:00 AM', text: 'Draft:' }],
    'Random Tasks': [
      { relay: 'Icon swap task', time: '9:20:00 AM' },
      { sender: 'Random Tasks', time: '9:21:00 AM', text: 'The icon swap is ready for review in ', chip: ['PR #2 (GitHub)', '. It changes two files.'] },
      { sender: 'Random Tasks', time: '9:25:27 AM', text: 'OK', choices: ['Alpha plan', 'Beta plan'] },
    ],
  };
  const state = { current: 'Luna · Chief of Staff', draft: '', presses: [], clock: 0 };

  const botButton = (name, preview, label = name) => {
    const b = el('AXButton', { name: label, roleDescription: 'button' }, preview != null ? [text(name), text(preview)] : [el('AXImage', { description: 'Main Bot', roleDescription: 'image' }), text(name)]);
    b.onPress = () => { state.presses.push(name); state.current = name; rebuild(); };
    return b;
  };
  const item = (name, preview) => group({ roleDescription: 'list item' }, [botButton(name, preview)]);

  const article = m => {
    if (m.relay) return group({ roleDescription: 'article', description: `Message from ${m.relay} ${m.time}` }, [group({}, [text('Message from'), el('AXButton', { name: `Open exchange with ${m.relay}`, roleDescription: 'button' })]), el('AXStaticText', { value: m.time.replace(/:\d\d /, ' '), roleDescription: 'time' })]);
    const content = [text(m.text)];
    if (m.chip) content.push(el('AXButton', { name: m.chip[0], roleDescription: 'button' }), text(m.chip[1]));
    if (m.link) content.push(el('AXLink', { name: m.link[0], roleDescription: 'link', attrs: { AXURL: m.link[1] } }, [text(m.link[0])]));
    const inner = group({ roleDescription: 'article', description: `${m.sender} ${m.text.slice(0, 30)}` }, [group({}, [text(m.sender)]), group({}, [group({}, content)])]);
    const kids = [inner];
    if (m.post) {
      kids.push(group({ roleDescription: 'region', description: 'Imadierich' }, [
        el('AXButton', { name: 'Open post by Imadierich on X', roleDescription: 'button' }, [group({}, [text('Imadierich')]), el('AXImage', { description: 'Verified account', roleDescription: 'image' })]),
        text('@'), text('0xdierich'), text(` ${String.fromCharCode(0xb7)} 6h`),
        el('AXButton', { name: 'More actions', roleDescription: 'button' }),
        group({}, [text('your AI agent can now read & search X for $0.')]),
        el('AXButton', { name: 'github.com GitHub - Agent-Reach', roleDescription: 'button' }, [text('github.com'), text('GitHub - Agent-Reach')]),
        el('AXImage', { description: '563 likes', roleDescription: 'image' }),
      ]));
    }
    if (m.choices) kids.push(group({}, [...m.choices.map(c => { const b = el('AXButton', { name: c, roleDescription: 'button' }); b.onPress = () => { state.presses.push(c); push('You', c); push(state.current, `Going with ${c}.`); }; return b; }), el('AXButton', { name: 'Dismiss question', roleDescription: 'button' })]));
    return group({ roleDescription: 'article', description: `${m.sender} ${m.time}` }, [group({}, [group({}, kids)]), el('AXStaticText', { value: m.time.replace(/:\d\d /, ' '), roleDescription: 'time' })]);
  };

  function push(sender, t) {
    state.clock++;
    chats[state.current].push({ sender, time: `3:30:${String(10 + state.clock).padStart(2, '0')} PM`, text: t });
  }

  const area = el('AXWebArea', { roleDescription: 'HTML content' });
  function rebuild() {
    const prompt = el('AXTextArea', { description: 'Prompt', roleDescription: 'text entry area', value: state.draft });
    Object.defineProperty(prompt, 'value', { get: () => () => state.draft, set: v => { state.draft = v; rebuild(); } });
    const form = [prompt];
    if (state.draft) {
      const send = el('AXButton', { name: 'Send message', roleDescription: 'button' });
      send.onPress = () => {
        const t = state.draft; state.draft = '';
        push('You', t);
        push(state.current, `Echo: ${t}`);
        rebuild();
      };
      form.push(send);
    }
    area.kids = [
      group({ description: 'Bots' }, [
        el('AXButton', { name: 'New Bot', roleDescription: 'button' }),
        group({ description: 'Bot list' }, [
          group({ description: 'Pinned Bots' }, [botButton('Luna · Chief of Staff', null, 'Luna · Chief of Staff, Main Bot, Working')]),
          group({}, [el('AXButton', { name: 'X Content Control', roleDescription: 'button' }), group({}, [el('AXList', { roleDescription: 'list' }, [item('Reach · X Chief', 'Draft:')])])]),
          group({}, [el('AXButton', { name: 'Misc.', roleDescription: 'button' }), group({}, [el('AXList', { roleDescription: 'list' }, [item('Random Tasks', 'OK')])])]),
        ]),
      ]),
      group({ roleDescription: 'main', description: state.current }, [
        el('AXHeading', { name: state.current, roleDescription: 'heading' }),
        group({ roleDescription: 'log', description: 'Conversation transcript' }, chats[state.current].map(article)),
        group({ roleDescription: 'form' }, form),
      ]),
      group({ roleDescription: 'complementary', description: 'Conversation details' }, [
        el('AXList', { description: 'Computer', roleDescription: 'list' }, [group({ roleDescription: 'list item' }, [el('AXButton', { name: "Bot's computer Asleep", roleDescription: 'button' }, [text("Bot's computer"), text('Asleep')])])]),
      ]),
    ];
  }
  rebuild();
  const window = el('AXWindow', { roleDescription: 'standard window', name: 'Grok Bot' }, [group({}, [area])]);
  return { state, window, chats, rebuild };
}

// ---- The script, with the Mac's objects replaced ----

function load(app, opts = {}) {
  const grok = { hidden: Boolean(opts.hidden), active: Boolean(opts.active), processIdentifier: 42 };
  Object.defineProperty(grok, 'hide', { get: () => { grok.hidden = true; } });
  Object.defineProperty(grok, 'unhide', { get: () => { grok.hidden = false; } });
  const other = { processIdentifier: 7, isNil: () => false, activations: 0, activateWithOptions() { other.activations++; grok.active = false; } };
  const proc = { exists: () => true, windows: Object.assign([app.window], { length: 1 }) };
  const se = { processes: { byName: () => proc }, keystroke() { throw new Error('typed'); }, keyCode() { throw new Error('typed'); } };
  const Application = name => (name === 'System Events' ? se : { activate() { grok.active = true; } });
  Application.currentApplication = () => ({ doShellScript: () => '' });
  const $ = new Proxy(x => x, {
    get(_, k) {
      if (k === 'NSRunningApplication') return { runningApplicationsWithBundleIdentifier: () => ({ count: 1, objectAtIndex: () => grok }) };
      if (k === 'NSWorkspace') return { sharedWorkspace: { frontmostApplication: grok.active ? Object.assign(grok, { isNil: () => false }) : other, runningApplications: { count: 0 }, URLForApplicationWithBundleIdentifier: () => ({ isNil: () => false, path: '/Applications/Grok Bot.app' }) } };
      if (k === 'AXIsProcessTrusted') return () => true;
      return () => ({});
    },
  });
  const ctx = vm.createContext({ ObjC: { import() {}, unwrap: x => x }, $, Application, delay() {}, Date, JSON, String, Math, RegExp, Boolean, Error, Object, Array, Number, Proxy, console });
  vm.runInContext(SCRIPT, ctx);
  const call = (action, args = {}) => JSON.parse(ctx.run([action, JSON.stringify(args)]));
  return { call, grok, other };
}

test('lists Bots by folder, with names free of status words', () => {
  const { call } = load(fakeApp());
  const r = call('list_agents');
  assert.equal(r.ok, true, r.error);
  assert.equal(r.result.current, 'Luna · Chief of Staff');
  assert.deepEqual(r.result.agents, ['Luna · Chief of Staff', 'Reach · X Chief', 'Random Tasks']);
  const luna = r.result.bots[0];
  assert.equal(luna.pinned, true);
  assert.equal(luna.main, true);
  assert.equal(luna.working, true);
  assert.equal(r.result.bots[1].folder, 'X Content Control');
  assert.equal(r.result.bots[2].folder, 'Misc.');
  assert.equal(r.result.bots[1].preview, 'Draft:');
});

test('reads a chat as Markdown with its post as a card, and its details', () => {
  const { call } = load(fakeApp());
  const r = call('read', { agent: 'Luna', count: 5 });
  assert.equal(r.ok, true, r.error);
  const [mine, reply] = r.result.messages;
  assert.equal(mine.sender, 'You');
  assert.equal(mine.text, 'is this true?');
  assert.match(reply.text, /The repo is real: \[Agent-Reach\]\(https:\/\/github.com\/Panniantong\/Agent-Reach\)/);
  assert.equal(reply.cards.length, 1);
  const post = reply.cards[0];
  assert.equal(post.kind, 'post');
  assert.equal(post.author, 'Imadierich');
  assert.equal(post.verified, true);
  assert.equal(post.handle, '0xdierich');
  assert.equal(post.ago, '6h');
  assert.equal(post.site, 'X');
  assert.equal(post.text, 'your AI agent can now read & search X for $0.');
  assert.deepEqual(post.link, { site: 'github.com', title: 'GitHub - Agent-Reach' });
  assert.deepEqual(post.stats, ['563 likes']);
  assert.equal(r.result.details.computer, 'Asleep');
});

test('opening another chat and reading it puts the open one back when the app is on screen', () => {
  const app = fakeApp();
  const { call } = load(app);
  const r = call('read', { agent: 'Reach', count: 5, restore: true });
  assert.equal(r.ok, true, r.error);
  assert.equal(r.result.agent, 'Reach · X Chief');
  assert.equal(r.result.messages[0].text, 'Draft:');
  assert.deepEqual(app.state.presses, ['Reach · X Chief', 'Luna · Chief of Staff']);
});

test('in background mode a read leaves the chat where it is', () => {
  const app = fakeApp();
  const { call } = load(app, { hidden: true });
  const r = call('read', { agent: 'Reach', count: 5, restore: true });
  assert.equal(r.ok, true, r.error);
  assert.deepEqual(app.state.presses, ['Reach · X Chief']);
});

test('a peek never switches the chat of an app on screen', () => {
  const app = fakeApp();
  const { call } = load(app);
  const r = call('read', { agent: 'Reach', peek: true, restore: true });
  assert.equal(r.result.skipped, true);
  assert.deepEqual(app.state.presses, []);
});

test('sends through the message box and its Send button, without typing, and finds the relabelled message', () => {
  const app = fakeApp();
  const { call } = load(app);
  const s = call('send', { agent: 'Random', message: 'hello there' });
  assert.equal(s.ok, true, s.error);
  assert.equal(s.result.agent, 'Random Tasks');
  assert.equal(s.result.previous, 'Luna · Chief of Staff');
  // The app relabels the sent message with its server's time: the marker it returned goes stale.
  app.chats['Random Tasks'].find(m => m.text === 'hello there').time = '3:30:59 PM';
  app.rebuild();
  const a = call('after', { marker: s.result.marker, text: 'hello there' });
  assert.equal(a.result.found, true);
  assert.equal(a.result.messages[0].text, 'Echo: hello there');
  assert.notEqual(a.result.marker, s.result.marker);
});

test('keeps a chip in its line of text, and reads a message from another exchange as a notice', () => {
  const { call } = load(fakeApp());
  const r = call('read', { agent: 'Random Tasks', count: 5 });
  assert.equal(r.ok, true, r.error);
  const [relay, chip, question] = r.result.messages;
  assert.deepEqual(relay, { sender: 'Icon swap task', time: '9:20:00 AM', text: '', kind: 'relay' });
  assert.equal(chip.text, 'The icon swap is ready for review in **PR #2**. It changes two files.');
  assert.equal(chip.choices, undefined);
  assert.deepEqual(question.choices, ['Alpha plan', 'Beta plan']);
});

test('answers a question by letter', () => {
  const app = fakeApp();
  const { call } = load(app);
  const r = call('choose', { agent: 'Random Tasks', choice: 'B' });
  assert.equal(r.ok, true, r.error);
  assert.equal(r.result.chose, 'Beta plan');
  assert.equal(r.result.previous, 'Luna · Chief of Staff');
});

test('a Bot that does not exist is a definite error', () => {
  const { call } = load(fakeApp());
  const r = call('read', { agent: 'Nobody' });
  assert.equal(r.ok, false);
  assert.equal(r.code, 'no_bot');
});

test('the keyboard goes back to the app the person was in if Grok Bot took it', () => {
  const app = fakeApp();
  const { call, grok, other } = load(app);
  // A click that brings the app forward.
  app.window.kids[0].kids[0].kids[0].kids[1].kids[1].kids[1].kids[0].kids[0].kids[0].onPress = () => { grok.active = true; app.state.current = 'Reach · X Chief'; };
  call('read', { agent: 'Reach' });
  assert.equal(grok.active, false);
  assert.ok(other.activations >= 1);
});

test('tend leaves a hidden app hidden and a shown one shown', () => {
  assert.equal(load(fakeApp(), { hidden: true }).call('tend').result.state, 'background');
  assert.equal(load(fakeApp()).call('tend').result.state, 'shown');
});
