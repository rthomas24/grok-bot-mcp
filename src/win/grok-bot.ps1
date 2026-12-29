# Windows UI Automation for the Grok Bot desktop app. The Windows counterpart of
# src/jxa/grok-bot.js, run by src/grok.js:
#
#   powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File grok-bot.ps1 <action>
#
# with the action's arguments as JSON on stdin. Prints one line of JSON:
# {"ok":true,"result":...} or {"ok":false,"error":"...","code":"..."}.
#
# The action "serve" keeps running instead and answers one request per line
# of stdin, {"action":"...","args":{...}}, with one line each: starting
# PowerShell and loading UI Automation take most of a second, so a caller
# that makes many requests keeps one process.
#
# It reads and drives the app through UI Automation, the same way Narrator does.
# Chromium (and so Grok Bot) only exposes the page to UI Automation when it was
# started with --force-renderer-accessibility or a screen reader is running;
# the "relaunch" action restarts the app with that switch.

param([string]$Action = 'status')

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::InputEncoding = [System.Text.Encoding]::UTF8

$AppName = 'Grok Bot'
$Switch = '--force-renderer-accessibility'
# With these the page keeps running and its tree keeps up to date while the
# window is off screen or covered (background mode).
$Switches = @($Switch, '--disable-renderer-backgrounding', '--disable-background-timer-throttling', '--disable-backgrounding-occluded-windows', '--disable-features=CalculateNativeWinOcclusion')
# Background mode keeps the window's real place here, to put it back.
$StateDir = Join-Path $env:LOCALAPPDATA 'grok-bot-mcp'
$StateFile = Join-Path $StateDir 'window.json'
$Off = -32000

$raw = ''
if ($Action -ne 'serve') { try { if ([Console]::IsInputRedirected) { $raw = [Console]::In.ReadToEnd() } } catch {} }
$A = if ($raw.Trim()) { $raw | ConvertFrom-Json } else { New-Object psobject }
if ($A.appName) { $AppName = [string]$A.appName }
# Tests point the script at another window: a process name and a title.
$ProcName = if ($A.processName) { [string]$A.processName } else { $AppName }
$Title = [string]$A.windowTitle

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class GrokWin {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint f);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
  [StructLayout(LayoutKind.Sequential)] public struct PT { public int X; public int Y; }
  [DllImport("user32.dll")] public static extern bool ScreenToClient(IntPtr h, ref PT p);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern IntPtr SetProcessDpiAwarenessContext(IntPtr v);
  [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int i);
  [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr h, int i, int v);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr h, System.Text.StringBuilder s, int n);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, System.Text.StringBuilder s, int n);
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc f, IntPtr l);
  // The app's main window: its top-level Chromium window with a title, shown or not.
  public static IntPtr Find(int[] pids, string title) {
    IntPtr found = IntPtr.Zero;
    EnumWindows((h, l) => {
      uint pid; GetWindowThreadProcessId(h, out pid);
      if (Array.IndexOf(pids, (int)pid) < 0) return true;
      var c = new System.Text.StringBuilder(64); GetClassName(h, c, 64);
      var t = new System.Text.StringBuilder(256); GetWindowText(h, t, 256);
      if (c.ToString() == "Chrome_WidgetWin_1" && t.Length > 0 && (title == "" || t.ToString().Contains(title))) { found = h; return false; }
      return true;
    }, IntPtr.Zero);
    return found;
  }
}
"@

$AE = [System.Windows.Automation.AutomationElement]
# Screen coordinates as UI Automation gives them (per-monitor DPI aware).
try { [void][GrokWin]::SetProcessDpiAwarenessContext([IntPtr](-4)) } catch {}

# A definite answer (the app is not open, no such bot): retrying will not help.
function Final([string]$m, [string]$c) { $e = New-Object System.Exception $m; $e.Data['final'] = $c; return $e }

# Set once a keystroke or click has reached the app: after that an action is
# never retried, so a flaky read cannot make it send the same message twice.
$script:committed = $false
# The window that last had the keyboard while the app was not in front.
$script:lastFg = $null
# When the last action that clicked or typed in the app ended: a focus grab
# soon after it is the app's doing, later ones are the person's.
$script:lastActionAt = [DateTime]::MinValue
# When the person left the app's window (tend).
$script:leftAt = $null

$MsgRe = '^(.+) (\d{1,2}:\d{2}:\d{2}(?:\s?[AP]M)?)$'
$TimeRe = '^\d{1,2}:\d{2}(?::\d{2})?(?:\s?[AP]M)?$'
$NotBots = @('Toggle compact sidebar', 'Search', 'New Bot', 'New chat', 'Connect apps')

# Where the app is: the running one's own path, else where its installer puts
# it, for one user (LOCALAPPDATA) or for all users (Program Files).
function Exe-Path {
  foreach ($proc in @(Get-Process -Name $AppName -ErrorAction SilentlyContinue)) {
    $p = $null
    try { $p = $proc.Path } catch {}
    if ($p) { return $p }
  }
  $dirs = @()
  if ($env:LOCALAPPDATA) { $dirs += Join-Path $env:LOCALAPPDATA 'Programs' }
  # ProgramW6432 is the 64-bit folder when this PowerShell is a 32-bit one.
  $dirs += @($env:ProgramW6432, $env:ProgramFiles) | Where-Object { $_ }
  foreach ($dir in $dirs) {
    $p = Join-Path $dir "$AppName\$AppName.exe"
    if (Test-Path -LiteralPath $p) { return $p }
  }
  return $null
}

# The app's main window, shown or kept off screen in background mode, as an
# object with MainWindowHandle and Id.
function Main-Process {
  $ps = @(Get-Process -Name $ProcName -ErrorAction SilentlyContinue)
  if (-not $ps.Count) { return $null }
  $want = if ($Title) { $Title } elseif ($ProcName -eq $AppName) { $AppName } else { '' }
  $h = [GrokWin]::Find([int[]]@($ps | ForEach-Object { $_.Id }), $want)
  if ($h -eq [IntPtr]::Zero) { return $null }
  $owner = 0; [void][GrokWin]::GetWindowThreadProcessId($h, [ref]$owner)
  return [pscustomobject]@{ MainWindowHandle = $h; Id = [int]$owner }
}

function Window {
  $p = Main-Process
  if (-not $p) {
    if (Get-Process -Name $AppName -ErrorAction SilentlyContinue) { throw (Final -m ("$AppName has no open window. Open its window and try again.") -c 'no_window') }
    throw (Final -m ("$AppName is not running. Open the $AppName app and try again.") -c 'not_running')
  }
  return $p
}

# One snapshot of the window's whole tree, read in a single cached request, as
# plain nodes: t (control type), n (name), id, lt (localized type), h (help
# text), el (the live element, for actions), k (children), up (parent).
function Snapshot {
  $p = Window
  $root = $AE::FromHandle($p.MainWindowHandle)
  # The page is a few levels down, under the window's frame: found by walking
  # (a cached request does not reach into it on every Chromium build), then
  # read whole in one cached request.
  $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
  $doc = $null
  $q = New-Object System.Collections.Queue
  $q.Enqueue(@($root, 0))
  while ($q.Count -and -not $doc) {
    $item = $q.Dequeue(); $el = $item[0]
    if ($el.Current.AutomationId -eq 'RootWebArea') { $doc = $el; break }
    if ($item[1] -ge 12) { continue }
    $k = $walker.GetFirstChild($el)
    while ($k) { $q.Enqueue(@($k, $item[1] + 1)); $k = $walker.GetNextSibling($k) }
  }
  if (-not $doc) { return $null }
  $cr = New-Object System.Windows.Automation.CacheRequest
  $cr.TreeFilter = [System.Windows.Automation.Automation]::RawViewCondition
  $cr.TreeScope = [System.Windows.Automation.TreeScope]::Subtree
  foreach ($prop in @($AE::NameProperty, $AE::ControlTypeProperty, $AE::AutomationIdProperty, $AE::LocalizedControlTypeProperty, $AE::HelpTextProperty, [System.Windows.Automation.ValuePattern]::ValueProperty)) { $cr.Add($prop) }
  $cr.Push()
  try { $snap = $doc.GetUpdatedCache($cr) } finally { $cr.Pop() }
  return (To-Node $snap $null)
}

