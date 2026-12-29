<div align="center">

<img src="assets/demo.svg" alt="Animated demo: Claude Code asks a Researcher bot for sources through the Grok Bot MCP server, and the message and reply appear live in the Grok Bot desktop app" width="100%">

# Grok Bot MCP

### Use your Grok Bots from Claude Code, Codex, Cursor or any MCP client, on Mac and Windows.

[![CI](https://github.com/rthomas24/grok-bot-mcp/actions/workflows/ci.yml/badge.svg)](https://github.com/rthomas24/grok-bot-mcp/actions/workflows/ci.yml)
[![MCP server](https://img.shields.io/badge/MCP-server-7C5CFF)](https://modelcontextprotocol.io)
[![macOS](https://img.shields.io/badge/macOS-000000?logo=apple&logoColor=white)](#first-run-on-a-mac)
[![Windows](https://img.shields.io/badge/Windows-0078D4)](#first-run-on-windows)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

**[What it's for](#what-you-can-use-it-for)** · **[Install](#install)** · **[Tools](#tools)** · **[How it works](#how-it-works)** · **[Troubleshooting](#troubleshooting)** · **[FAQ](#faq)**

</div>

---

[Grok Bot](https://x.ai/news/introducing-grok-bot) is a desktop app with AI teammates called Bots. **Grok Bot MCP is a free, open-source [MCP](https://modelcontextprotocol.io) server that lets your coding agent talk to them for you.** Your agent can list your Bots, read their chats, send them messages and answer their questions.

It works through the Grok Bot app already on your computer, so you don't need an API key.

## What you can use it for

Ask your agent in plain words:

| You want to | Say something like |
| --- | --- |
| **Hand off work** | *"Ask my Researcher bot for three recent sources on solid-state batteries, then summarize its answer."* |
| **Catch up** | *"What did my Grok Bots get done today? One line each."* |
| **Use a Bot's work in your code** | *"Read what the Designer bot wrote about the landing page and build it."* |
| **Unblock a Bot** | *"The Marketer bot asked me a question. Show me the options and recommend one."* |
| **Send and move on** | *"Tell the Coder bot 'ship it'. Don't wait for a reply."* |
| **Check your plan** | *"How much of my Grok Bot plan have I used this week?"* |

## Install

**You need** a Mac or a Windows 10/11 PC, [Node.js 18 or newer](https://nodejs.org), and the [Grok Bot desktop app](https://docs.x.ai/grok-bot/get-started), open and signed in.

Pick your app below, then do the short first run for [Mac](#first-run-on-a-mac) or [Windows](#first-run-on-windows).

### Claude Code

The plugin includes the server and a [skill](skills/grok-bot/SKILL.md) that teaches Claude how to work with your Bots:

```bash
claude plugin marketplace add rthomas24/grok-bot-mcp
claude plugin install grok-bot@grok-bot-mcp
```

Or add only the server:

```bash
claude mcp add grok-bot --scope user -- npx -y github:rthomas24/grok-bot-mcp
```

### Codex

```bash
codex mcp add grok-bot -- npx -y github:rthomas24/grok-bot-mcp
```

A Bot can take longer to answer than Codex waits by default. Give it more time in `~/.codex/config.toml`:

```toml
[mcp_servers.grok-bot]
command = "npx"
args = ["-y", "github:rthomas24/grok-bot-mcp"]
startup_timeout_sec = 60
tool_timeout_sec = 900
```

### Cursor and VS Code

[![Install in Cursor](https://cursor.com/deeplink/mcp-install-dark.svg)](https://cursor.com/install-mcp?name=grok-bot&config=eyJjb21tYW5kIjoibnB4IiwiYXJncyI6WyIteSIsImdpdGh1YjpydGhvbWFzMjQvZ3Jvay1ib3QtbWNwIl19)
[![Install in VS Code](https://img.shields.io/badge/VS_Code-Install_Grok_Bot_MCP-0098FF?logo=visualstudiocode&logoColor=white)](https://insiders.vscode.dev/redirect/mcp/install?name=grok-bot&config=%7B%22type%22%3A%22stdio%22%2C%22command%22%3A%22npx%22%2C%22args%22%3A%5B%22-y%22%2C%22github%3Arthomas24%2Fgrok-bot-mcp%22%5D%7D)

### Claude Desktop, Windsurf, Zed, Cline and other MCP clients

Add this to your app's MCP settings:

```json
{
  "mcpServers": {
    "grok-bot": {
      "command": "npx",
      "args": ["-y", "github:rthomas24/grok-bot-mcp"]
    }
  }
}
```

### Or let your agent install it

Paste this into Claude Code, Codex or Cursor:

```text
Install the Grok Bot MCP server for me from https://github.com/rthomas24/grok-bot-mcp (follow llms-install.md).
```

<details>
<summary><b>Add the skill to Codex, Cursor and other agents (optional)</b></summary>

The [skill](skills/grok-bot/SKILL.md) teaches your agent to read a chat before writing in it, summarize replies, and ask you before committing you to anything. The Claude Code plugin already has it. For other agents that support [Agent Skills](https://agentskills.io):

```bash
npx skills add rthomas24/grok-bot-mcp
```
</details>

## First run on a Mac

macOS asks for permission once, because the server reads and clicks the app the way VoiceOver does.

1. In the app your agent runs in (Terminal, iTerm2, Cursor, VS Code…), run the check:
   ```bash
   npx -y github:rthomas24/grok-bot-mcp doctor
   ```
2. When macOS asks whether that app may control "System Events" or "Grok Bot", click **Allow**.
3. Open **System Settings → Privacy & Security → Accessibility**, turn on that app, then restart it.

## First run on Windows

Windows asks for no permissions, but Grok Bot has to be started in a way that lets other programs read its window.

1. Run the check:
   ```powershell
   npx -y github:rthomas24/grok-bot-mcp doctor
   ```
2. If it says Windows cannot read the window yet, ask your agent to call `restart_app`. It closes Grok Bot and opens it again; your Bots keep running in the cloud.

<details>
<summary><b>Start it yourself instead</b></summary>

Quit Grok Bot, then run:

```powershell
& "$env:LOCALAPPDATA\Programs\Grok Bot\Grok Bot.exe" --force-renderer-accessibility
```

If Grok Bot was installed for all users, it is at `$env:ProgramFiles\Grok Bot\Grok Bot.exe` instead.
</details>

When every line has a ✓, ask your agent: *"List my Grok Bots."*

## Tools

Your agent picks these by itself; you don't need to know them.

| Tool | What it does | Parameters |
| --- | --- | --- |
| `list_agents` | Lists your Bots and says which chat is open. | none |
| `read_messages` | Reads a chat's recent messages, with any question the Bot is waiting on. | `agent`, `count` (1–50, default 10) |
| `send_message` | Sends a Bot a message and waits for the reply. | `agent`, `message`, `wait_for_reply` (default true), `timeout_seconds` (default 180, max 900), `quiet_seconds` (default 12) |
| `answer_choice` | Picks an option on a Bot's multiple-choice question. | `choice` (`"A"` or the start of the option text), `agent`, plus the same wait options |
| `run_in_background` | Keeps Grok Bot running out of sight while your agent uses it; `on: false` shows it again. | `on` |
| `plan_usage` | Your plan, how much of the week's allowance is used and when it resets. | `force` (read it while the app is on screen) |
| `app_status` | Says whether Grok Bot is installed, running and readable. | none |
| `restart_app` | Restarts Grok Bot so its chats can be read (needed on Windows). | none |

Bot names ignore upper and lower case, and the start of a name is enough (`"res"` finds `Researcher`).

<details>
<summary><b>Example reply</b></summary>

```json
{
  "agent": "Researcher",
  "timedOut": false,
  "replies": [
    {
      "sender": "Researcher",
      "time": "9:41:14 AM",
      "text": "I found two directions. Which one should I take?",
      "question": "Which one should I take?",
      "choices": ["Go deep on one paper", "Survey ten papers", "Something else"]
    }
  ]
}
```
</details>

## How it works

```mermaid
flowchart LR
    A["Claude Code, Codex, Cursor<br/>or any MCP client"] <--> B["Grok Bot MCP<br/>on your computer"]
    B <-->|"macOS Accessibility<br/>Windows UI Automation"| C["Grok Bot desktop app"]
```

- **It uses the real app.** The server reads and works the Grok Bot window through the same system features screen readers use.
- **It stays local.** The server makes no network calls, has no telemetry and never asks for your sign-in. Only the Grok Bot app talks to the internet.
- **It waits for the answer.** After sending, it watches the chat until the Bot has been quiet for a few seconds or asks a question.
- **It does one thing at a time,** because every call shares one app window.

<details>
<summary><b>Settings</b></summary>

Set these environment variables in your MCP client's server settings if you need them:

| Variable | Default | Use |
| --- | --- | --- |
| `GROK_BOT_APP_NAME` | `Grok Bot` | The app's name, if yours differs. |
| `GROK_BOT_BUNDLE_ID` | `com.anysphere.sand` | The app's bundle ID on a Mac. |
| `GROK_BOT_POLL_MS` | `2000` | How often to check for a reply, in milliseconds. |

</details>

## Troubleshooting

Run `npx -y github:rthomas24/grok-bot-mcp doctor` first. It checks everything and says how to fix what's missing.

| Problem | Fix |
| --- | --- |
| "macOS blocked Accessibility access" | **System Settings → Privacy & Security → Accessibility**: turn on the app your agent runs in, then restart it. |
| "macOS blocked Automation access" | **System Settings → Privacy & Security → Automation**: let that app control "System Events" and "Grok Bot". |
| "Windows cannot read Grok Bot's window yet" | Ask your agent to call `restart_app`. |
| "Grok Bot is not running" | Open Grok Bot and sign in. |
| "No agent named …" | Use a name from `list_agents`; the error lists them. |
| `timedOut: true` | The Bot is still working. Ask your agent to read the chat again later, or raise `timeout_seconds`. |
| Codex says the tool call timed out | Raise `tool_timeout_sec` (see [Codex](#codex)). |
| Your app can't find `npx` | Put its full path in `"command"` (`which npx` on a Mac, `where.exe npx` on Windows). |
| The tools don't show up | Restart your agent after installing. In Claude Code, `/mcp` shows the server's status. |

## FAQ

### Do I need a Grok API key?

No. It works through the Grok Bot app you're signed in to. Messages count toward your Grok Bot plan, the same as when you type them.

### Does it work on Windows and Linux?

Windows and macOS, yes. Linux, not yet; pull requests are welcome.

### Will Grok Bot take over my screen?

You may see it switch chats while your agent works. To keep it out of sight, ask your agent to run Grok Bot in the background.

### Does it touch my clipboard?

Normally not: the message goes straight into the Bot's message box. If the app doesn't accept that, the server pastes the message and then puts your clipboard back. On Windows only copied text can be put back, not images or files.

### Can my agent make a Bot send emails or buy things?

Only by asking a Bot to, the same as if you typed it. The server and the skill tell agents to get your OK before sending anything that commits you to something, and your agent's own permission prompts still apply.

### It stopped working after a Grok Bot update

The server finds buttons by their labels, which an update can change. Please [open an issue](https://github.com/rthomas24/grok-bot-mcp/issues/new/choose) with your `doctor` output and Grok Bot version.

### Is this an official project?

No. It's an independent open-source project.

## Development

```bash
git clone https://github.com/rthomas24/grok-bot-mcp && cd grok-bot-mcp
npm test                   # tests against a fake Grok Bot, no app needed
node src/index.js doctor   # check the real app
```

```text
src/index.js            Command line: the MCP server, `doctor`, `--version`
src/server.js           MCP over stdio (JSON-RPC 2.0), no SDK needed
src/tools.js            Tool definitions, argument checks, waiting for replies
src/grok.js             Runs the script for this system
src/jxa/grok-bot.js     Reads and works the Grok Bot window on macOS
src/win/grok-bot.ps1    Reads and works the Grok Bot window on Windows
skills/grok-bot/        Agent Skill for Claude Code, Codex and others
.claude-plugin/         Claude Code plugin and marketplace manifests
test/                   Tests and the fake app they run against
```

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md), and report security issues privately as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE) © Ryan Thomas

Grok and Grok Bot are trademarks of their respective owners. This project is not affiliated with, endorsed by or sponsored by SpaceXAI, xAI, Anysphere, Anthropic or OpenAI.

<div align="center">

**If Grok Bot MCP saves you time, star the repo so others can find it.**

</div>
