# Windows UI Automation for the Grok Bot desktop app. The Windows counterpart of
# src/jxa/grok-bot.js, run by src/grok.js:
#
#   powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File grok-bot.ps1 <action>
#
# with the action's arguments as JSON on stdin. Prints one line of JSON:
# {"ok":true,"result":...} or {"ok":false,"error":"...","code":"..."}.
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

$raw = ''
try { if ([Console]::IsInputRedirected) { $raw = [Console]::In.ReadToEnd() } } catch {}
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
}
"@

$AE = [System.Windows.Automation.AutomationElement]

# A definite answer (the app is not open, no such bot): retrying will not help.
function Final([string]$m, [string]$c) { $e = New-Object System.Exception $m; $e.Data['final'] = $c; return $e }

# Set once a keystroke or click has reached the app: after that an action is
# never retried, so a flaky read cannot make it send the same message twice.
$script:committed = $false

$MsgRe = '^(.+) (\d{1,2}:\d{2}:\d{2}(?:\s?[AP]M)?)$'
$TimeRe = '^\d{1,2}:\d{2}(?::\d{2})?(?:\s?[AP]M)?$'
$NotBots = @('Toggle compact sidebar', 'Search', 'New Bot', 'New chat', 'Connect apps')

function Exe-Path {
  $p = Join-Path $env:LOCALAPPDATA "Programs\$AppName\$AppName.exe"
  if (Test-Path $p) { return $p }
  return $null
}

function Main-Process {
  Get-Process -Name $ProcName -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 -and (-not $Title -or $_.MainWindowTitle -like "*$Title*") } | Select-Object -First 1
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
  foreach ($prop in @($AE::NameProperty, $AE::ControlTypeProperty, $AE::AutomationIdProperty, $AE::LocalizedControlTypeProperty, $AE::HelpTextProperty)) { $cr.Add($prop) }
  $cr.Push()
  try { $snap = $doc.GetUpdatedCache($cr) } finally { $cr.Pop() }
  return (To-Node $snap $null)
}