function To-Node($el, $up) {
  $c = $el.Cached
  $v = ''
  try { $cv = $el.GetCachedPropertyValue([System.Windows.Automation.ValuePattern]::ValueProperty, $true); if ($cv -is [string]) { $v = $cv } } catch {}
  $n = [pscustomobject]@{ t = $c.ControlType.ProgrammaticName -replace '^ControlType\.', ''; n = [string]$c.Name; id = [string]$c.AutomationId; lt = [string]$c.LocalizedControlType; h = [string]$c.HelpText; v = $v; el = $el; k = New-Object System.Collections.ArrayList; up = $up }
  foreach ($kid in $el.CachedChildren) { [void]$n.k.Add((To-Node $kid $n)) }
  return $n
}

# Breadth-first search for the first node matching pred.
function Find($node, [scriptblock]$pred) {
  $q = New-Object System.Collections.Queue
  $q.Enqueue($node)
  while ($q.Count) {
    $x = $q.Dequeue()
    if (& $pred $x) { return $x }
    foreach ($k in $x.k) { $q.Enqueue($k) }
  }
  return $null
}

function FindAll($node, [scriptblock]$pred) {
  $out = New-Object System.Collections.ArrayList
  $stack = New-Object System.Collections.Stack
  $stack.Push($node)
  while ($stack.Count) {
    $x = $stack.Pop()
    if (& $pred $x) { [void]$out.Add($x) }
    for ($i = $x.k.Count - 1; $i -ge 0; $i--) { $stack.Push($x.k[$i]) }
  }
  return , $out
}

function Page($snap) {
  $doc = $snap
  if (-not $doc -or $doc.k.Count -eq 0) {
    throw (Final -m ("Windows cannot read $AppName's window yet: the app has to be started with its accessibility switch. Restart it with the relaunch action (it closes and reopens the $AppName window; your Bots keep running).") -c 'needs_relaunch')
  }
  return $doc
}

function Sidebar($doc) {
  $s = Find $doc { param($x) $x.n -eq 'Bot list' }
  if (-not $s) { $s = Find $doc { param($x) $x.n -eq 'Bots' -and $x.t -eq 'Group' } }
  if (-not $s) {
    # A dialog (the app's settings) covers the sidebar: it is closed, and the
    # action tried again.
    $close = Find $doc { param($x) $x.t -eq 'Button' -and $x.n -eq 'Close dialog' }
    if ($close) { Click-Node $close; Start-Sleep -Milliseconds 400 }
    throw 'Could not find the bot list in the sidebar'
  }
  return $s
}

function Text-Of($node) { (FindAll $node { param($x) $x.t -eq 'Text' -and $x.n }) | ForEach-Object { $_.n } }

# The Bots in the sidebar, in order: name, folder, pinned, and the start of the
# latest message (preview). A folder is a button whose sibling holds a list.
function Bots($doc) {
  $side = Sidebar $doc
  $out = New-Object System.Collections.ArrayList
  $folder = ''
  foreach ($b in (FindAll $side { param($x) $x.t -eq 'Button' -and $x.n })) {
    if ($NotBots -contains $b.n) { continue }
    if ($b.lt -eq 'sortable') { $folder = $b.n; continue } # a folder's header
    $inItem = $b.up -and $b.up.t -eq 'ListItem'
    $pinned = $b.up -and $b.up.n -eq 'Pinned Bots'
    if (-not $inItem -and -not $pinned) {
      $sib = $b.up.k | Where-Object { $_ -ne $b -and (Find $_ { param($x) $x.t -eq 'List' }) } | Select-Object -First 1
      if ($sib) { $folder = $b.n; continue }
    }
    # The name is the button's first text; the rest of its label is what the
    # app says about the Bot ("Main Bot, Working", "Unread activity").
    $texts = @(Text-Of $b)
    $name = if ($texts.Count) { $texts[0] } else { $b.n }
    $preview = if ($texts.Count -gt 1) { $texts[1] } else { '' }
    $status = ''
    if ($b.n.Length -gt $name.Length -and $b.n.StartsWith($name)) { $status = $b.n.Substring($name.Length).Trim(' ', ',') }
    $tags = @($status -split ',\s*' | Where-Object { $_ })
    $main = ($tags -contains 'Main Bot') -or [bool](Find $b { param($x) $x.t -eq 'Image' -and $x.n -eq 'Main Bot' })
    [void]$out.Add([pscustomobject]@{ name = $name; folder = $(if ($pinned) { '' } else { $folder }); pinned = $pinned; preview = $preview; main = $main
      working = ($tags -contains 'Working'); unread = [bool]($tags | Where-Object { $_ -like 'Unread*' }); status = (($tags | Where-Object { $_ -ne 'Main Bot' }) -join ', '); node = $b })
  }
  if ($out.Count -eq 0) { throw 'The bot list in the sidebar is empty' }
  return , $out
}

function Main-Area($doc) { Find $doc { param($x) $x.lt -eq 'main' } }

function Current($doc) {
  $h = Find $doc { param($x) $x.id -eq 'sand-conversation-heading' -or ($x.lt -eq 'heading' -and $x.n) }
  if ($h) { return $h.n }
  return ''
}

# Opens prev again after a look at another chat, so the person's own view of
# the app stays where they left it.
function Restore($prev, $now) {
  if (-not $prev -or $prev -eq $now) { return }
  try {
    # Nobody sees the chat in background mode: it stays where it is.
    if (Is-Background (Window).MainWindowHandle) { return }
    # The click is enough: there is nothing to read back.
    $hit = Bot-Node (Page (Snapshot)) $prev
    Click-Node $hit.node
  } catch {}
}

