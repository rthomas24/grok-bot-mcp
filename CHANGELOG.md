# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [1.3.1] - 2026-12-29

### Changed

- The README is shorter, starts with what the server is for, and is corrected for Windows. The skill and the package descriptions cover Windows too.

### Fixed

- Windows: Grok Bot installed for all users (in Program Files) is found. `app_status` and the doctor said it was not installed, and `restart_app` and `run_in_background` could not start it.

## [1.3.0] - 2026-12-07

### Added

- macOS has everything Windows has: posts, drafts and link previews as structured cards, messages as Markdown, Bot names without status words (and their folder, pin and latest message), the Bot's computer, routines and voice, peeks that never switch a chat on screen, `run_in_background` (the app kept running hidden, started with the switches a hidden page needs), `restart_app`, a `serve` mode for many requests, a `tend` action that hands the app back when the person hides or closes it, and the keyboard given back to the app the person was in. Sending goes through the message box's value and its Send button; typing stays as the fallback.
- The macOS script reads the page a level at a time, one Apple Event per property per level, instead of one per element.
- Tests run the macOS script's logic under Node against a pretend app (`test/jxa-logic.test.mjs`).
- `plan_usage`: the plan, its weekly usage and when it resets, read from the app's account menu and usage settings.
- A settings dialog left open over the sidebar is closed before the Bots are read.

### Fixed

- `send_message` found no reply when the app relabelled the sent message with its server's time: the message is now found by its text, else its time, and the wait follows the new label.
- Windows: opening a chat no longer brings Grok Bot to the front. Clicks are posted to the window as mouse messages instead of accessibility clicks (Chromium activates its window for those), and with background mode a window the person is not using goes off screen before a click.

## [1.2.0] - 2026-12-07

### Added

- `run_in_background` (Windows): Grok Bot keeps running with its window off screen and out of the taskbar, started or restarted with the switches a hidden page needs, so chats are read and written without the app ever showing.
- Windows messages come back as Markdown (paragraphs, bold, links with their addresses, lists, post and draft cards), and `read_messages` gives the Bot's computer, routines and voice when the app shows them.

### Changed

- Windows: reading another chat opens the one you had open again, the window is never brought to the front, and the keyboard goes back where it was. Messages go in through the message box's value and its Send button instead of the clipboard and keystrokes (those stay as a fallback).
- Bot names no longer carry the app's status words (Main Bot, Working, Unread activity); `list_agents` gives them as fields.

## [1.1.0] - 2026-12-06

### Added

- Windows support. The server drives the Grok Bot app through Windows UI Automation (`src/win/grok-bot.ps1`, run by the Windows PowerShell that ships with Windows), with the same four tools.
- `list_agents` on Windows also gives each Bot's folder, whether it is pinned and the start of its latest message, plus the notices the app shows over the chat (for example a plan that cannot send).
- `app_status`: whether the app is installed, running and readable.
- `restart_app` (Windows): restarts Grok Bot with Chromium's `--force-renderer-accessibility` switch, which Windows needs before it can read the chats.
- Errors from the automation scripts carry a `code` (`not_running`, `needs_relaunch`, `no_bot`, `plan`…).

### Changed

- CI runs on release tags and on demand instead of on every push.

## [1.0.0] - 2026-10-13

### Added

- MCP server for the Grok Bot desktop app on macOS with four tools: `list_agents`, `read_messages`, `send_message` and `answer_choice`.
- Zero runtime dependencies: a built-in MCP stdio server with protocol version negotiation, cancellation and progress notifications.
- `grok-bot-mcp doctor` to check macOS, Node.js, the Grok Bot app and Accessibility/Automation access.
- Reply detection that follows the sent message, so it works while the app's transcript scrolls.
- Clipboard save and restore around each paste (all items and formats), with a transient marker for clipboard managers.
- Claude Code plugin and marketplace, and a `grok-bot` Agent Skill for Claude Code, Codex and other agents.

[1.3.1]: https://github.com/rthomas24/grok-bot-mcp/releases/tag/v1.3.1
[1.3.0]: https://github.com/rthomas24/grok-bot-mcp/releases/tag/v1.3.0
[1.2.0]: https://github.com/rthomas24/grok-bot-mcp/releases/tag/v1.2.0
[1.1.0]: https://github.com/rthomas24/grok-bot-mcp/releases/tag/v1.1.0
[1.0.0]: https://github.com/rthomas24/grok-bot-mcp/releases/tag/v1.0.0