function To-Node($el, $up) {
  $c = $el.Cached
  $n = [pscustomobject]@{ t = $c.ControlType.ProgrammaticName -replace '^ControlType\.', ''; n = [string]$c.Name; id = [string]$c.AutomationId; lt = [string]$c.LocalizedControlType; h = [string]$c.HelpText; el = $el; k = New-Object System.Collections.ArrayList; up = $up }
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
  if (-not $s) { throw 'Could not find the bot list in the sidebar' }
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
    $inItem = $b.up -and $b.up.t -eq 'ListItem'
    $pinned = $b.up -and $b.up.n -eq 'Pinned Bots'
    if (-not $inItem -and -not $pinned) {
      $sib = $b.up.k | Where-Object { $_ -ne $b -and (Find $_ { param($x) $x.t -eq 'List' }) } | Select-Object -First 1
      if ($sib) { $folder = $b.n; continue }
    }
    $texts = @(Text-Of $b)
    $preview = if ($texts.Count -gt 1) { $texts[1] } else { '' }
    [void]$out.Add([pscustomobject]@{ name = $b.n; folder = $(if ($pinned) { '' } else { $folder }); pinned = $pinned; preview = $preview; node = $b })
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

function Bot-Node($doc, [string]$want) {
  $bots = Bots $doc
  $w = $want.Trim().ToLowerInvariant()
  $hit = $bots | Where-Object { $_.name.ToLowerInvariant() -eq $w } | Select-Object -First 1
  if (-not $hit) { $hit = $bots | Where-Object { $_.name.ToLowerInvariant().StartsWith($w) } | Select-Object -First 1 }
  if (-not $hit) { $hit = $bots | Where-Object { $_.name.ToLowerInvariant().Contains($w) } | Select-Object -First 1 }
  if (-not $hit) { throw (Final -m ("No bot named `"$want`". Available: " + (($bots | ForEach-Object { $_.name }) -join ', ')) -c 'no_bot') }
  return $hit
}

function Invoke-Node($node) {
  $script:committed = $true
  $node.el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

# Opens a bot's chat (when it is not the open one) and returns a fresh snapshot.
function Open-Bot([string]$want) {
  $snap = Snapshot
  $doc = Page $snap
  $hit = Bot-Node $doc $want
  if ((Current $doc) -ne $hit.name) {
    $hit.node.el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    for ($i = 0; $i -lt 20; $i++) {
      Start-Sleep -Milliseconds 250
      $snap = Snapshot; $doc = Page $snap
      if ((Current $doc) -eq $hit.name) { break }
    }
    Start-Sleep -Milliseconds 400
    $snap = Snapshot; $doc = Page $snap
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
function Groups($doc) {
  $t = Transcript $doc
  if (-not $t) { return , (New-Object System.Collections.ArrayList) }
  $out = New-Object System.Collections.ArrayList
  foreach ($g in (FindAll $t { param($x) $x.t -ne 'Button' -and $x.t -ne 'Text' -and $x.n -match $MsgRe })) {
    if ($g.n -match $MsgRe) { [void]$out.Add([pscustomobject]@{ node = $g; label = $g.n; sender = $Matches[1]; time = $Matches[2] }) }
  }
  return , $out
}

function Parse-Group($g) {
  $texts = New-Object System.Collections.ArrayList
  $choices = New-Object System.Collections.ArrayList
  $skipped = $false
  foreach ($x in (FindAll $g.node { param($x) $x.t -eq 'Button' -or $x.t -eq 'Text' -or $x.lt -eq 'list marker' })) {
    if ($x -eq $g.node) { continue }
    if ($x.t -eq 'Button') {
      if ($x.n -and $x.n -ne 'Dismiss question') { [void]$choices.Add($x.n) }
      continue
    }
    $inButton = $false
    for ($u = $x.up; $u -and $u -ne $g.node; $u = $u.up) { if ($u.t -eq 'Button') { $inButton = $true; break } }
    if ($inButton) { continue }
    # A text whose children are texts too is read through them.
    if ($x.k | Where-Object { $_.t -eq 'Text' }) { continue }
    $s = $x.n.Trim()
    if (-not $s -or $s -match $TimeRe) { continue }
    if (-not $skipped -and $s -eq $g.sender) { $skipped = $true; continue }
    [void]$texts.Add($s)
  }
  $joined = New-Object System.Collections.ArrayList
  foreach ($s in $texts) {
    if ($s -match '^\d+\.$|^[•\-]$') { [void]$joined.Add($s + ' ') }
    elseif ($joined.Count -and $joined[$joined.Count - 1].EndsWith(' ')) { $joined[$joined.Count - 1] += $s }
    else { [void]$joined.Add($s) }
  }
  $m = [ordered]@{ sender = $g.sender; time = $g.time; text = ($joined -join "`n`n") }
  if ($choices.Count) {
    $m.question = if ($texts.Count) { $texts[$texts.Count - 1] } else { '' }
    $m.choices = @($choices)
  }
  return [pscustomobject]$m
}

function Last-Index($groups, [string]$label) {
  for ($i = $groups.Count - 1; $i -ge 0; $i--) { if ($groups[$i].label -eq $label) { return $i } }
  return -1
}

function Prompt-Box($doc) {
  $p = Find $doc { param($x) $x.t -eq 'Edit' -and $x.n -eq 'Prompt' }
  if (-not $p) { throw 'Could not find the message box' }
  return $p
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
    if ($path) { $version = (Get-Item $path).VersionInfo.ProductVersion }
    $p = Main-Process
    $any = Get-Process -Name $AppName -ErrorAction SilentlyContinue | Select-Object -First 1
    $switched = $false
    $readable = $false
    if ($p) {
      try { $cmd = (Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)").CommandLine; $switched = $cmd -like "*$Switch*" } catch {}
      try { $null = Page (Snapshot); $readable = $true } catch {}
    }
    [ordered]@{ platform = 'windows'; installed = [bool]$path; path = $path; version = $version; running = [bool]$any; window = [bool]$p; pid = $(if ($any) { $any.Id } else { $null }); readable = $readable; accessibilitySwitch = $switched }
  }

  # Closes the app and starts it again with the accessibility switch.
  relaunch = {
    $path = Exe-Path
    if (-not $path) { throw (Final -m ("$AppName is not installed for this user.") -c 'not_installed') }
    Get-Process -Name $AppName -ErrorAction SilentlyContinue | Stop-Process -Force
    for ($i = 0; $i -lt 40 -and (Get-Process -Name $AppName -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 250 }
    Start-Process -FilePath $path -ArgumentList $Switch | Out-Null
    for ($i = 0; $i -lt 80; $i++) {
      Start-Sleep -Milliseconds 500
      try { $null = Bots (Page (Snapshot)); return [ordered]@{ relaunched = $true; readable = $true } } catch {}
    }
    [ordered]@{ relaunched = $true; readable = $false }
  }

  list_agents = {
    $doc = Page (Snapshot)
    $bots = Bots $doc
    [ordered]@{ current = (Current $doc); agents = @($bots | ForEach-Object { $_.name }); bots = @($bots | ForEach-Object { [ordered]@{ name = $_.name; folder = $_.folder; pinned = $_.pinned; preview = $_.preview } }); notices = @(Notices $doc) }
  }

  read = {
    if ($A.agent) { $o = Open-Bot ([string]$A.agent); $name = $o.name; $doc = $o.doc }
    else { $doc = Page (Snapshot); $name = Current $doc }
    $count = if ($A.count) { [int]$A.count } else { 10 }
    $gs = Groups $doc
    $from = [Math]::Max(0, $gs.Count - $count)
    $msgs = @(); for ($i = $from; $i -lt $gs.Count; $i++) { $msgs += Parse-Group $gs[$i] }
    [ordered]@{ agent = $name; messages = $msgs; notices = @(Notices $doc) }
  }

  # Messages after the group labelled marker ("<sender> <time>"). Only pass
  # agent when it is fine to click: polls do not, so they never fight the user.
  after = {
    if ($A.agent) { $doc = (Open-Bot ([string]$A.agent)).doc } else { $doc = Page (Snapshot) }
    $gs = Groups $doc
    $i = Last-Index $gs ([string]$A.marker)
    $msgs = @(); if ($i -ge 0) { for ($k = $i + 1; $k -lt $gs.Count; $k++) { $msgs += Parse-Group $gs[$k] } }
    [ordered]@{ found = ($i -ge 0); messages = $msgs }
  }

  send = {
    $message = [string]$A.message
    if (-not $message.Trim()) { throw (Final -m ('The message is empty') -c 'empty') }
    $o = Open-Bot ([string]$A.agent)
    $doc = $o.doc
    $blocked = @(Notices $doc) | Where-Object { $_ -match 'Upgrade your plan|doesn.t include' } | Select-Object -First 1
    if ($blocked) { throw (Final -m ("$AppName will not send messages from this account: $blocked") -c 'plan') }
    $seen = @{}; foreach ($g in (Groups $doc)) { $seen[$g.label] = $true }
    $box = Prompt-Box $doc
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
    for ($i = 0; $i -lt 24; $i++) {
      Start-Sleep -Milliseconds 250
      try { $gs = Groups (Page (Snapshot)) } catch { continue }
      for ($k = $gs.Count - 1; $k -ge 0; $k--) {
        if ($gs[$k].sender -eq 'You' -and -not $seen[$gs[$k].label]) { return [ordered]@{ agent = $o.name; sent = $true; time = $gs[$k].time; marker = $gs[$k].label } }
      }
    }
    throw (Final -m ("Pressed Enter, but the message did not show up in the chat. Check $AppName before sending it again.") -c 'unconfirmed')
  }

  choose = {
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
    Invoke-Node $btn
    Start-Sleep -Milliseconds 500
    [ordered]@{ agent = $name; chose = $btn.n; marker = $marker }
  }
}

function Out-Json($o) { [Console]::Out.WriteLine(($o | ConvertTo-Json -Compress -Depth 8)) }

$fn = $Actions[$Action]
if (-not $fn) { Out-Json @{ ok = $false; error = "Unknown action $Action"; code = 'bad_action' }; exit 0 }
$err = $null
# The tree can be briefly empty while the app re-renders, so lookups get a few tries.
for ($try = 0; $try -lt 4; $try++) {
  try {
    $res = & $fn
    Out-Json ([ordered]@{ ok = $true; result = $res })
    exit 0
  } catch {
    $err = $_.Exception
    if ($err.Data['final'] -or $script:committed) { break }
    Start-Sleep -Milliseconds 700
  }
}
$code = if ($err.Data['final']) { $err.Data['final'] } else { 'error' }
Out-Json ([ordered]@{ ok = $false; error = [string]$err.Message; code = $code })
