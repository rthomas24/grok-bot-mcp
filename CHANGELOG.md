# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses [Semantic Versioning](https://semver.org/).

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

[1.1.0]: https://github.com/rthomas24/grok-bot-mcp/releases/tag/v1.1.0
[1.0.0]: https://github.com/rthomas24/grok-bot-mcp/releases/tag/v1.0.0
