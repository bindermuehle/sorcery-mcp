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

## Entering cards fast

`sorcery-entry` is a terminal app for typing in new cards, e.g. after opening a box. It writes to the same database as the MCP server, so Claude sees the cards at once.

```
cargo build --release
~/code/sorcery-mcp/target/release/sorcery-entry
```

Type part of a name (`app wiz`, `aw`, `pudge`), pick with ↑ ↓, press Enter. `3 app wiz` or `app wiz x3` sets the quantity. Tab switches the layer (owned, ordered, promised, …), Ctrl+D removes, Ctrl+Z undoes, `?` shows all keys. The card database must be synced first (ask Claude to run `sync_cards`).

## Scanning cards with the camera (macOS)

`scanner/` is a Mac app that recognises Sorcery cards with a camera (best with an iPhone via Continuity Camera) and collects them in a list, to add to a layer or copy as text. It works without sorcery-mcp too. The iPhone app in `scanner/iOS/` shows for a card in front of the camera whether your collection has enough of it. Download, build and usage: [scanner/README.md](scanner/README.md).

For the iPhone app, sorcery-mcp and sorcery-entry write a copy of the database to `iCloud Drive/Sorcery/sorcery-collection.db` after every change (`SORCERY_EXPORT=off` turns this off).

## License

MIT, see `LICENSE`.
