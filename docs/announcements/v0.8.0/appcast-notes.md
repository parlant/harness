# H v0.8.0

## HTTPS MCP from the shell

- Use `hi-mcp` or `hi mcp` to list configured endpoints, discover their tools, and call an advertised tool through the existing `bash` tool. MCP tools are not registered directly with H's agent.
- Configure HTTPS MCP endpoints per exact folder, with dotfiles as a fallback. Manage entries with `add`, `modify`, `remove`, `inspect`, and `servers`; optional bearer credentials come from named environment variables.
- This first bridge works with MCP endpoints returning JSON responses. It does not support SSE or OAuth. A remote call can have effects even if it times out; shell calls do not have native MCP approval or automatic replay protection. Review folder configuration before connecting.
