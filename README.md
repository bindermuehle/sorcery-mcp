# sorcery-mcp

Collection manager for Sorcery: Contested Realm, used only through Claude as an MCP server (stdio).

## Register with Claude

Build:
```
cargo build --release
```

Claude Code:
```
claude mcp add sorcery -- ~/code/sorcery-mcp/target/release/sorcery-mcp
```

Claude Desktop, in `~/Library/Application Support/Claude/claude_desktop_config.json`:
```json
{ "mcpServers": { "sorcery": { "command": "/Users/<you>/code/sorcery-mcp/target/release/sorcery-mcp" } } }
```

Then ask Claude to run `sync_cards` once to download the card database.

The database lives at `$SORCERY_DB`, else `~/Library/Application Support/sorcery-mcp/sorcery.db` on macOS.

## License

MIT, see `LICENSE`.
