// Runs the automation script for this platform: on macOS the JXA script (src/jxa/grok-bot.js)
// through osascript, on Windows the UI Automation script (src/win/grok-bot.ps1) through
// Windows PowerShell.
import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const SCRIPT = fileURLToPath(new URL('./jxa/grok-bot.js', import.meta.url));
const WIN_SCRIPT = fileURLToPath(new URL('./win/grok-bot.ps1', import.meta.url));
const OSASCRIPT = process.env.GROK_BOT_OSASCRIPT || 'osascript';

export const settings = {
  appName: process.env.GROK_BOT_APP_NAME || 'Grok Bot',
  bundleId: process.env.GROK_BOT_BUNDLE_ID || 'com.anysphere.sand',
};

function exec(cmd, args, input) {
  return new Promise((resolve, reject) => {
    const child = execFile(cmd, args, { timeout: 120_000, maxBuffer: 20 * 1024 * 1024, windowsHide: true }, (err, stdout, stderr) => {
      if (err) reject(new Error((stderr || '').trim() || err.message));
      else resolve(stdout);
    });
    if (input !== undefined) child.stdin.end(input);
  });
}

// Windows: the script reads its arguments as JSON on stdin.
const windows = process.platform === 'win32' && !process.env.GROK_BOT_OSASCRIPT;

// Turn macOS permission errors into steps the user can follow.
export function explain(message) {
  const msg = String(message);
  if (/-1719|-25211|assistive access/i.test(msg)) {
    return 'macOS blocked Accessibility access. Open System Settings → Privacy & Security → Accessibility, '
      + 'turn on the app your AI agent runs in (Terminal, iTerm2, Cursor, VS Code, Claude, Codex…), '
      + `then restart that app. (${msg})`;
  }
  if (/-1743|not authorized to send apple events/i.test(msg)) {
    return 'macOS blocked Automation access. Open System Settings → Privacy & Security → Automation and '
      + `allow the app your AI agent runs in to control "System Events" and "${settings.appName}". (${msg})`;
  }
  return msg;
}

export async function grok(action, args = {}) {
  if (process.platform !== 'darwin' && !windows && !process.env.GROK_BOT_OSASCRIPT) {
    throw new Error('Grok Bot MCP runs on macOS and Windows: it drives the Grok Bot app through the system accessibility API.');
  }
  const payload = JSON.stringify({ ...args, appName: settings.appName, bundleId: settings.bundleId });
  let stdout;
  try {
    stdout = windows
      ? await exec(process.env.GROK_BOT_POWERSHELL || 'powershell.exe', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', WIN_SCRIPT, action], payload)
      : /\.m?js$/.test(OSASCRIPT) // a script standing in for osascript (the tests' fake) runs on Node
        ? await exec(process.execPath, [OSASCRIPT, '-l', 'JavaScript', SCRIPT, action, payload])
        : await exec(OSASCRIPT, ['-l', 'JavaScript', SCRIPT, action, payload]);
  } catch (err) {
    throw new Error(explain(err.message));
  }
  const line = stdout.trim().split('\n').pop() || '';
  let res;
  try {
    res = JSON.parse(line);
  } catch {
    throw new Error(`Unexpected output from osascript: ${line.slice(0, 300)}`);
  }
  if (!res.ok) {
    const err = new Error(explain(res.error));
    if (res.code) err.code = res.code;
    throw err;
  }
  return res.result;
}

// Serialize all UI automation so two calls never fight over the window.
let queue = Promise.resolve();
export function serial(fn) {
  const p = queue.then(fn, fn);
  queue = p.catch(() => {});
  return p;
}
