# H v0.7.2

## H.app updates

- Show the version changelog directly in the macOS update dialog, with a link to the full release notes. The release build now refuses to publish a link-only changelog.

## Web workbench

- Restore readable code-block text and consistent console styling, including when a block has a sticky copy control.
- Copy inline code with a small button on hover or keyboard focus; on touch devices the button stays visible.
- Align the empty-folder message with the folder heading in the Inbox.

## Conversation workflow

- Queue a manual /compact while the conversation is working. H summarizes at a safe turn boundary before follow-up messages, instead of reporting "conversation_busy".

## Extend H

- Start with short examples for a compatible provider catalog, a custom tool in a Coding-derived harness, or a full harness profile with its own tools.

## Daemon startup

- Check configured network bind addresses during startup preflight. An unavailable address now fails configuration validation before an upgrade stops the running daemon.
- Update Plug to 1.21.0 to address a local temporary-upload file permissions advisory.