function Bot-Node($doc, [string]$want) {
  $bots = Bots $doc
  $w = $want.Trim().ToLowerInvariant()
  $hit = $bots | Where-Object { $_.name.ToLowerInvariant() -eq $w } | Select-Object -First 1
  if (-not $hit) { $hit = $bots | Where-Object { $_.name.ToLowerInvariant().StartsWith($w) } | Select-Object -First 1 }
  if (-not $hit) { $hit = $bots | Where-Object { $_.name.ToLowerInvariant().Contains($w) } | Select-Object -First 1 }
  if (-not $hit) { throw (Final -m ("No bot named `"$want`". Available: " + (($bots | ForEach-Object { $_.name }) -join ', ')) -c 'no_bot') }
  return $hit
}

# Clicks a node. A mouse click posted to the window does not activate it the
# way an accessibility click does (Chromium focuses the page for those, which
# brings the window to the front); off screen it changes nothing the person
# sees. The node must be in the window's view (it is scrolled there first);
# otherwise the accessibility click is the fallback.
# Whether the element at a point of the screen is el (or inside it): a click
# by position goes only where the element it means is, never to whatever
# took its place (once that was the voice chat button).
function Is-At($el, $point) {
  try {
    $hit = $AE::FromPoint($point)
    $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
    for ($i = 0; $i -lt 8 -and $hit; $i++) {
      if ([System.Windows.Automation.Automation]::Compare($hit, $el)) { return $true }
      $hit = $walker.GetParent($hit)
    }
  } catch {}
  return $false
}

function Click-Node($node) {
  $h = (Window).MainWindowHandle
  for ($try = 0; $try -lt 2; $try++) {
    $r = $node.el.Current.BoundingRectangle
    $cr = New-Object GrokWin+RECT
    [void][GrokWin]::GetClientRect($h, [ref]$cr)
    if (-not $r.IsEmpty -and $r.Width -gt 0) {
      $pt = New-Object GrokWin+PT
      $pt.X = [int]($r.X + [Math]::Min($r.Width / 2, 40)); $pt.Y = [int]($r.Y + $r.Height / 2)
      $screen = New-Object System.Windows.Point ($pt.X, $pt.Y)
      [void][GrokWin]::ScreenToClient($h, [ref]$pt)
      if ($pt.X -ge 0 -and $pt.Y -ge 0 -and $pt.X -lt $cr.Right -and $pt.Y -lt $cr.Bottom -and (Is-At $node.el $screen)) {
        $l = [IntPtr](($pt.Y -shl 16) -bor ($pt.X -band 0xffff))
        [void][GrokWin]::PostMessage($h, 0x0200, [IntPtr]0, $l) # move
        Start-Sleep -Milliseconds 20
        [void][GrokWin]::PostMessage($h, 0x0201, [IntPtr]1, $l) # left down
        Start-Sleep -Milliseconds 20
        [void][GrokWin]::PostMessage($h, 0x0202, [IntPtr]0, $l) # left up
        return
      }
    }
    try { $node.el.GetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern).ScrollIntoView(); Start-Sleep -Milliseconds 120 } catch { break }
  }
  Keep-Focus { $node.el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
}

# A click that acts (send, answer): never retried after it.
function Invoke-Node($node) { $script:committed = $true; Click-Node $node }

# Opens a bot's chat (when it is not the open one) and returns a fresh snapshot.
# A click in the page brings a window on screen to the front (Chromium
# activates it, and no window style or foreground lock stops that), but not
# one kept off screen. So with background mode chosen (hide), a window the
# person is not using goes back off screen before the click.
function Hide-If-Unused {
  if (-not $A.hide) { return }
  $h = (Window).MainWindowHandle
  if ((Is-Background $h) -or [GrokWin]::GetForegroundWindow() -eq $h) { return }
  Set-Background $true
}

function Open-Bot([string]$want) {
  Hide-If-Unused
  $snap = Snapshot
  $doc = Page $snap
  $hit = Bot-Node $doc $want
  if ((Current $doc) -ne $hit.name) {
    $before = @(Groups $doc | ForEach-Object { $_.label }) -join '|'
    Click-Node $hit.node
    # Done once the heading names the Bot and its messages have replaced the
    # last chat's (or there are none to show): read every 60 ms, up to 5 s.
    $seen = $null
    for ($i = 0; $i -lt 80; $i++) {
      Start-Sleep -Milliseconds 60
      $snap = Snapshot; $doc = Page $snap
      if ((Current $doc) -ne $hit.name) { continue }
      $now = @(Groups $doc | ForEach-Object { $_.label }) -join '|'
      if ($now -and $now -ne $before -and $now -eq $seen) { break } # the same twice: settled
      if (-not $now -and $i -gt 15) { break } # an empty chat
      $seen = $now
    }
  }
  return [pscustomobject]@{ name = $hit.name; doc = $doc }
}

# Notes the app shows over the chat: a plan that cannot send, a chat that
# would not load.
function Notices($doc) {
  $main = Main-Area $doc
  if (-not $main) { return @() }
  $out = @()
  foreach ($x in (FindAll $main { param($x) $x.lt -eq 'note' -or $x.lt -eq 'alert' })) {
    $t = @(Text-Of $x) -join ' '
    if ($t.Trim()) { $out += $t.Trim() }
  }
  return $out
}

function Transcript($doc) {
  $t = Find $doc { param($x) $x.n -eq 'Conversation transcript' }
  if ($t) { return $t }
  return (Main-Area $doc)
}

# The message groups the transcript has rendered, oldest first. Each is a group
# labelled "<sender> <time>". The app renders only recent messages.
# The messages the transcript has rendered, oldest first. Each is an article
# labelled "<sender> <time>" (older builds and test pages: a group). The app
# renders only recent messages. Cards a message carries (a post, a draft)
# follow it in a group labelled "Message actions for <sender> message at <time>".
function Groups($doc) {
  $t = Transcript $doc
  $out = New-Object System.Collections.ArrayList
  if (-not $t) { return , $out }
  $arts = FindAll $t { param($x) $x.lt -eq 'article' -and $x.n -match $MsgRe -and -not ($x.up -and $x.up.lt -eq 'article') }
  if ($arts.Count -eq 0) { $arts = FindAll $t { param($x) $x.t -ne 'Button' -and $x.t -ne 'Text' -and $x.n -match $MsgRe -and $x.n -notlike 'Message actions*' } }
  foreach ($g in $arts) {
    if ($g.n -match $MsgRe) { [void]$out.Add([pscustomobject]@{ node = $g; label = $g.n; sender = ($Matches[1] -replace "^Message from ", ""); time = $Matches[2]; cards = New-Object System.Collections.ArrayList }) }
  }
  foreach ($x in (FindAll $t { param($x) $x.n -like 'Message actions for * message at *' })) {
    $at = ($x.n -replace '^.* message at ', '').Trim()
    for ($i = $out.Count - 1; $i -ge 0; $i--) { if ($out[$i].time -eq $at) { [void]$out[$i].cards.Add($x); break } }
  }
  return , $out
}

# Markdown from the accessibility tree: blocks (paragraph groups, lists,
# headings) on lines of their own, inline pieces (text, bold, links) run
# together, as the app shows them.
$InlineTypes = @('Text', 'Hyperlink')
$BulletRe = '^\s*(\d+[.)]|[\u2022\u25e6\u25aa\u2023\u2043\-])\s*$'
# A chip in a line of text (a pull request, a file): a button among the
# paragraph's words, drawn in place as its label. Its name may end with the
# site it is on in brackets, which the app shows as an icon.
# A row of answer buttons (a question's choices) has more buttons than words.
function Is-Chip($x) {
  if (-not ($x.t -eq 'Button' -and $x.n -and $x.up)) { return $false }
  $words = @($x.up.k | Where-Object { $_.t -eq 'Text' -and $_.lt -ne 'time' -and ($_.n -or $_.k.Count) }).Count
  $buttons = @($x.up.k | Where-Object { $_.t -eq 'Button' -and $_.n }).Count
  return $words -gt 0 -and $buttons -le $words
}
function Chip-Label([string]$s) { return ($s -replace '\s\([A-Z][\w .]{0,20}\)$', '').Trim() }
function Is-Inline($x) { return (($InlineTypes -contains $x.t) -or (Is-Chip $x)) -and $x.lt -ne 'heading' -and $x.lt -ne 'time' }
function Skip-Node($x) { return $x.t -eq 'Image' -or $x.lt -eq 'time' -or ($x.t -eq 'Button' -and $x.n -match '^(Copy|More actions|Message actions|Open post)') }

function Inline($x) {
  if (Skip-Node $x) { return '' }
  if (Is-Chip $x) { return '**' + (Chip-Label $x.n) + '**' }
  if ($x.t -eq 'Hyperlink') {
    $label = (($x.k | ForEach-Object { Inline $_ }) -join '').Trim()
    if (-not $label) { $label = $x.n }
    if ($x.v -match '^https?://') { return "[$label]($($x.v))" }
    return $label
  }
  if ($x.k.Count -gt 0) {
    $inner = ($x.k | ForEach-Object { Inline $_ }) -join ''
    switch ($x.lt) {
      'strong' { if ($inner.Trim()) { return '**' + $inner.Trim() + '**' + $(if ($inner.EndsWith(' ')) { ' ' } else { '' }) } }
      'emphasis' { if ($inner.Trim()) { return '_' + $inner.Trim() + '_' } }
      'code' { if ($inner.Trim()) { return '`' + $inner + '`' } }
    }
    return $inner
  }
  $s = [string]$x.n
  if ($s -match $BulletRe) { return '' } # a bullet or number the list already gives
  if ($x.t -eq 'Button') { return '' }
  return $s
}

function Blocks($x, $out) {
  if (Skip-Node $x) { return }
  if ($x.lt -eq 'heading') { [void]$out.Add('### ' + (Inline $x).Trim()); return }
  if ($x.t -eq 'List') {
    $n = 0
    $ordered = $false
    foreach ($li in $x.k) {
      if ($li.t -ne 'ListItem') { continue }
      $n++
      $first = $li.k | Where-Object { $_.t -eq 'Text' } | Select-Object -First 1
      if ($first -and $first.n -match '^\s*\d+[.)]\s*$') { $ordered = $true }
      $kids = @($li.k | Where-Object { -not ($_.t -eq 'Text' -and $_.n -match $BulletRe) })
      $inl = (($kids | Where-Object { Is-Inline $_ } | ForEach-Object { Inline $_ }) -join '').Trim()
      $marker = if ($ordered) { "$n." } else { '-' }
      [void]$out.Add("$marker $inl")
      foreach ($k in ($kids | Where-Object { -not (Is-Inline $_) })) {
        $sub = New-Object System.Collections.ArrayList
        Blocks $k $sub
        foreach ($l in $sub) { [void]$out.Add('    ' + ($l -replace "`n", "`n    ")) }
      }
    }
    [void]$out.Add('')
    return
  }
  if (Is-Inline $x) { $t = (Inline $x).Trim(); if ($t) { [void]$out.Add($t); [void]$out.Add('') }; return }
  # A block: runs of inline children are one paragraph each.
  $run = ''
  foreach ($k in $x.k) {
    if (Is-Inline $k) { $run += (Inline $k); continue }
    if ($run.Trim()) { [void]$out.Add($run.Trim()); [void]$out.Add('') }
    $run = ''
    Blocks $k $out
  }
  if ($run.Trim()) { [void]$out.Add($run.Trim()); [void]$out.Add('') }
}

function Markdown-Of($x) {
  $lines = New-Object System.Collections.ArrayList
  Blocks $x $lines
  $text = ($lines -join "`n") -replace "(`n\s*){3,}", "`n`n"
  # List items stay together: no blank line between two items.
  $text = $text -replace "(?m)^((?:-|\d+\.) .*)`n`n(?=(?:-|\d+\.) )", "`$1`n"
  return $text.Trim()
}

# A card a message carries, as a quote: its title, then its text.
# A card a message carries, as data the page draws: a post (author, handle,
# when, text, the link it shows, its counts), a draft reply, or any other
# card by its title and text.
function Card-Of($region) {
  $open = Find $region { param($x) $x.t -eq 'Button' -and $x.n -like 'Open post by *' }
  $card = [ordered]@{ kind = 'card'; title = [string]$region.n; text = '' }
  if ($region.n -like 'Draft reply*') { $card.kind = 'draft' }
  elseif ($region.n -like 'Replied to*') { $card.kind = 'replied' }
  elseif ($open) { $card.kind = 'post' }
  if ($open) {
    $card.author = (@(Text-Of $open) | Select-Object -First 1)
    $card.verified = [bool](Find $open { param($x) $x.t -eq 'Image' -and $x.n -like 'Verified*' })
    if ($open.n -match ' on (\S+)$') { $card.site = $Matches[1] }
  }
  # The line under the author: "@" "handle" " - 6h", straight under the card.
  $line = (($region.k | Where-Object { $_.t -eq 'Text' -and $_.k.Count -eq 0 }) | ForEach-Object { $_.n }) -join ''
  if ($line -match '@(\S+)') { $card.handle = $Matches[1] }
  if ($line -match '\u00b7\s*(.+)$') { $card.ago = $Matches[1].Trim() }
  # Its text: the group of text and inline links (a link shows its own words).
  $bodies = @($region.k | Where-Object { $_.t -eq 'Group' -and (Find $_ { param($x) $x.t -eq 'Text' }) })
  $parts = @()
  foreach ($b in $bodies) {
    $t = (($b.k | ForEach-Object { if ($_.t -eq 'Button') { $_.n } elseif ($_.t -eq 'Text') { $_.n } else { (@(Text-Of $_) -join '') } }) -join '').Trim()
    if ($t -and $t -ne $card.author) { $parts += $t }
  }
  $card.text = ($parts -join "`n`n")
  # A link preview: a button holding the site and the page's title.
  $preview = $region.k | Where-Object { $_.t -eq 'Button' -and @(Text-Of $_).Count -ge 2 -and $_ -ne $open } | Select-Object -First 1
  if ($preview) { $tt = @(Text-Of $preview); $card.link = [ordered]@{ site = $tt[0]; title = $tt[1] } }
  $stats = @(FindAll $region { param($x) $x.t -eq 'Image' -and $x.n -match '^\S+ (replies|reply|reposts|repost|likes|like|views|view)$' } | ForEach-Object { $_.n })
  if ($stats.Count) { $card.stats = $stats }
  if (-not $card.text -and $card.kind -ne 'post') { $card.text = Markdown-Of $region }
  return [pscustomobject]$card
}

function Parse-Group($g) {
  # A line the app puts in the chat for a message from another exchange
  # ("Message from" and a button that opens it): a notice, not a reply.
  $open = Find $g.node { param($x) $x.t -eq 'Button' -and $x.n -like 'Open exchange with *' }
  if ($open -and (Find $g.node { param($x) $x.t -eq 'Text' -and $x.n -eq 'Message from' }) -and -not (Find $g.node { param($x) $x -ne $g.node -and $x.lt -eq 'article' })) {
    return [pscustomobject][ordered]@{ sender = ($open.n -replace '^Open exchange with ', ''); time = $g.time; text = ''; kind = 'relay' }
  }
  # The message's own content: inside the inner article named "<sender> <text>"
  # (or the group itself on older builds), without the sender's name line.
  $inner = Find $g.node { param($x) $x -ne $g.node -and $x.lt -eq 'article' }
  $root = if ($inner) { $inner } else { $g.node }
  $parts = @($root.k | Where-Object { -not ($_.k.Count -eq 1 -and $_.k[0].t -eq 'Text' -and $_.k[0].n -eq $g.sender) -and -not ($_.t -eq 'Text' -and ($_.n -eq $g.sender -or $_.n -match $TimeRe)) })
  $body = New-Object System.Collections.ArrayList
  foreach ($p in $parts) { Blocks $p $body }
  $text = (($body -join "`n") -replace "(`n\s*){3,}", "`n`n") -replace "(?m)^((?:-|\d+\.) .*)`n`n(?=(?:-|\d+\.) )", "`$1`n"
  $text = $text.Trim()
  if (-not $inner) { $text = ($text -split "`n" | Where-Object { $_.Trim() -notmatch $TimeRe -and $_.Trim() -ne $g.sender }) -join "`n"; $text = ($text -replace "(`n\s*){3,}", "`n`n").Trim() }
  # Cards: regions inside the message, and in the groups that follow it.
  $cards = @()
  $seenCards = @{}
  $regions = New-Object System.Collections.ArrayList
  foreach ($r in (FindAll $g.node { param($x) $x.lt -eq 'region' })) { [void]$regions.Add($r) }
  foreach ($grp in $g.cards) { foreach ($r in (FindAll $grp { param($x) $x.lt -eq 'region' })) { [void]$regions.Add($r) } }
  foreach ($c in $regions) {
    if (-not $c -or $c.lt -ne 'region') { continue }
    $cd = Card-Of $c
    $key = $cd.kind + '|' + $cd.author + '|' + $cd.text
    if ($seenCards[$key]) { continue }
    $seenCards[$key] = $true
    $cards += $cd
  }
  # Without its cards the message's own text is only what was written.
  if ($inner) {
    $own = New-Object System.Collections.ArrayList
    foreach ($p in $parts) { if (-not ($p.lt -eq 'region' -or (Find $p { param($x) $x.lt -eq 'region' }))) { Blocks $p $own } }
    $text = ((($own -join "`n") -replace "(`n\s*){3,}", "`n`n") -replace "(?m)^((?:-|\d+\.) .*)`n`n(?=(?:-|\d+\.) )", "`$1`n").Trim()
  }
  # A multiple-choice question: option buttons outside any card.
  $choices = New-Object System.Collections.ArrayList
  foreach ($b in (FindAll $g.node { param($x) $x.t -eq 'Button' -and $x.n })) {
    $inCard = $false
    for ($u = $b.up; $u -and $u -ne $g.node; $u = $u.up) { if ($u.lt -eq 'region' -or $u.t -eq 'Hyperlink') { $inCard = $true; break } }
    if ($inCard -or (Is-Chip $b) -or $b.n -eq 'Dismiss question' -or $b.n -match '^(Copy|More actions|Open|Message actions|Replied to|Share|View )') { continue }
    [void]$choices.Add($b.n)
  }
  $m = [ordered]@{ sender = $g.sender; time = $g.time; text = $text }
  if ($cards.Count) { $m.cards = @($cards) }
  if ($choices.Count) {
    $lastLine = ($text -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
    $m.question = if ($lastLine) { $lastLine.Trim() } else { '' }
    $m.choices = @($choices)
  }
  return [pscustomobject]$m
}

# The Bot's details beside its chat, when the app shows them: its computer,
# routines and voice.
function Details($doc) {
  $d = Find $doc { param($x) $x.n -eq 'Conversation details' -and $x.lt -eq 'complementary' }
  if (-not $d) { return $null }
  $out = [ordered]@{}
  $comp = Find $d { param($x) $x.t -eq 'List' -and $x.n -eq 'Computer' }
  if ($comp) { $t = @(Text-Of $comp); if ($t.Count -gt 1) { $out.computer = $t[1] } elseif ($t.Count) { $out.computer = $t[0] } }
  $rt = Find $d { param($x) $x.t -eq 'List' -and $x.n -eq 'Routines' }
  if ($rt) {
    $out.routines = @($rt.k | Where-Object { $_.t -eq 'ListItem' } | ForEach-Object { $t = @(Text-Of $_); [ordered]@{ name = $(if ($t.Count) { $t[0] } else { '' }); state = $(if ($t.Count -gt 1) { $t[1] } else { '' }) } })
  }
  $voice = Find $d { param($x) $x.t -eq 'Button' -and $x.n -eq 'Voice' }
  if ($voice -and $voice.h) { $out.voice = $voice.h }
  return [pscustomobject]$out
}

function Last-Index($groups, [string]$label) {
  for ($i = $groups.Count - 1; $i -ge 0; $i--) { if ($groups[$i].label -eq $label) { return $i } }
  return -1
}

# The message a marker names. The app first shows a sent message with the
# time it was typed and then with the time its server gives it, so a marker
# can go stale: then it is the person's last message with the same text, else
# their last one within a minute of the marker's time.
function Find-Sent($groups, [string]$label, [string]$text) {
  $i = Last-Index $groups $label
  if ($i -ge 0) { return $i }
  $want = ($text -replace '\s+', ' ').Trim()
  if ($want) {
    for ($k = $groups.Count - 1; $k -ge 0; $k--) {
      if ($groups[$k].sender -ne 'You') { continue }
      $t = ((Parse-Group $groups[$k]).text -replace '\s+', ' ').Trim()
      if ($t -eq $want) { return $k }
    }
  }
  if ($label -match $MsgRe) {
    try {
      $at = [DateTime]::Parse($Matches[2])
      for ($k = $groups.Count - 1; $k -ge 0; $k--) {
        if ($groups[$k].sender -eq 'You' -and [Math]::Abs(([DateTime]::Parse($groups[$k].time) - $at).TotalSeconds) -le 60) { return $k }
      }
    } catch {}
  }
  return -1
}

function Prompt-Box($doc) {
  $p = Find $doc { param($x) $x.t -eq 'Edit' -and $x.n -eq 'Prompt' }
  if (-not $p) { throw 'Could not find the message box' }
  return $p
}

# Whether the window is kept off screen (background mode).
function Is-Background($h) {
  $r = New-Object GrokWin+RECT
  [void][GrokWin]::GetWindowRect($h, [ref]$r)
  return $r.Left -le ($Off + 1000) -and $r.Top -le ($Off + 1000)
}

# Moves the window off screen and out of the taskbar (on), or back to where
# it was (off). Its place is kept in a file between the two.
function Set-Background([bool]$on) {
  $h = (Window).MainWindowHandle
  $ex = [GrokWin]::GetWindowLong($h, -20)
  if ($on) {
    if (-not (Is-Background $h)) {
      $r = New-Object GrokWin+RECT
      [void][GrokWin]::GetWindowRect($h, [ref]$r)
      if ($r.Right - $r.Left -gt 200) {
        New-Item -ItemType Directory -Force $StateDir | Out-Null
        @{ x = $r.Left; y = $r.Top; w = $r.Right - $r.Left; h = $r.Bottom - $r.Top } | ConvertTo-Json -Compress | Set-Content -Encoding ascii $StateFile
      }
    }
    [void][GrokWin]::ShowWindow($h, 0)
    [void][GrokWin]::SetWindowLong($h, -20, ($ex -bor 0x80) -band (-bnot 0x40000)) # a tool window: no taskbar button
    [void][GrokWin]::ShowWindow($h, 4) # shown (so the page keeps running), not restored to the front
    [void][GrokWin]::SetWindowPos($h, [IntPtr]1, $Off, $Off, 1280, 860, 0x0010)
  } else {
    $w = $null
    try { $w = Get-Content -Raw $StateFile | ConvertFrom-Json } catch {}
    [void][GrokWin]::ShowWindow($h, 0)
    [void][GrokWin]::SetWindowLong($h, -20, ($ex -band (-bnot 0x80)) -bor 0x40000)
    # Back where it was, if that is still on a screen.
    $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
    if ($w -and ([int]$w.x + 100) -lt $vs.Right -and ([int]$w.x + [int]$w.w - 100) -gt $vs.Left -and [int]$w.y -ge $vs.Top -and ([int]$w.y + 40) -lt $vs.Bottom) { [void][GrokWin]::SetWindowPos($h, [IntPtr]::Zero, [int]$w.x, [int]$w.y, [int]$w.w, [int]$w.h, 0x0004) }
    else { [void][GrokWin]::SetWindowPos($h, [IntPtr]::Zero, 80, 80, 1280, 860, 0x0004) }
    [void][GrokWin]::ShowWindow($h, 5)
    Front ([pscustomobject]@{ MainWindowHandle = $h })
  }
}

# Runs fn (a click in the app) and gives the keyboard back to the window that
# had it: a click makes Chromium bring its window to the front.
function Keep-Focus([scriptblock]$fn) {
  $prev = [GrokWin]::GetForegroundWindow()
  & $fn
  $h = (Window).MainWindowHandle
  if (Is-Background $h) { return } # off screen, the app does not take the keyboard; Give-Back checks at the end
  Start-Sleep -Milliseconds 120
  if ($prev -ne [IntPtr]::Zero -and $prev -ne $h -and [GrokWin]::GetForegroundWindow() -eq $h) {
    for ($i = 0; $i -lt 3 -and [GrokWin]::GetForegroundWindow() -ne $prev; $i++) {
      [GrokWin]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)
      [GrokWin]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)
      [void][GrokWin]::SetForegroundWindow($prev)
      Start-Sleep -Milliseconds 80
    }
    # Behind the window that has the keyboard again, unless it is off screen.
    if (-not (Is-Background $h)) { [void][GrokWin]::SetWindowPos($h, [IntPtr]1, 0, 0, 0, 0, 0x0013) }
  }
}

# Brings the window to the front: Windows lets a background program do that
# only right after a key press, so it taps Alt first.
function Front($p) {
  $h = $p.MainWindowHandle
  if ([GrokWin]::IsIconic($h)) { [void][GrokWin]::ShowWindow($h, 9) }
  for ($i = 0; $i -lt 3 -and [GrokWin]::GetForegroundWindow() -ne $h; $i++) {
    [GrokWin]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)
    [GrokWin]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)
    [void][GrokWin]::SetForegroundWindow($h)
    Start-Sleep -Milliseconds 200
  }
  if ([GrokWin]::GetForegroundWindow() -ne $h) { throw (Final -m ("Windows would not bring $AppName to the front, so nothing was typed. Click its window and try again.") -c 'not_front') }
}

# Puts text on the clipboard for the duration of fn, then puts back the text
# that was there (other kinds of clipboard content are not kept).
function With-Clipboard([string]$text, [scriptblock]$fn) {
  $saved = $null
  try { if ([System.Windows.Forms.Clipboard]::ContainsText()) { $saved = [System.Windows.Forms.Clipboard]::GetText() } } catch {}
  [System.Windows.Forms.Clipboard]::SetText($text)
  try { & $fn } finally {
    Start-Sleep -Milliseconds 150
    try { if ($null -ne $saved) { [System.Windows.Forms.Clipboard]::SetText($saved) } else { [System.Windows.Forms.Clipboard]::Clear() } } catch {}
  }
}

$Actions = @{
  # Never needs the page: says what is installed and running.
  status = {
    $path = Exe-Path
    $version = $null
    $icon = $null
    if ($path) {
      $version = (Get-Item $path).VersionInfo.ProductVersion
      try {
        Add-Type -AssemblyName System.Drawing
        $ic = [System.Drawing.Icon]::ExtractAssociatedIcon($path)
        $ms = New-Object System.IO.MemoryStream
        $ic.ToBitmap().Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        $icon = 'data:image/png;base64,' + [Convert]::ToBase64String($ms.ToArray())
      } catch {}
    }
    $p = Main-Process
    $any = Get-Process -Name $AppName -ErrorAction SilentlyContinue | Select-Object -First 1
    $switched = $false
    $readable = $false
    if ($p) {
      try { $cmd = (Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)").CommandLine; $switched = $cmd -like "*$Switch*" } catch {}
      try { $null = Page (Snapshot); $readable = $true } catch {}
    }
    $bg = [bool]($p -and (Is-Background $p.MainWindowHandle))
    [ordered]@{ background = $bg; platform = 'windows'; installed = [bool]$path; path = $path; version = $version; running = [bool]$any; window = [bool]$p; pid = $(if ($any) { $any.Id } else { $null }); readable = $readable; accessibilitySwitch = $switched; icon = $icon }
  }

  # Closes the app and starts it again with the accessibility switch.
  relaunch = {
    $path = Exe-Path
    if (-not $path) { throw (Final -m ("$AppName is not installed.") -c 'not_installed') }
    Get-Process -Name $AppName -ErrorAction SilentlyContinue | Stop-Process -Force
    for ($i = 0; $i -lt 40 -and (Get-Process -Name $AppName -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 250 }
    Start-Process -FilePath $path -ArgumentList $Switches | Out-Null
    for ($i = 0; $i -lt 80; $i++) {
      Start-Sleep -Milliseconds 500
      try { $null = Bots (Page (Snapshot)); if ($A.background) { Set-Background $true }; return [ordered]@{ relaunched = $true; readable = $true } } catch {}
    }
    [ordered]@{ relaunched = $true; readable = $false }
  }

  # Background mode, kept up while the person uses their computer: when they
  # bring the app up themselves (start it again, its tray icon, Alt+Tab) its
  # window comes back where it was; when they close or minimize it, it goes
  # back off screen, still running for this script. Run every second or two.
  tend = {
    $p = Main-Process
    if (-not $p) { return [ordered]@{ state = 'closed' } }
    $h = $p.MainWindowHandle
    $fg = [GrokWin]::GetForegroundWindow()
    $quiet = ([DateTime]::Now - $script:lastActionAt).TotalSeconds -gt 6
    if (Is-Background $h) {
      if ($fg -eq $h -and $quiet) { Set-Background $false; return [ordered]@{ state = 'shown' } }
      return [ordered]@{ state = 'background' }
    }
    if (-not [GrokWin]::IsWindowVisible($h) -or [GrokWin]::IsIconic($h)) {
      if ([GrokWin]::IsIconic($h)) { [void][GrokWin]::ShowWindow($h, 4) } # restored first, so its real place is kept
      Set-Background $true
      return [ordered]@{ state = 'background' }
    }
    # Shown because the person brought it up: once they have left it for a
    # few seconds it goes back off screen, so a click from elsewhere never
    # brings it to the front.
    if ($fg -eq $h) { $script:leftAt = $null; return [ordered]@{ state = 'shown' } }
    if (-not $script:leftAt) { $script:leftAt = [DateTime]::Now }
    if (([DateTime]::Now - $script:leftAt).TotalSeconds -ge 4) { $script:leftAt = $null; Set-Background $true; return [ordered]@{ state = 'background' } }
    [ordered]@{ state = 'shown' }
  }

  # Background mode: the app keeps running, its window off screen and out of
  # the taskbar, so chats are read and written without it ever showing.
  # on false puts the window back where it was and brings it to the front.
  background = {
    $on = [bool]$A.on
    $p = Main-Process
    $switched = $false
    if ($p) { try { $switched = (Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)").CommandLine -like "*--disable-renderer-backgrounding*" } catch {} }
    if ($on -and (-not $p -or -not $switched)) {
      # Started, or restarted, with the switches a hidden page needs.
      $path = Exe-Path
      if (-not $path) { throw (Final -m ("$AppName is not installed.") -c 'not_installed') }
      Get-Process -Name $AppName -ErrorAction SilentlyContinue | Stop-Process -Force
      for ($i = 0; $i -lt 40 -and (Get-Process -Name $AppName -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 250 }
      Start-Process -FilePath $path -ArgumentList $Switches -WindowStyle Minimized | Out-Null
      for ($i = 0; $i -lt 80 -and -not (Main-Process); $i++) { Start-Sleep -Milliseconds 250 }
    }
    if (-not (Main-Process)) { throw (Final -m ("$AppName is not running.") -c 'not_running') }
    $prevFg = [GrokWin]::GetForegroundWindow()
    Set-Background $on
    $readable = $false
    for ($i = 0; $i -lt 60 -and -not $readable; $i++) { try { $null = Bots (Page (Snapshot)); $readable = $true } catch { Start-Sleep -Milliseconds 500 } }
    if ($on) {
      # A freshly started app takes the keyboard when its page is ready, a
      # moment later: it is given back for a few seconds.
      $h = (Window).MainWindowHandle
      for ($i = 0; $i -lt 15; $i++) {
        if ([GrokWin]::GetForegroundWindow() -eq $h -and $prevFg -ne $h -and $prevFg -ne [IntPtr]::Zero) {
          [GrokWin]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)
          [GrokWin]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)
          [void][GrokWin]::SetForegroundWindow($prevFg)
        }
        Start-Sleep -Milliseconds 200
      }
    }
    [ordered]@{ background = $on; readable = $readable }
  }

  # The plan and how much of its weekly allowance is used, as the account
  # menu and its Usage settings show them. It opens that menu (and the
  # settings, for when it resets) and closes them again, so it runs only when
  # the window is off screen, unless force.
  usage = {
    $h = (Window).MainWindowHandle
    if (-not $A.force -and -not (Is-Background $h)) { return [ordered]@{ skipped = $true } }
    $doc = Page (Snapshot)
    # The account button sits just before Connect apps at the foot of the sidebar.
    $connect = Find $doc { param($x) $x.t -eq 'Button' -and $x.n -eq 'Connect apps' }
    $account = $null
    if ($connect) {
      $sib = @($connect.up.k)
      $i = [Array]::IndexOf($sib, $connect)
      for ($k = $i - 1; $k -ge 0 -and -not $account; $k--) { if ($sib[$k].t -eq 'Button' -and $sib[$k].n) { $account = $sib[$k] } }
    }
    if (-not $account) { throw 'Could not find the account menu' }
    $item = { Find (Page (Snapshot)) { param($x) $x.lt -eq 'menu item' -and $x.n -match '\d+% used$' } }
    $mi = & $item
    if (-not $mi) {
      Click-Node $account
      for ($i = 0; $i -lt 20 -and -not ($mi = & $item); $i++) { Start-Sleep -Milliseconds 100 }
    }
    if (-not $mi) { throw 'The account menu shows no usage' }
    $out = [ordered]@{}
    if ($mi.n -match '^(.*?)\s*(\d+)% used$') { $out.plan = $Matches[1].Trim(); $out.percent = [int]$Matches[2] }
    # Its settings say when the week resets.
    Click-Node $mi
    $meter = $null
    for ($i = 0; $i -lt 30 -and -not $meter; $i++) {
      Start-Sleep -Milliseconds 100
      $d2 = Page (Snapshot)
      $meter = Find $d2 { param($x) $x.n -match '^Weekly usage: \d+% used' }
    }
    if ($meter) {
      if ($meter.n -match '(\d+)% used') { $out.percent = [int]$Matches[1] }
      $reset = Find $d2 { param($x) $x.t -eq 'Text' -and $x.n -match '^Resets ' }
      if ($reset) { $out.resets = $reset.n }
      $period = Find $d2 { param($x) $x.t -eq 'Text' -and $x.n -match 'of your weekly limit' }
      if ($period -and $period.n -match '\u00b7\s*(.+)$') { $out.period = $Matches[1].Trim() }
      $close = Find $d2 { param($x) $x.t -eq 'Button' -and $x.n -eq 'Close dialog' }
      if ($close) { Click-Node $close }
    }
    $out
  }

  # A voice chat with a Bot, started or ended only when asked: on starts one
  # with the Bot (Start voice chat; the app uses this computer's microphone
  # and speakers), off ends the one in progress. Each click goes only where
  # its button is.
  voice = {
    $endRe = '^(End call|Hang up|End voice chat|Leave voice chat)$'
    if ($A.on) {
      $o = Open-Bot ([string]$A.agent)
      if (Find $o.doc { param($x) $x.t -eq 'Button' -and $x.n -match $endRe }) { return [ordered]@{ agent = $o.name; voice = $true } }
      $start = Find $o.doc { param($x) $x.t -eq 'Button' -and $x.n -eq 'Start voice chat' }
      # The app offers voice chat only while the message box is empty (a
      # draft puts Send in its place). The draft is cleared only when asked.
      if (-not $start) {
        $box = Prompt-Box $o.doc
        $draft = ''
        try { $draft = [string]$box.el.GetCurrentPropertyValue([System.Windows.Automation.ValuePattern]::ValueProperty) } catch {}
        if ($draft.Trim() -and -not $A.clear) { throw (Final -m ("$($o.name) has an unsent message in its box (`"$($draft.Trim())`"), and Grok Bot offers voice chat only when the box is empty") -c 'draft') }
        if ($draft.Trim()) {
          $box.el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue('')
          for ($i = 0; $i -lt 15 -and -not $start; $i++) { Start-Sleep -Milliseconds 100; $start = Find (Page (Snapshot)) { param($x) $x.t -eq 'Button' -and $x.n -eq 'Start voice chat' } }
        }
      }
      if (-not $start) { throw (Final -m ("$($o.name)'s chat shows no voice chat button") -c 'no_voice') }
      Invoke-Node $start
      $on = $false
      for ($i = 0; $i -lt 40 -and -not $on; $i++) {
        Start-Sleep -Milliseconds 150
        $d = Page (Snapshot)
        $on = [bool](Find $d { param($x) ($x.t -eq 'Button' -and $x.n -match $endRe) -or $x.n -eq 'Voice chat in progress' })
      }
      return [ordered]@{ agent = $o.name; voice = $on }
    }
    $doc = Page (Snapshot)
    $end = Find $doc { param($x) $x.t -eq 'Button' -and $x.n -match $endRe }
    if (-not $end) { return [ordered]@{ voice = $false } }
    Invoke-Node $end
    Start-Sleep -Milliseconds 400
    [ordered]@{ voice = [bool](Find (Page (Snapshot)) { param($x) $x.t -eq 'Button' -and $x.n -match $endRe }) }
  }

  list_agents = {
    $doc = Page (Snapshot)
    $bots = Bots $doc
    # A pinned Bot is listed by name only: the open chat gives its latest
    # message when it is that Bot's.
    $cur = Current $doc
    $open = $bots | Where-Object { $_.name -eq $cur -and -not $_.preview } | Select-Object -First 1
    if ($open) {
      $gs = Groups $doc
      if ($gs.Count) {
        $m = Parse-Group $gs[$gs.Count - 1]
        $t = (($m.text -replace '\[([^\]]*)\]\([^)]*\)', '$1') -replace '[*_`>#]', '' -replace '\s+', ' ').Trim()
        if ($m.sender -eq 'You') { $t = 'You: ' + $t }
        if ($t.Length -gt 200) { $t = $t.Substring(0, 200) }
        $open.preview = $t
      }
    }
    [ordered]@{ current = $cur; agents = @($bots | ForEach-Object { $_.name }); bots = @($bots | ForEach-Object { [ordered]@{ name = $_.name; folder = $_.folder; pinned = $_.pinned; preview = $_.preview; main = $_.main; working = $_.working; unread = $_.unread; status = $_.status } }); notices = @(Notices $doc) }
  }

  read = {
    # peek: a repeated look for a reply, which never switches the chat of a
    # window the person can see.
    if ($A.peek -and $A.agent) {
      $d0 = Page (Snapshot)
      if (-not (Is-Background (Window).MainWindowHandle) -and (Current $d0) -ne (Bot-Node $d0 ([string]$A.agent)).name) {
        return [ordered]@{ agent = [string]$A.agent; messages = @(); skipped = $true }
      }
    }
    $prev = $null
    if ($A.agent) { if ($A.restore) { $prev = Current (Page (Snapshot)) }; $o = Open-Bot ([string]$A.agent); $name = $o.name; $doc = $o.doc }
    else { $doc = Page (Snapshot); $name = Current $doc }
    $count = if ($A.count) { [int]$A.count } else { 10 }
    $gs = Groups $doc
    $from = [Math]::Max(0, $gs.Count - $count)
    $msgs = @(); for ($i = $from; $i -lt $gs.Count; $i++) { $msgs += Parse-Group $gs[$i] }
    $res = [ordered]@{ agent = $name; messages = $msgs; notices = @(Notices $doc); details = (Details $doc)
      voice = [bool](Find $doc { param($x) ($x.t -eq 'Button' -and $x.n -match '^(End call|Hang up|End voice chat|Leave voice chat)$') -or $x.n -eq 'Voice chat in progress' }) }
    Restore $prev $name
    $res
  }

  # Opens a Bot's chat (puts the person's view back after a reply was read).
  open = {
    # Putting the person's chat back is for an app they cannot see.
    if ($A.restore -and -not (Is-Background (Window).MainWindowHandle)) { return [ordered]@{ agent = $null } }
    $o = Open-Bot ([string]$A.agent)
    [ordered]@{ agent = $o.name }
  }

  # Messages after the group labelled marker ("<sender> <time>"). Only pass
  # agent when it is fine to click: polls do not, so they never fight the user.
  after = {
    # A wait never switches the chat of a window the person can see: it
    # reads the open one, and finds nothing when that is another Bot's.
    $switch = $A.agent -and (Is-Background (Window).MainWindowHandle)
    if ($switch) { $doc = (Open-Bot ([string]$A.agent)).doc } else { $doc = Page (Snapshot) }
    $gs = Groups $doc
    $i = Find-Sent $gs ([string]$A.marker) ([string]$A.text)
    $msgs = @(); if ($i -ge 0) { for ($k = $i + 1; $k -lt $gs.Count; $k++) { $msgs += Parse-Group $gs[$k] } }
    [ordered]@{ found = ($i -ge 0); messages = $msgs; marker = $(if ($i -ge 0) { $gs[$i].label } else { $null }) }
  }

  send = {
    $message = [string]$A.message
    if (-not $message.Trim()) { throw (Final -m ('The message is empty') -c 'empty') }
    $prev = Current (Page (Snapshot))
    $o = Open-Bot ([string]$A.agent)
    $doc = $o.doc
    $blocked = @(Notices $doc) | Where-Object { $_ -match 'Upgrade your plan|doesn.t include' } | Select-Object -First 1
    if ($blocked) { throw (Final -m ("$AppName will not send messages from this account: $blocked") -c 'plan') }
    $seen = @{}; foreach ($g in (Groups $doc)) { $seen[$g.label] = $true }
    $box = Prompt-Box $doc
    # The message goes into the box and out with its Send button, without the
    # keyboard or the window coming to the front. Typing it in is the fallback.
    $typed = $false
    try {
      Keep-Focus { $box.el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($message) }
      $sendBtn = $null
      for ($i = 0; $i -lt 40 -and -not $sendBtn; $i++) {
        Start-Sleep -Milliseconds 40
        $sendBtn = Find (Page (Snapshot)) { param($x) $x.t -eq 'Button' -and $x.n -eq 'Send message' }
      }
      if ($sendBtn) {
        # Enter posted to the window sends it (the box has the page's focus
        # once its value is set); a posted click on Send does not always.
        # The Send button by accessibility is the fallback.
        $script:committed = $true
        $h = (Window).MainWindowHandle
        [void][GrokWin]::PostMessage($h, 0x0100, [IntPtr]0x0D, [IntPtr]0x001C0001)
        [void][GrokWin]::PostMessage($h, 0x0102, [IntPtr]0x0D, [IntPtr]0x001C0001)
        [void][GrokWin]::PostMessage($h, 0x0101, [IntPtr]0x0D, [IntPtr]0xC01C0001)
        $gone = $false
        for ($i = 0; $i -lt 30 -and -not $gone; $i++) {
          Start-Sleep -Milliseconds 100
          $gone = -not (Find (Page (Snapshot)) { param($x) $x.t -eq 'Button' -and $x.n -eq 'Send message' })
        }
        if (-not $gone) {
          $sendBtn = Find (Page (Snapshot)) { param($x) $x.t -eq 'Button' -and $x.n -eq 'Send message' }
          if ($sendBtn) { Keep-Focus { $sendBtn.el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() } }
        }
        $typed = $true
      }
    } catch {}
    if (-not $typed) {
      $box = Prompt-Box (Page (Snapshot))
      Front (Window)
      $box.el.SetFocus()
      Start-Sleep -Milliseconds 200
      $script:committed = $true
      With-Clipboard $message {
        [System.Windows.Forms.SendKeys]::SendWait('^a')
        [System.Windows.Forms.SendKeys]::SendWait('{BACKSPACE}')
        [System.Windows.Forms.SendKeys]::SendWait('^v')
        Start-Sleep -Milliseconds 400
      }
      if ([GrokWin]::GetForegroundWindow() -ne (Window).MainWindowHandle) { throw (Final -m ("$AppName lost focus before the message was sent. Check its message box before sending again.") -c 'not_front') }
      [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
    }
    for ($i = 0; $i -lt 120; $i++) {
      Start-Sleep -Milliseconds 50
      try { $gs = Groups (Page (Snapshot)) } catch { continue }
      for ($k = $gs.Count - 1; $k -ge 0; $k--) {
        if ($gs[$k].sender -eq 'You' -and -not $seen[$gs[$k].label]) { return [ordered]@{ agent = $o.name; sent = $true; time = $gs[$k].time; marker = $gs[$k].label; previous = $prev } }
      }
    }
    throw (Final -m ("Pressed Enter, but the message did not show up in the chat. Check $AppName before sending it again.") -c 'unconfirmed')
  }

  choose = {
    $prev = Current (Page (Snapshot))
    if ($A.agent) { $o = Open-Bot ([string]$A.agent); $name = $o.name; $doc = $o.doc } else { $doc = Page (Snapshot); $name = Current $doc }
    $t = Transcript $doc
    if (-not $t) { throw 'No conversation is visible' }
    $isChoice = { param($x) $x.t -eq 'Button' -and $x.n -and $x.n -ne 'Dismiss question' }
    $buttons = @(FindAll $t $isChoice)
    if (-not $buttons.Count) { throw (Final -m ('There is no open question with choices in this chat') -c 'no_question') }
    $c = ([string]$A.choice).Trim()
    $btn = $null
    if ($c -match '^[A-Za-z]$') {
      $dismiss = Find $t { param($x) $x.t -eq 'Button' -and $x.n -eq 'Dismiss question' }
      $pool = if ($dismiss) { @(FindAll $dismiss.up $isChoice) } else { $buttons }
      $ix = [int][char]$c.ToUpperInvariant() - 65
      if ($ix -lt $pool.Count) { $btn = $pool[$ix] }
    } else {
      $lc = $c.ToLowerInvariant()
      [array]::Reverse($buttons)
      $btn = $buttons | Where-Object { $_.n.ToLowerInvariant().StartsWith($lc) } | Select-Object -First 1
      if (-not $btn) { $btn = $buttons | Where-Object { $_.n.ToLowerInvariant().Contains($lc) } | Select-Object -First 1 }
    }
    if (-not $btn) { throw (Final -m ("No choice matching `"$($A.choice)`". Options: " + (($buttons | ForEach-Object { $_.n }) -join ' / ')) -c 'no_choice') }
    $gs = Groups $doc
    $marker = if ($gs.Count) { $gs[$gs.Count - 1].label } else { $null }
    Hide-If-Unused
    Invoke-Node $btn
    Start-Sleep -Milliseconds 500
    [ordered]@{ agent = $name; chose = $btn.n; marker = $marker; previous = $prev }
  }
}

function Out-Json($o) { [Console]::Out.WriteLine(($o | ConvertTo-Json -Compress -Depth 8)) }

function Run-Action([string]$Action, $Args1) {
  $script:A = if ($Args1) { $Args1 } else { New-Object psobject }
  $script:committed = $false
  $fn = $Actions[$Action]
  if (-not $fn) { return [ordered]@{ ok = $false; error = "Unknown action $Action"; code = 'bad_action' } }
  # Whatever window had the keyboard when the action started gets it back at
  # the end, unless the action is the one that shows the app (background off).
  $startFg = [GrokWin]::GetForegroundWindow()
  # An off-screen window never needs the keyboard: if it took it (a moment
  # after an earlier action), the window that had it last gets it back now.
  try {
    $mp = Main-Process
    if ($mp -and $startFg -eq $mp.MainWindowHandle -and $script:lastFg -and (Is-Background $mp.MainWindowHandle) -and ([DateTime]::Now - $script:lastActionAt).TotalSeconds -lt 6) {
      [GrokWin]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)
      [GrokWin]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)
      [void][GrokWin]::SetForegroundWindow($script:lastFg)
      $startFg = $script:lastFg
    } elseif ($mp -and $startFg -ne $mp.MainWindowHandle -and $startFg -ne [IntPtr]::Zero) {
      $script:lastFg = $startFg
    }
  } catch {}
  $giveBack = {
    if (($Action -eq 'background' -and -not $A.on) -or $Action -eq 'status' -or $Action -eq 'list_agents') { return }
    try {
      $h = (Main-Process).MainWindowHandle
      $tries = if ($h -and (Is-Background $h)) { 5 } else { 4 }
      for ($i = 0; $i -lt $tries; $i++) {
        if ($i) { Start-Sleep -Milliseconds 60 }
        if (-not $h -or $startFg -eq [IntPtr]::Zero -or $startFg -eq $h -or [GrokWin]::GetForegroundWindow() -ne $h) { continue }
        [GrokWin]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)
        [GrokWin]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)
        [void][GrokWin]::SetForegroundWindow($startFg)
      }
    } catch {}
  }
  $err = $null
  # The tree can be briefly empty while the app re-renders, so lookups get a few tries.
  for ($try = 0; $try -lt 4; $try++) {
    try {
      $res = & $fn
      & $giveBack
      if ($Action -ne 'tend' -and $Action -ne 'status' -and $Action -ne 'list_agents') { $script:lastActionAt = [DateTime]::Now }
      return [ordered]@{ ok = $true; result = $res }
    } catch {
      $err = $_.Exception
      if ($err.Data['final'] -or $script:committed) { break }
      Start-Sleep -Milliseconds 300
    }
  }
  & $giveBack
  $code = if ($err.Data['final']) { $err.Data['final'] } else { 'error' }
  return [ordered]@{ ok = $false; error = [string]$err.Message; code = $code }
}

if ($Action -eq 'serve') {
  while ($true) {
    $line = [Console]::In.ReadLine()
    if ($null -eq $line) { break }
    if (-not $line.Trim()) { continue }
    try {
      $req = $line | ConvertFrom-Json
      if ($req.args -and $req.args.appName) { $AppName = [string]$req.args.appName }
      $ProcName = if ($req.args -and $req.args.processName) { [string]$req.args.processName } else { $AppName }
      $Title = if ($req.args) { [string]$req.args.windowTitle } else { '' }
      Out-Json (Run-Action ([string]$req.action) $req.args)
    } catch {
      Out-Json ([ordered]@{ ok = $false; error = [string]$_.Exception.Message; code = 'error' })
    }
  }
  exit 0
}
Out-Json (Run-Action $Action $A)
