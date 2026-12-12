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

## Scanning cards with the camera (macOS, prototype)

`scanner/` is a Mac app that recognises Sorcery cards in front of a camera and collects them in a scan list. From there, "Add to library" adds the whole list to a layer in one go, or "Copy as text" copies it as `N Name` lines (to paste to Claude or a deck site). It works best with the iPhone as the camera (Continuity Camera).

```
cd scanner && ./build-app.sh
open "Sorcery Scanner.app"
```

Needs macOS 14 or later and Xcode or the Xcode command line tools (for `swift`). The scanner works on its own: sorcery-mcp is only needed for "Add to library"; without it, the list is copied as text. The fingerprint index of all cards is in `scanner/index/` and goes into the app, so nothing needs to be downloaded.

When new cards come out, rebuild the index (needs the reference images, ~180 MB) and commit `scanner/index/`:

```
scan="scanner/Sorcery Scanner.app/Contents/MacOS/sorcery-scan"
"$scan" fetch                 # card list from api.sorcerytcg.com, images from the public Google Drive folder
"$scan" index scanner/index   # fingerprints, a few seconds
```

How it recognises a card: Vision finds the card's outline, Core Image flattens it, and Vision's image feature print is compared with every reference image. When the two closest cards are too similar, the title is read with text recognition and decides. Cards it is unsure about are not added; it shows the three best guesses (keys 1–3).

Setup: one card at a time on a white surface, e.g. a sheet of paper (Sorcery cards have dark borders, which get lost on dark surfaces), card about half the frame high. Space adds the shown card to the list. For several copies of one card, scan it once and press ↑ for each further copy (↓ removes one; + and − work too). ⌘Z undoes, the − and + in each line fix a count. With automatic adding on, a card goes on the list after three frames agree; the same card again only after it has been taken away. The list is saved after every change and restored when the app starts.

`"$scan" match photo.jpg` recognises the card in a photo. `"$scan" selftest 400` measures accuracy on synthetic photos made from the reference images: 84–87% right, 0 wrong, the rest unsure, over 2000 photos. Real photos will do worse; they have glare, sleeves and print differences the synthetic ones don't.

The scan list, and the card list, images and index after `fetch`/`index`, are stored in `~/Library/Application Support/sorcery-mcp/`. An index there takes precedence over the one in the app. Without the reference images the window shows no preview picture; recognition is the same.

## License

MIT, see `LICENSE`.
