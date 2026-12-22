# H v0.7.1

## H.app updates

- Show the version changelog directly in the macOS update dialog, with a link to the full release notes. The release build now refuses to publish a link-only changelog.

## Web workbench

- Restore readable code-block text and consistent console styling, including when a block has a sticky copy control.
- Copy inline code with a small button on hover or keyboard focus; on touch devices the button stays visible.
- Align the empty-folder message with the folder heading in the Inbox.

## Daemon startup

- Check configured network bind addresses during startup preflight. An unavailable address now fails configuration validation before an upgrade stops the running daemon.
- Update Plug to 1.21.0 to address a local temporary-upload file permissions advisory.
