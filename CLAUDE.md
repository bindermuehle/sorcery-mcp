# sorcery-mcp — handover

Local collection manager for the trading card game **Sorcery: Contested Realm**, used **only through Claude** as an MCP server.
The owner (Ben) uses it through Claude: every feature is an MCP tool. The exceptions are `sorcery-entry`, a terminal app for typing in new cards fast, and the camera scanner in `scanner/`. No web UI.

## Status

Done (`cargo test` passes):
- `src/parse.rs`: parser for paste-style lists (`3 Cave-In`, `3x Cave-In`, `Cave-In x3`, `- 3 Cave-In`, `3 Cave-In (Beta)`, SorceryCard.io slug suffixes, `# Spellbook`, `SPELLBOOK (60)` and `Atlas: 30` headers).
- `src/text.rs`: name normalization (case, accents, punctuation) and edit distance for suggestions. Typos are only suggested, never accepted.
- `src/db.rs`: SQLite schema and data access for cards, holdings (layers) and lists.
- `src/lib.rs` holds all modules; `src/main.rs` is the MCP server (`sorcery-mcp`), `src/bin/sorcery-entry.rs` the terminal entry app (ratatui).
- `src/mcp.rs`: stdio JSON-RPC loop. `src/tools.rs`: tool definitions, handlers, delta logic, card sync.
- `src/search.rs`: as-you-type search for the entry app (word starts, initials, substrings, typos).
- `scanner/`: Swift package, Mac app `Sorcery Scanner.app` (`build-app.sh`) and CLI `sorcery-scan` (`fetch`, `index`, `match`, `selftest`). Recognition: Vision rectangle detection (document segmentation as fallback), Core Image perspective correction, Vision feature print against ~1700 reference images (one per artwork, from the public Google Drive folder; Sorcery's CDN must not be used), title OCR when the fingerprint's gap to the next card is under 0.12. Title = largest text, since Vision reads text in any orientation. Thresholds come from `selftest`; keep 0 wrong when changing them. Scans go into a scan list (saved to `scan-list.txt`); "Add to library" writes it to holdings with SQLite in one transaction, "Copy as text" gives `N Name` lines. Independent of sorcery-mcp: `fetch` writes the card database from the card API (`cards.json`); the database is optional. The index (`scanner/index/`, 5 MB, feature print revision 2 pinned so it works on macOS 14+) is committed and bundled into the app; rebuild it with `sorcery-scan index scanner/index` when sets are added.
- iPhone app `scanner/iOS/SorceryCheck.xcodeproj` (hand-written project with folder-synchronized groups: `SorceryCheck/`, `../Sources/SorceryScan/Shared`, `../index`). Shows `CardStatus` (Shared/CardStatus.swift: all layers count, sell lists don't; same copy limits as Rust) from a read-only copy of the database. The copy is written by `Db::export_snapshot` (VACUUM INTO + rename) after changing tool calls, sorcery-entry changes and the scanner's Add to library, to `db::default_export_path()` (`$SORCERY_EXPORT`, else iCloud Drive/Sorcery). Tests must never write it: `Db.export_path` is None unless a binary sets it; tests/stdio.rs sets `SORCERY_EXPORT=off`.
- Collections (scanner/COLLECTIONS.md, Shared/Collections.swift): `CardCollection` protocol with `LibraryCollection` (Mac, sorcery-mcp DB), `PhoneCopyCollection` (iPhone, iCloud copy + Inbox) and `WebCollection` (HTTP: `GET status?card=`, `GET layers`, `POST add`). `SorceryDBCollection`: sorcery-db through its existing API (`GET /api/export` CSV, kept for offline use; `POST /api/bestand` per printing, printing chosen like its quick entry: newest booster printing by set code). No decks or wants from sorcery-db. With sorcery-db the Mac scanner shows for every scan whether the copy goes onto sorcery-db's trade list (`CardCollection.tradeCopies`, same rule as its booking) and compares that with sorcery-db's answers when adding. Only proper APIs are supported, no parsing of text meant for people or agents.
- Official card database for the apps: `CardDatabase` (Shared/CardDatabase.swift), `scanner/index/cards.json`, written by `sorcery-scan fetch` and copied by `index <dir>`. Official card and printing slugs; the apps' copy limits come from it in sorcery-db mode. Converting sorcery-mcp's own tables from names to slugs is planned as a separate step. The choice is `CollectionConfig` in UserDefaults. The web interface is a contract with other apps (sorcery-db): change it only compatibly.
- `printings` table (from `sync_cards`): slug -> card, set, finish, product. Not used yet; meant for tracking sets in holdings later.
- Both programs open the same SQLite file: WAL mode plus a 5 s busy timeout, and tool calls use `BEGIN IMMEDIATE`, so neither fails when the other is writing.
- Each tool call except `sync_cards` runs in one SQLite transaction; a failing tool rolls back.
- Tests: unit tests in each module; `tests/stdio.rs` spawns the binary and checks `deck_delta` against the fixtures.
- Card sync tested against the live API (1169 cards on 2026-12-10).

## Stack

Rust, `rusqlite` (bundled SQLite), `serde_json`, `anyhow`, `dirs`, `ureq` (with `json`) for the card sync.
Implement the MCP protocol by hand (newline-delimited JSON-RPC 2.0 over stdio). It's small and avoids SDK churn; switching to the `rmcp` crate later is fine.

- **stdout carries only MCP messages.** Logs go to stderr.
- Database: `$SORCERY_DB`, else `dirs::data_dir()/sorcery-mcp/sorcery.db` (on macOS `~/Library/Application Support/sorcery-mcp/sorcery.db`).

### MCP methods to implement

| Method | Response |
|---|---|
| `initialize` | `{protocolVersion: <echo client's>, capabilities: {tools: {}}, serverInfo: {name: "sorcery-mcp", version}}` |
| `notifications/initialized` and other notifications (no `id`) | ignore, no response |
| `ping` | `{}` |
| `tools/list` | `{tools: [{name, description, inputSchema}]}` |
| `tools/call` | `{content: [{type: "text", text}], isError: bool}`. Tool failures are `isError: true` results, not JSON-RPC errors |
| unknown method with `id` | JSON-RPC error `-32601` |

Tool output is plain text written for Claude to read: short lines, paste-ready lists in code-fence-free `N Name` format.

## Domain

### Cards
Official card database: `GET https://api.sorcerytcg.com/api/cards` returns a JSON array. Fields actually observed:
- `name`
- `engine.type` (Minion, Magic, Aura, Artifact, Site, Avatar), `engine.rarity` (Ordinary, Exceptional, Elite, Unique), `engine.cost`, `engine.attack`, `engine.defense`
- `engine.earth|fire|water|air` (threshold counts), `engine.keywords` (string array), `engine.rules`
- `printings[].set.name` (Alpha, Beta, Arthurian Legends, Dragonlord, Gothic, Frost Mage Vs. Lavamancer, Promo)

`Db::import_cards` already parses this tolerantly. The response is several MB; raise ureq's body limit (`body_mut().with_config().limit(...)`).

Cardmarket (public daily files under `https://downloads.s3.cardmarket.com/productCatalog/`, game 25): `products_singles_25.json` goes into `cm_products` (one product per card, set and art), matched by normalized name with a trailing " Token" ignored. `products_nonsingles_25.json` names the expansions ("Beta Booster" -> Beta; 6780 is Promo). `price_guide_25.json` goes into `cm_prices`.

Prices: EUR, trend, else 30-day average, else lowest offer (0 means no value). A card's price is its cheapest product over all sets, because holdings don't record the set: right for shopping, too low for old-set copies. `deck_delta`, `cardmarket_wants`, `collection_value` and `list_value` say when prices are over 7 days old. Tokens are named "Frog Token" etc. there. The Frost Mage Vs. Lavamancer precon cards (69, including Chart and Research) are not sold on Cardmarket.

Copy limits in constructed: Ordinary 4, Exceptional 3, Elite 2, Unique 1, Avatar 1 whatever its rarity (most Avatars have none in the API), no limit for cards without rarity (tokens) (`db::copy_limit`). A deck has exactly one Avatar.
One card name starts with a number (`13 Treasures of Britain`); `tools::resolve_entries` retries the count as part of the name.

### Holdings = the collection, in layers
The collection is one table `holdings(card, layer, qty)`. A **layer** says how Ben has the card:
- `owned`: physical copies he has
- `ordered`: bought, not yet arrived
- `promised`: someone promised them to him
- any other name he invents (e.g. `proxy`, `lent`)

A card can be in several layers at once. When an order arrives, Claude moves `ordered → owned`.

### Lists
Named lists with a `kind`: `deck`, `want`, `upgrade`, `sell`, or anything else. Cards are grouped by `section`, the header in the imported text (`avatar`, `spellbook`, `atlas`, `collection`; lines without a header go to `main`).
**Note the naming clash:** a deck's `collection` section is Sorcery's in-game Collection zone (its sideboard), not Ben's card collection.

### Delta
`delta(list, layers)` = for each card, the list quantity summed over all sections, minus the sum of the card's holdings in the chosen layers, floored at 0.
- Default layers: all layers (`owned`, `ordered`, `promised`, everything else). Ben uses this to build shopping lists.
- Optionally subtract other lists too (`minus_lists`).
- Output: a paste-ready list of what's still missing, plus a per-card breakdown of which layer covers how many.

## Tools

All card-name inputs go through `Db::resolve`: case-insensitive exact match, then a punctuation-insensitive match, otherwise "unknown" with up to 5 suggestions. If the card table is empty, names are accepted as typed. Unknown names are **not** stored; report them so Claude can ask.

| Tool | Arguments | Behaviour |
|---|---|---|
| `sync_cards` | `path?`, `cardmarket_path?` | Download the card DB, then do what `sync_prices` does (or import local JSON files, without prices); report how many cards |
| `sync_prices` | | Download Cardmarket's product list, set names and price guide |
| `search_cards` | `query?`, `type?`, `element?`, `rarity?`, `limit?` | Name/rules/keyword search; one line per card plus rules |
| `get_card` | `name` | Full card text, threshold, rarity, copy limit, sets, cheapest price (normal and foil), and Ben's holdings of it per layer |
| `collection_add` | `cards` (paste list), `layer` (default `owned`) | Add; report resulting quantities and unknown names |
| `collection_remove` | `cards`, `layer` | Remove up to the given quantities |
| `collection_set` | `name`, `qty`, `layer` | Set exact quantity (0 deletes) |
| `collection_move` | `from`, `to`, `cards?` | Move quantities between layers; without `cards`, move the whole layer (e.g. order arrived) |
| `collection_value` | `layer?` (default `owned`), `min_price?`, `limit?` | Value of a layer, most valuable cards first; `min_price` for the sell binder |
| `collection_list` | `layer?`, `query?` | List holdings; with no args also a per-layer summary |
| `list_import` | `name`, `text`, `kind?` (default `deck`), `replace?` (default true), `note?` | Create or replace a list from paste text; warn about copy-limit violations |
| `list_add` / `list_remove` | `name`, `cards`, `section?` | Edit a list |
| `list_show` | `name` | Export in paste format with `# Section` headers |
| `lists` | `kind?` | All lists with kind and card count |
| `list_value` | `name` | Value of a whole list |
| `list_delete` | `name` | Delete a list |
| `deck_delta` | `name`, `layers?`, `minus_lists?` | See Delta |
| `import_phone_scans` | `layer?` | Add the lists the iPhone app sent (`Sorcery/Inbox/*.txt`, "N Name" lines, `// layer: x`) and delete them after the commit. Each imported file's name and text go into `inbox_imports` in the same transaction, so a second importer skips it. `tools::import_inbox` also runs every 20 s in a thread of the server (`watch_inbox`) and in sorcery-entry's loop. The phone adds the lists still in the Inbox to its copy's holdings, in their layer, skipping files its copy lists there (`Inbox.waitingCards`) |
| `cardmarket_wants` | `name`, `missing_only?` (default true), `layers?`, `minus_lists?` | The delta (or whole list) as `N Name` lines with Cardmarket's names, in blocks of at most 150 lines; cards Cardmarket doesn't sell listed separately |

## Test data

`docs/fixtures/` has Ben's real data from the conversation that started this project:
- `archimago-budget.txt`: his budget Archimago Air/Earth deck
- `want.txt`: his want list
- `promised.txt`: the cards a friend promised him
- `expected-delta.txt`: want minus promised, as computed by hand

Use them for an end-to-end test: import `want.txt` as a list, add `promised.txt` to the `promised` layer, and check that `deck_delta` matches `expected-delta.txt`.
There's no card JSON fixture; tests should work with an empty card table (names accepted as typed) and with a small hand-written JSON in the shape above.

## Registering with Claude

Claude Code:
```
cargo build --release
claude mcp add sorcery -- ~/code/sorcery-mcp/target/release/sorcery-mcp
```
Claude Desktop (`~/Library/Application Support/Claude/claude_desktop_config.json`):
```json
{ "mcpServers": { "sorcery": { "command": "/Users/<you>/code/sorcery-mcp/target/release/sorcery-mcp" } } }
```
After registering, run `sync_cards` once through Claude.
