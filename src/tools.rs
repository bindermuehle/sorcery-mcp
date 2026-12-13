//! MCP tool definitions and handlers. Output is plain text for Claude to read.

use crate::db::{copy_limit, CardPrice, Db};
use rusqlite::OptionalExtension;
use crate::parse::{parse_list, Entry, DEFAULT_SECTION};
use anyhow::{anyhow, bail, Context, Result};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::fmt::Write as _;
use std::time::Duration;

const CARDS_URL: &str = "https://api.sorcerytcg.com/api/cards";
/// Cardmarket's daily product list for Sorcery (game 25), public and without a key.
const CARDMARKET_URL: &str =
    "https://downloads.s3.cardmarket.com/productCatalog/productList/products_singles_25.json";
const CARDMARKET_NONSINGLES_URL: &str =
    "https://downloads.s3.cardmarket.com/productCatalog/productList/products_nonsingles_25.json";
const CARDMARKET_PRICES_URL: &str =
    "https://downloads.s3.cardmarket.com/productCatalog/priceGuide/price_guide_25.json";
/// Prices older than this get a note to run sync_prices.
const PRICES_STALE_DAYS: u64 = 7;
/// Cardmarket's deck-list import into a wants list takes at most this many lines.
const CARDMARKET_MAX_LINES: usize = 150;
const DOWNLOAD_LIMIT: u64 = 64 * 1024 * 1024;

// ---------- definitions ----------

pub fn definitions() -> Value {
    let cards = json!({"type": "string", "description": "Paste list: one card per line as 'N Name' or 'Nx Name' (N defaults to 1). '# Section' headers allowed."});
    let layer = |d: &str| json!({"type": "string", "description": d});
    let strs = |d: &str| json!({"type": "array", "items": {"type": "string"}, "description": d});
    let tool = |name: &str, desc: &str, props: Value, req: &[&str]| {
        json!({"name": name, "description": desc,
               "inputSchema": {"type": "object", "properties": props, "required": req}})
    };
    json!([
        tool("sync_cards",
            "Download the official Sorcery card database and Cardmarket's product names (or import local JSON files). Run once after setup and after new sets release.",
            json!({"path": {"type": "string", "description": "Local card JSON to import instead of downloading. Skips Cardmarket unless cardmarket_path is given"},
                   "cardmarket_path": {"type": "string", "description": "Local Cardmarket product list JSON to import instead of downloading"}}), &[]),
        tool("import_phone_scans",
            "Add the cards sent from the iPhone app (Sorcery Check) to the collection. Each sent list says which layer it goes to; 'layer' overrides that for all. Imported files are deleted. While this server runs it also imports them by itself every 20 seconds; this imports at once.",
            json!({"layer": layer("Layer for all sent lists, instead of the one chosen on the phone")}), &[]),
        tool("sync_prices",
            "Download current Cardmarket prices (EUR, updated daily) and product names. sync_cards does this too.",
            json!({}), &[]),
        tool("search_cards",
            "Search cards by name, rules text or keyword, with optional filters. One line per card plus rules text.",
            json!({"query": {"type": "string"},
                   "type": {"type": "string", "description": "Minion, Magic, Aura, Artifact, Site or Avatar"},
                   "element": {"type": "string", "description": "air, earth, fire or water (card needs that threshold)"},
                   "rarity": {"type": "string", "description": "Ordinary, Exceptional, Elite or Unique"},
                   "limit": {"type": "integer", "description": "Max results, default 20"}}), &[]),
        tool("get_card",
            "Full card text, threshold, rarity, copy limit, sets, cheapest Cardmarket price (normal and foil), and how many copies the user has in each collection layer.",
            json!({"name": {"type": "string"}}), &["name"]),
        tool("collection_add",
            "Add cards to a collection layer. Layers: owned (physical copies), ordered (bought, not arrived), promised (promised by someone), or any other name.",
            json!({"cards": cards, "layer": layer("Layer, default 'owned'")}), &["cards"]),
        tool("collection_remove",
            "Remove up to the given quantities from a collection layer.",
            json!({"cards": cards, "layer": layer("Layer to remove from, e.g. 'owned'")}), &["cards", "layer"]),
        tool("collection_set",
            "Set the exact quantity of one card in a layer. 0 deletes it.",
            json!({"name": {"type": "string"}, "qty": {"type": "integer", "minimum": 0}, "layer": layer("Layer, e.g. 'owned'")}),
            &["name", "qty", "layer"]),
        tool("collection_move",
            "Move cards between layers, e.g. from 'ordered' to 'owned' when an order arrives. Without 'cards', moves the whole layer.",
            json!({"from": layer("Source layer"), "to": layer("Target layer"), "cards": cards}), &["from", "to"]),
        tool("collection_value",
            "Value of a collection layer at Cardmarket prices (EUR, cheapest set per card), most valuable cards first. With min_price, only cards worth at least that much each, e.g. to fill a sell binder.",
            json!({"layer": layer("Layer, default 'owned'"),
                   "min_price": {"type": "number", "description": "Only cards worth at least this many EUR each"},
                   "limit": {"type": "integer", "description": "Max cards listed, default 50 (totals always cover all)"}}), &[]),
        tool("collection_list",
            "List holdings, grouped by layer. With no arguments, also a per-layer summary.",
            json!({"layer": layer("Only this layer"), "query": {"type": "string", "description": "Card name substring"}}), &[]),
        tool("list_import",
            "Create or replace a named list (deck, want list, ...) from paste text. Headers like '# Avatar', '# Spellbook', '# Atlas', '# Collection' become sections. Warns about copy-limit violations for decks.",
            json!({"name": {"type": "string"}, "text": {"type": "string", "description": "Paste list with optional section headers"},
                   "kind": {"type": "string", "description": "deck, want, upgrade, sell or anything else. Default: deck for new lists, unchanged for existing ones"},
                   "replace": {"type": "boolean", "description": "Replace the list's cards (default true); false adds to them"},
                   "note": {"type": "string"}}), &["name", "text"]),
        tool("list_add",
            "Add cards to an existing list.",
            json!({"name": {"type": "string"}, "cards": cards,
                   "section": {"type": "string", "description": "Section for lines without a '# Section' header, default 'main' (decks use avatar, spellbook, atlas, collection)"}}),
            &["name", "cards"]),
        tool("list_remove",
            "Remove up to the given quantities of cards from a list.",
            json!({"name": {"type": "string"}, "cards": cards,
                   "section": {"type": "string", "description": "Only remove from this section; default: any section"}}),
            &["name", "cards"]),
        tool("list_show",
            "Show a list in paste format with '# Section' headers.",
            json!({"name": {"type": "string"}}), &["name"]),
        tool("lists",
            "All lists with kind and card count.",
            json!({"kind": {"type": "string", "description": "Only lists of this kind"}}), &[]),
        tool("list_value",
            "Value of a whole list at Cardmarket prices (EUR, cheapest set per card), most valuable cards first. For the cost of only the missing cards use deck_delta.",
            json!({"name": {"type": "string"}}), &["name"]),
        tool("list_delete",
            "Delete a list.",
            json!({"name": {"type": "string"}}), &["name"]),
        tool("deck_delta",
            "What is still missing for a list: list quantity (all sections summed) minus holdings in the chosen layers, minus other lists. Returns a paste-ready missing list, what the missing cards cost on Cardmarket, and which layer covers how many.",
            json!({"name": {"type": "string"},
                   "layers": strs("Layers to subtract; default all layers"),
                   "minus_lists": strs("Other lists whose cards also count as covered")}),
            &["name"]),
        tool("cardmarket_wants",
            "Export a list for a Cardmarket wants list: 'N Name' lines with Cardmarket's product names, split into blocks of at most 150 lines. By default exports only what is missing (same rules and arguments as deck_delta). Cards Cardmarket does not sell are listed separately.",
            json!({"name": {"type": "string"},
                   "missing_only": {"type": "boolean", "description": "Export only missing copies (default true); false exports the whole list"},
                   "layers": strs("Layers to subtract; default all layers"),
                   "minus_lists": strs("Other lists whose cards also count as covered")}),
            &["name"]),
    ])
}

// ---------- dispatch ----------

pub fn call(db: &mut Db, name: &str, args: &Value) -> Result<String> {
    // These run their own transactions.
    let synced = match name {
        "sync_cards" => Some(sync_cards(db, args)),
        "sync_prices" => Some(sync_cardmarket(db)),
        "import_phone_scans" => Some(import_phone_scans(db, args)),
        _ => None,
    };
    if let Some(result) = synced {
        if result.is_ok() {
            export(db);
        }
        return result;
    }
    let handler: fn(&Db, &Value) -> Result<String> = match name {
        "search_cards" => search_cards,
        "get_card" => get_card,
        "collection_add" => collection_add,
        "collection_remove" => collection_remove,
        "collection_set" => collection_set,
        "collection_move" => collection_move,
        "collection_list" => collection_list,
        "collection_value" => collection_value,
        "list_value" => list_value,
        "list_import" => list_import,
        "list_add" => list_add,
        "list_remove" => list_remove,
        "list_show" => list_show,
        "lists" => lists,
        "list_delete" => list_delete,
        "deck_delta" => deck_delta,
        "cardmarket_wants" => cardmarket_wants,
        other => bail!("unknown tool '{other}'"),
    };
    // IMMEDIATE takes the write lock up front. A deferred transaction that reads first and then
    // writes fails at once if the entry app wrote in between, without waiting.
    db.conn.execute_batch("BEGIN IMMEDIATE")?;
    let result = handler(db, args);
    if result.is_ok() {
        db.conn.execute_batch("COMMIT")?;
        if CHANGING_TOOLS.contains(&name) {
            export(db);
        }
    } else {
        db.conn.execute_batch("ROLLBACK").ok();
    }
    result
}

/// Tools that change holdings or lists: after them the iPhone app's copy is rewritten.
const CHANGING_TOOLS: [&str; 8] = [
    "collection_add",
    "collection_remove",
    "collection_set",
    "collection_move",
    "list_import",
    "list_add",
    "list_remove",
    "list_delete",
];

/// Where the iPhone app puts scanned lists: `Inbox` next to the collection copy.
fn inbox_dir(db: &Db) -> Option<PathBuf> {
    Some(db.export_path.as_ref()?.parent()?.join("Inbox"))
}

/// Adds the lists sent from the iPhone app (the `import_phone_scans` tool).
fn import_phone_scans(db: &mut Db, args: &Value) -> Result<String> {
    let dir = inbox_dir(db).ok_or_else(|| {
        anyhow!("no iCloud Drive folder for the iPhone app: iCloud Drive is not set up or SORCERY_EXPORT is off")
    })?;
    let layer = opt_str(args, "layer").map(str::to_lowercase);
    Ok(match import_inbox(db, layer)? {
        Some((n, out)) => format!("Imported {n} list(s) from the phone:{out}"),
        None => format!("No scans from the phone waiting in {}.", dir.display()),
    })
}

/// The scan files waiting in the Inbox, oldest name first.
fn inbox_files(dir: &Path) -> Vec<PathBuf> {
    let mut files: Vec<PathBuf> = std::fs::read_dir(dir)
        .map(|entries| entries.filter_map(|e| e.ok().map(|e| e.path())).collect())
        .unwrap_or_default();
    files.retain(|p| p.extension().is_some_and(|x| x == "txt"));
    files.sort();
    files
}

/// Imports the lists sent from the iPhone app: text files of "N Name" lines with a
/// "// layer: owned" line; `layer` overrides that. Imported files are deleted. Returns how many
/// files and a report, or None when nothing new waited. Doesn't write the phone's copy: the
/// caller does.
///
/// The server, a second server (Claude Code and Claude Desktop) and the entry app all import.
/// Each imported file is recorded in `inbox_imports` (name and text) in the same transaction, so
/// whoever gets the write lock next skips it, even before it is deleted. The phone skips the
/// files its copy lists there, too.
pub fn import_inbox(db: &mut Db, layer: Option<String>) -> Result<Option<(usize, String)>> {
    let Some(dir) = inbox_dir(db) else { return Ok(None) };
    // Cheap check first, so an empty Inbox doesn't take the write lock every few seconds.
    if inbox_files(&dir).is_empty() {
        return Ok(None);
    }
    db.conn.execute_batch("BEGIN IMMEDIATE")?;
    let files = inbox_files(&dir);
    let mut imported = 0;
    let result = (|| -> Result<String> {
        let mut out = String::new();
        for file in &files {
            let text = std::fs::read_to_string(file).with_context(|| format!("reading {}", file.display()))?;
            let name = file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            let done: Option<String> = db
                .conn
                .query_row("SELECT content FROM inbox_imports WHERE file = ?1", [&name], |r| r.get(0))
                .optional()?;
            if done.as_deref() == Some(text.as_str()) {
                continue;
            }
            let sent_layer = text
                .lines()
                .find_map(|l| l.trim().strip_prefix("// layer:").map(|x| x.trim().to_lowercase()))
                .filter(|l| !l.is_empty());
            let layer = layer.clone().or(sent_layer).unwrap_or_else(|| "owned".into());
            let (cards, unknown) = resolve_entries(db, parse_list(&text))?;
            writeln!(out, "\n{name} → {layer}:")?;
            for (card, qty) in merge_sections(&cards) {
                let now = db.holdings_add(&card, &layer, qty)?;
                writeln!(out, "+{qty} {card} (now {now})")?;
            }
            out.push_str(&unknown_report(db, &unknown)?);
            db.conn.execute(
                "INSERT OR REPLACE INTO inbox_imports (file, content, imported_at) VALUES (?1, ?2, datetime('now'))",
                [&name, &text],
            )?;
            imported += 1;
        }
        db.conn.execute_batch("COMMIT")?;
        Ok(out)
    })();
    let out = match result {
        Ok(out) => out,
        Err(e) => {
            db.conn.execute_batch("ROLLBACK").ok();
            return Err(e);
        }
    };
    // All of them are in the database now. One that can't be deleted is skipped next time.
    for file in &files {
        if let Err(e) = std::fs::remove_file(file) {
            eprintln!("sorcery-mcp: {} imported but not deleted: {e}", file.display());
        }
    }
    Ok((imported > 0).then_some((imported, out)))
}

/// Imports the phone's scans every 20 seconds, on its own connection, for as long as the
/// program runs: cards sent from the phone arrive without asking Claude. Does nothing without
/// an iCloud folder.
pub fn watch_inbox(path: PathBuf, export_path: Option<PathBuf>) {
    if export_path.is_none() {
        return;
    }
    std::thread::spawn(move || {
        let mut db = match Db::open(&path) {
            Ok(db) => db,
            Err(e) => return eprintln!("sorcery-mcp: Inbox import off: {e:#}"),
        };
        db.export_path = export_path;
        loop {
            match import_inbox(&mut db, None) {
                Ok(Some((n, out))) => {
                    eprintln!("sorcery-mcp: imported {n} list(s) from the phone:{out}");
                    export(&db);
                }
                Ok(None) => {}
                Err(e) => eprintln!("sorcery-mcp: Inbox import failed, trying again later: {e:#}"),
            }
            std::thread::sleep(Duration::from_secs(20));
        }
    });
}

/// A failed copy must not fail the tool: the change itself is saved.
pub fn export(db: &Db) {
    if let Err(e) = db.export_snapshot() {
        eprintln!("sorcery-mcp: copy for the iPhone app not written: {e:#}");
    }
}

// ---------- argument helpers ----------

fn opt_str<'a>(a: &'a Value, k: &str) -> Option<&'a str> {
    a.get(k).and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty())
}

fn req_str<'a>(a: &'a Value, k: &str) -> Result<&'a str> {
    opt_str(a, k).ok_or_else(|| anyhow!("missing required argument '{k}'"))
}

fn opt_int(a: &Value, k: &str) -> Result<Option<i64>> {
    match a.get(k) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => v
            .as_i64()
            .or_else(|| v.as_f64().filter(|f| f.fract() == 0.0).map(|f| f as i64))
            .or_else(|| v.as_str().and_then(|s| s.trim().parse().ok()))
            .map(Some)
            .ok_or_else(|| anyhow!("'{k}' must be an integer")),
    }
}

fn opt_bool(a: &Value, k: &str) -> Result<Option<bool>> {
    match a.get(k) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Bool(b)) => Ok(Some(*b)),
        Some(Value::String(s)) if s.eq_ignore_ascii_case("true") => Ok(Some(true)),
        Some(Value::String(s)) if s.eq_ignore_ascii_case("false") => Ok(Some(false)),
        _ => bail!("'{k}' must be true or false"),
    }
}

/// Accepts a JSON array of strings or a comma-separated string.
fn opt_strs(a: &Value, k: &str) -> Result<Option<Vec<String>>> {
    let items: Vec<String> = match a.get(k) {
        None | Some(Value::Null) => return Ok(None),
        Some(Value::String(s)) => s.split(',').map(|x| x.trim().to_string()).collect(),
        Some(Value::Array(v)) => v
            .iter()
            .map(|x| x.as_str().map(|s| s.trim().to_string()).ok_or_else(|| anyhow!("'{k}' must contain strings")))
            .collect::<Result<_>>()?,
        _ => bail!("'{k}' must be a list of strings"),
    };
    let items: Vec<String> = items.into_iter().filter(|s| !s.is_empty()).collect();
    Ok((!items.is_empty()).then_some(items))
}

fn layer_arg(a: &Value, k: &str, default: Option<&str>) -> Result<String> {
    match opt_str(a, k).or(default) {
        Some(l) => Ok(l.to_lowercase()),
        None => bail!("missing required argument '{k}'"),
    }
}

fn parse_cards(a: &Value, k: &str) -> Result<Vec<Entry>> {
    let entries = parse_list(req_str(a, k)?);
    if entries.is_empty() {
        bail!("no cards found in '{k}'; use lines like '3 Cave-In'");
    }
    Ok(entries)
}

// ---------- name resolution ----------

struct Unknown {
    typed: String,
    suggestions: Vec<String>,
}

/// Resolves entry names to canonical card names. Unknown names are returned separately.
fn resolve_entries(db: &Db, entries: Vec<Entry>) -> Result<(Vec<Entry>, Vec<Unknown>)> {
    let mut known: Vec<Entry> = Vec::new();
    let mut unknown = Vec::new();
    for mut e in entries {
        let (mut name, mut ok, suggestions) = db.resolve(&e.name)?;
        if !ok {
            // Names that start with a number: a bare "13 Treasures of Britain" parses as 13 copies.
            let (full, full_ok, _) = db.resolve(&format!("{} {}", e.qty, e.name))?;
            if full_ok {
                (name, ok, e.qty) = (full, true, 1);
            }
        }
        if !ok {
            unknown.push(Unknown { typed: e.name, suggestions });
            continue;
        }
        match known.iter_mut().find(|k| k.section == e.section && k.name.eq_ignore_ascii_case(&name)) {
            Some(k) => k.qty += e.qty,
            None => known.push(Entry { section: e.section, qty: e.qty, name }),
        }
    }
    Ok((known, unknown))
}

/// Sums entries over sections, keeping first-seen order.
fn merge_sections(entries: &[Entry]) -> Vec<(String, i64)> {
    let mut out: Vec<(String, i64)> = Vec::new();
    for e in entries {
        match out.iter_mut().find(|(n, _)| n.eq_ignore_ascii_case(&e.name)) {
            Some((_, q)) => *q += e.qty,
            None => out.push((e.name.clone(), e.qty)),
        }
    }
    out
}

fn unknown_report(db: &Db, unknown: &[Unknown]) -> Result<String> {
    let mut out = String::new();
    if db.card_count()? == 0 {
        out.push_str("\nNote: card database is empty, names were stored as typed. Run sync_cards to validate names.\n");
    }
    if unknown.is_empty() {
        return Ok(out);
    }
    out.push_str("\nUnknown card names (not stored):\n");
    for u in unknown {
        if u.suggestions.is_empty() {
            writeln!(out, "- {} (no close match)", u.typed)?;
        } else {
            writeln!(out, "- {} (did you mean: {}?)", u.typed, u.suggestions.join(", "))?;
        }
    }
    Ok(out)
}

fn resolve_one(db: &Db, typed: &str) -> Result<String> {
    let (name, ok, sugg) = db.resolve(typed)?;
    if ok {
        return Ok(name);
    }
    if sugg.is_empty() {
        bail!("unknown card '{typed}'");
    }
    bail!("unknown card '{typed}'. Did you mean: {}?", sugg.join(", "))
}

fn require_list(db: &Db, name: &str) -> Result<i64> {
    db.list_id(name)?
        .ok_or_else(|| anyhow!("no list named '{name}'. Use the 'lists' tool to see existing lists"))
}

// ---------- cards ----------

fn sync_cards(db: &mut Db, args: &Value) -> Result<String> {
    let (json, source) = match opt_str(args, "path") {
        Some(p) => {
            let text = std::fs::read_to_string(p).with_context(|| format!("reading {p}"))?;
            (serde_json::from_str::<Value>(&text).with_context(|| format!("parsing {p}"))?, p.to_string())
        }
        None => (download_cards()?, CARDS_URL.to_string()),
    };
    let n = db.import_cards(&json)?;
    if n == 0 {
        bail!("no cards found in {source}");
    }
    let total = db.card_count()?;
    let mut out = format!("Imported {n} cards from {source}. Card database now has {total} cards.\n");

    match opt_str(args, "cardmarket_path") {
        Some(p) => {
            let (matched, products) = db.import_cardmarket(&read_json(p)?)?;
            writeln!(out, "Cardmarket: {matched} of {total} cards are sold on Cardmarket ({products} products read). No prices imported.")?;
        }
        // A local card import usually means offline: don't reach for Cardmarket.
        None if opt_str(args, "path").is_some() => {}
        None => match sync_cardmarket(db) {
            Ok(t) => out.push_str(&t),
            Err(e) => writeln!(out, "Cardmarket names and prices not updated: {e:#}")?,
        },
    }
    Ok(out)
}

/// Downloads Cardmarket's product list, expansion names and price guide.
fn sync_cardmarket(db: &mut Db) -> Result<String> {
    let total = db.card_count()?;
    if total == 0 {
        bail!("card database is empty; run sync_cards first");
    }
    let singles = download_json(CARDMARKET_URL).context("downloading Cardmarket product list")?;
    let (matched, products) = db.import_cardmarket(&singles)?;
    let mut out = format!("Cardmarket: {matched} of {total} cards are sold on Cardmarket ({products} products read).\n");
    // Set names only label prices; carry on without them.
    match download_json(CARDMARKET_NONSINGLES_URL).and_then(|v| db.import_cm_expansions(&v)) {
        Ok(_) => {}
        Err(e) => writeln!(out, "Set names not updated: {e:#}")?,
    }
    let guide = download_json(CARDMARKET_PRICES_URL).context("downloading Cardmarket price guide")?;
    let (priced, date) = db.import_cm_prices(&guide)?;
    writeln!(out, "Prices: {priced} products priced, Cardmarket price guide of {date}.")?;
    Ok(out)
}

fn read_json(path: &str) -> Result<Value> {
    let text = std::fs::read_to_string(path).with_context(|| format!("reading {path}"))?;
    serde_json::from_str(&text).with_context(|| format!("parsing {path}"))
}

fn download_cards() -> Result<Value> {
    download_json(CARDS_URL).context("downloading card database")
}

fn download_json(url: &str) -> Result<Value> {
    let config = ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(120)))
        .build();
    let agent = ureq::Agent::new_with_config(config);
    let mut resp = agent.get(url).call()?;
    Ok(resp.body_mut().with_config().limit(DOWNLOAD_LIMIT).read_json::<Value>()?)
}

fn require_cards(db: &Db) -> Result<()> {
    if db.card_count()? == 0 {
        bail!("card database is empty; run sync_cards first");
    }
    Ok(())
}

fn search_cards(db: &Db, a: &Value) -> Result<String> {
    require_cards(db)?;
    let limit = opt_int(a, "limit")?.unwrap_or(20).clamp(1, 200);
    let cards = db.search_cards(opt_str(a, "query"), opt_str(a, "type"), opt_str(a, "element"), opt_str(a, "rarity"), limit)?;
    if cards.is_empty() {
        return Ok("No cards match.".into());
    }
    let mut out = format!("{} card{}", cards.len(), if cards.len() == 1 { "" } else { "s" });
    if cards.len() as i64 == limit {
        out.push_str(" (limit reached; narrow the search or raise 'limit')");
    }
    out.push_str(":\n");
    for c in &cards {
        writeln!(out, "{}", c.describe())?;
    }
    Ok(out)
}

// ---------- prices ----------

fn eur(x: f64) -> String {
    format!("{x:.2} EUR")
}

/// One line saying where prices come from, or that there are none.
fn price_note(db: &Db) -> Result<Option<String>> {
    let Some((date, fetched)) = db.prices_date()? else { return Ok(None) };
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let mut note = format!("Prices: Cardmarket trend in EUR from {date}, cheapest set per card.");
    if now.saturating_sub(fetched) > PRICES_STALE_DAYS * 86_400 {
        note.push_str(" Over a week old; run sync_prices for current prices.");
    }
    Ok(Some(note))
}

const NO_PRICES: &str = "No prices yet: run sync_prices.";

struct Valued {
    name: String,
    qty: i64,
    unit: f64,
    set: String,
}

/// Values cards at their cheapest normal price. Returns (total, priced cards by unit price
/// descending, names without a price).
fn valuate(prices: &HashMap<String, CardPrice>, items: &[(String, i64)]) -> (f64, Vec<Valued>, Vec<String>) {
    let mut priced = Vec::new();
    let mut unpriced = Vec::new();
    for (name, qty) in items {
        match prices.get(&name.to_lowercase()).and_then(|p| p.normal.clone()) {
            Some((unit, set)) => priced.push(Valued { name: name.clone(), qty: *qty, unit, set }),
            None => unpriced.push(name.clone()),
        }
    }
    priced.sort_by(|a, b| b.unit.total_cmp(&a.unit).then(a.name.cmp(&b.name)));
    let total = priced.iter().map(|v| v.unit * v.qty as f64).sum();
    (total, priced, unpriced)
}

fn valued_line(v: &Valued) -> String {
    if v.qty == 1 {
        format!("1 {}: {} ({})", v.name, eur(v.unit), v.set)
    } else {
        format!("{} {}: {} each ({}), {}", v.qty, v.name, eur(v.unit), v.set, eur(v.unit * v.qty as f64))
    }
}

fn get_card(db: &Db, a: &Value) -> Result<String> {
    let typed = req_str(a, "name")?;
    let name = resolve_one(db, typed)?;
    let mut out = String::new();
    match db.get_card(&name)? {
        Some(c) => {
            writeln!(out, "{}", c.describe())?;
            match copy_limit(&c.card_type, &c.rarity) {
                Some(l) => writeln!(out, "Copy limit: {l}")?,
                None => writeln!(out, "Copy limit: none (no rarity)")?,
            }
        }
        None => writeln!(out, "{name}: no card data (card database is empty; run sync_cards)")?,
    }
    if db.prices_date()?.is_some() {
        match db.prices().unwrap_or_default().get(&name.to_lowercase()) {
            None => writeln!(out, "Price: not sold on Cardmarket")?,
            Some(p) => {
                let part = |p: &Option<(f64, String)>| match p {
                    Some((x, set)) => format!("{} ({set})", eur(*x)),
                    None => "no price".into(),
                };
                writeln!(out, "Price: {}, foil {}", part(&p.normal), part(&p.foil))?;
            }
        }
    }
    let holdings = db.holdings_of(&name)?;
    if holdings.is_empty() {
        out.push_str("Holdings: none");
    } else {
        let parts: Vec<String> = holdings.iter().map(|(l, q)| format!("{l} {q}")).collect();
        write!(out, "Holdings: {}", parts.join(", "))?;
    }
    Ok(out)
}

// ---------- collection ----------

fn collection_add(db: &Db, a: &Value) -> Result<String> {
    let layer = layer_arg(a, "layer", Some("owned"))?;
    let (cards, unknown) = resolve_entries(db, parse_cards(a, "cards")?)?;
    let mut out = String::new();
    if cards.is_empty() {
        out.push_str("Nothing added.\n");
    } else {
        writeln!(out, "Added to {layer}:")?;
        for (name, qty) in merge_sections(&cards) {
            let now = db.holdings_add(&name, &layer, qty)?;
            writeln!(out, "+{qty} {name} (now {now})")?;
        }
    }
    out.push_str(&unknown_report(db, &unknown)?);
    Ok(out)
}

fn collection_remove(db: &Db, a: &Value) -> Result<String> {
    let layer = layer_arg(a, "layer", None)?;
    let (cards, unknown) = resolve_entries(db, parse_cards(a, "cards")?)?;
    let mut out = format!("Removed from {layer}:\n");
    for (name, qty) in merge_sections(&cards) {
        let removed = db.holdings_remove(&name, &layer, qty)?;
        let now = db.holding(&name, &layer)?;
        if removed == 0 {
            writeln!(out, "{name}: none in {layer}")?;
        } else if removed < qty {
            writeln!(out, "-{removed} {name} (now {now}; asked for {qty}, only had {removed})")?;
        } else {
            writeln!(out, "-{removed} {name} (now {now})")?;
        }
    }
    out.push_str(&unknown_report(db, &unknown)?);
    Ok(out)
}

fn collection_set(db: &Db, a: &Value) -> Result<String> {
    let name = resolve_one(db, req_str(a, "name")?)?;
    let qty = opt_int(a, "qty")?.ok_or_else(|| anyhow!("missing required argument 'qty'"))?;
    if qty < 0 {
        bail!("'qty' must be 0 or more");
    }
    let layer = layer_arg(a, "layer", None)?;
    let was = db.holding(&name, &layer)?;
    db.holdings_set(&name, &layer, qty)?;
    Ok(format!("{name} in {layer}: {was} -> {qty}"))
}

fn collection_move(db: &Db, a: &Value) -> Result<String> {
    let from = layer_arg(a, "from", None)?;
    let to = layer_arg(a, "to", None)?;
    if from == to {
        bail!("'from' and 'to' are the same layer");
    }
    let mut out = String::new();
    let mut moved_lines = Vec::new();
    let mut unknown = Vec::new();
    if opt_str(a, "cards").is_none() {
        for (card, _, qty) in db.holdings_list(Some(&from), None)? {
            let moved = db.holdings_remove(&card, &from, qty)?;
            db.holdings_add(&card, &to, moved)?;
            moved_lines.push(format!("{moved} {card}"));
        }
        if moved_lines.is_empty() {
            return Ok(format!("Layer '{from}' is empty; nothing moved."));
        }
    } else {
        let (cards, unk) = resolve_entries(db, parse_cards(a, "cards")?)?;
        unknown = unk;
        let mut short = Vec::new();
        for (name, qty) in merge_sections(&cards) {
            let moved = db.holdings_remove(&name, &from, qty)?;
            if moved > 0 {
                db.holdings_add(&name, &to, moved)?;
                moved_lines.push(format!("{moved} {name}"));
            }
            if moved < qty {
                short.push(format!("{name}: asked for {qty}, {from} had {moved}"));
            }
        }
        if !short.is_empty() {
            writeln!(out, "Not enough in {from}:\n{}\n", short.join("\n"))?;
        }
    }
    let total: i64 = moved_lines
        .iter()
        .filter_map(|l| l.split_once(' ').and_then(|(q, _)| q.parse::<i64>().ok()))
        .sum();
    let head = format!("Moved {total} copies ({} cards) from {from} to {to}:\n{}\n", moved_lines.len(), moved_lines.join("\n"));
    out.insert_str(0, &head);
    out.push_str(&unknown_report(db, &unknown)?);
    Ok(out)
}

fn collection_list(db: &Db, a: &Value) -> Result<String> {
    let layer = opt_str(a, "layer").map(str::to_lowercase);
    let query = opt_str(a, "query");
    let mut out = String::new();
    if layer.is_none() && query.is_none() {
        let summary = db.layer_summary()?;
        if summary.is_empty() {
            return Ok("Collection is empty.".into());
        }
        out.push_str("Layers:\n");
        for (l, cards, copies) in &summary {
            writeln!(out, "  {l}: {copies} copies, {cards} cards")?;
        }
        out.push('\n');
    }
    let rows = db.holdings_list(layer.as_deref(), query)?;
    if rows.is_empty() {
        out.push_str("No holdings match.");
        return Ok(out);
    }
    let mut current = "";
    for (card, l, qty) in &rows {
        if l != current {
            if !current.is_empty() {
                out.push('\n');
            }
            writeln!(out, "# {l}")?;
            current = l;
        }
        writeln!(out, "{qty} {card}")?;
    }
    Ok(out)
}

// ---------- lists ----------

fn section_summary(db: &Db, id: i64) -> Result<(i64, String)> {
    let mut sections: Vec<(String, i64)> = Vec::new();
    for (s, _, q) in db.list_cards(id)? {
        match sections.iter_mut().find(|(n, _)| *n == s) {
            Some((_, t)) => *t += q,
            None => sections.push((s, q)),
        }
    }
    let total = sections.iter().map(|(_, q)| q).sum();
    let text = sections.iter().map(|(s, q)| format!("{s} {q}")).collect::<Vec<_>>().join(", ");
    Ok((total, text))
}

/// Copy-limit warnings for decks, counting all sections together.
fn limit_warnings(db: &Db, id: i64) -> Result<String> {
    let (_, kind, _) = db.list_meta(id)?;
    if !kind.eq_ignore_ascii_case("deck") {
        return Ok(String::new());
    }
    let entries: Vec<Entry> = db
        .list_cards(id)?
        .into_iter()
        .map(|(section, name, qty)| Entry { section, qty, name })
        .collect();
    let mut out = String::new();
    let mut avatars = Vec::new();
    for (name, total) in merge_sections(&entries) {
        let Some(card) = db.get_card(&name)? else { continue };
        if card.card_type.eq_ignore_ascii_case("avatar") {
            avatars.push(format!("{total} {name}"));
        }
        if let Some(limit) = copy_limit(&card.card_type, &card.rarity).filter(|l| total > *l) {
            let why = if card.card_type.eq_ignore_ascii_case("avatar") { "Avatar".to_string() } else { card.rarity.clone() };
            writeln!(out, "- {name}: {total} copies, {why} limit is {limit}")?;
        }
    }
    if avatars.len() > 1 {
        writeln!(out, "- {} Avatars ({}); a deck has exactly one", avatars.len(), avatars.join(", "))?;
    }
    if !out.is_empty() {
        out.insert_str(0, "\nCopy-limit violations (all sections counted):\n");
    }
    Ok(out)
}

fn list_import(db: &Db, a: &Value) -> Result<String> {
    let name = req_str(a, "name")?;
    let entries = parse_list(req_str(a, "text")?);
    if entries.is_empty() {
        bail!("no cards found in 'text'; use lines like '3 Cave-In'");
    }
    let existing = db.list_id(name)?;
    let kind = match (opt_str(a, "kind"), existing) {
        (Some(k), _) => k.to_lowercase(),
        (None, Some(id)) => db.list_meta(id)?.1,
        (None, None) => "deck".into(),
    };
    let replace = opt_bool(a, "replace")?.unwrap_or(true);
    let (cards, unknown) = resolve_entries(db, entries)?;
    let id = db.list_upsert(name, &kind, opt_str(a, "note"))?;
    if replace {
        db.list_clear(id)?;
    }
    for e in &cards {
        db.list_add(id, &e.section, &e.name, e.qty)?;
    }
    let (stored_name, _, _) = db.list_meta(id)?;
    let verb = match (existing, replace) {
        (None, _) => "Created",
        (Some(_), true) => "Replaced",
        (Some(_), false) => "Added to",
    };
    let (total, sections) = section_summary(db, id)?;
    let mut out = format!("{verb} list '{stored_name}' ({kind}): {total} cards ({sections})\n");
    out.push_str(&unknown_report(db, &unknown)?);
    out.push_str(&limit_warnings(db, id)?);
    Ok(out)
}

fn list_add(db: &Db, a: &Value) -> Result<String> {
    let id = require_list(db, req_str(a, "name")?)?;
    let section = opt_str(a, "section").map(str::to_lowercase);
    let (cards, unknown) = resolve_entries(db, parse_cards(a, "cards")?)?;
    let (list_name, _, _) = db.list_meta(id)?;
    let mut out = format!("Added to '{list_name}':\n");
    for e in &cards {
        let sec = match (&section, e.section.as_str()) {
            (Some(s), DEFAULT_SECTION) => s.as_str(),
            _ => e.section.as_str(),
        };
        db.list_add(id, sec, &e.name, e.qty)?;
        writeln!(out, "+{} {} ({sec})", e.qty, e.name)?;
    }
    let (total, sections) = section_summary(db, id)?;
    writeln!(out, "List now has {total} cards ({sections}).")?;
    out.push_str(&unknown_report(db, &unknown)?);
    out.push_str(&limit_warnings(db, id)?);
    Ok(out)
}

fn list_remove(db: &Db, a: &Value) -> Result<String> {
    let id = require_list(db, req_str(a, "name")?)?;
    let section = opt_str(a, "section").map(str::to_lowercase);
    let (cards, unknown) = resolve_entries(db, parse_cards(a, "cards")?)?;
    let (list_name, _, _) = db.list_meta(id)?;
    let mut out = format!("Removed from '{list_name}':\n");
    for e in &cards {
        let sec = if e.section != DEFAULT_SECTION { Some(e.section.as_str()) } else { section.as_deref() };
        let removed = db.list_remove(id, sec, &e.name, e.qty)?;
        let place = sec.map(|s| format!(" in {s}")).unwrap_or_default();
        if removed == 0 {
            writeln!(out, "{}: not in list{place}", e.name)?;
        } else if removed < e.qty {
            writeln!(out, "-{removed} {} (asked for {}, list had {removed}{place})", e.name, e.qty)?;
        } else {
            writeln!(out, "-{removed} {}", e.name)?;
        }
    }
    let (total, sections) = section_summary(db, id)?;
    writeln!(out, "List now has {total} cards ({sections}).")?;
    out.push_str(&unknown_report(db, &unknown)?);
    Ok(out)
}

fn capitalize(s: &str) -> String {
    let mut c = s.chars();
    match c.next() {
        Some(f) => f.to_uppercase().chain(c).collect(),
        None => String::new(),
    }
}

fn list_show(db: &Db, a: &Value) -> Result<String> {
    let id = require_list(db, req_str(a, "name")?)?;
    let (name, kind, note) = db.list_meta(id)?;
    let rows = db.list_cards(id)?;
    let total: i64 = rows.iter().map(|(_, _, q)| q).sum();
    // '//' lines are skipped by the parser, so the whole output can be re-imported.
    let mut out = format!("// {name} ({kind}, {total} cards)\n");
    if let Some(n) = note.filter(|n| !n.is_empty()) {
        writeln!(out, "// {}", n.replace('\n', " "))?;
    }
    let only_main = rows.iter().all(|(s, _, _)| s == DEFAULT_SECTION);
    let mut current: Option<&str> = None;
    for (section, card, qty) in &rows {
        if !only_main && current != Some(section.as_str()) {
            writeln!(out, "\n# {}", capitalize(section))?;
            current = Some(section);
        }
        writeln!(out, "{qty} {card}")?;
    }
    Ok(out)
}

fn lists(db: &Db, a: &Value) -> Result<String> {
    let rows = db.lists(opt_str(a, "kind"))?;
    if rows.is_empty() {
        return Ok("No lists.".into());
    }
    let mut out = String::new();
    for (name, kind, note, total) in rows {
        write!(out, "{name} — {kind}, {total} cards")?;
        if let Some(n) = note.filter(|n| !n.is_empty()) {
            write!(out, " — {}", n.replace('\n', " "))?;
        }
        out.push('\n');
    }
    Ok(out)
}

fn list_delete(db: &Db, a: &Value) -> Result<String> {
    let id = require_list(db, req_str(a, "name")?)?;
    let (name, kind, _) = db.list_meta(id)?;
    let (total, _) = section_summary(db, id)?;
    db.list_delete(id)?;
    Ok(format!("Deleted list '{name}' ({kind}, {total} cards)."))
}

// ---------- delta ----------

#[derive(Debug, Clone, PartialEq)]
pub struct DeltaRow {
    pub name: String,
    pub need: i64,
    /// (layer or "list <name>", copies covered), in subtraction order.
    pub covered: Vec<(String, i64)>,
    pub missing: i64,
}

/// All layers in use: owned, ordered, promised first, then the rest alphabetically.
pub fn all_layers(db: &Db) -> Result<Vec<String>> {
    let mut layers: Vec<String> = db.layer_summary()?.into_iter().map(|(l, _, _)| l.to_lowercase()).collect();
    layers.dedup();
    let rank = |l: &str| ["owned", "ordered", "promised"].iter().position(|x| *x == l).unwrap_or(3);
    layers.sort_by(|a, b| rank(a).cmp(&rank(b)).then(a.cmp(b)));
    Ok(layers)
}

pub fn compute_delta(db: &Db, list_id: i64, layers: &[String], minus: &[(String, i64)]) -> Result<Vec<DeltaRow>> {
    let to_entries = |id: i64| -> Result<Vec<(String, i64)>> {
        let e: Vec<Entry> = db
            .list_cards(id)?
            .into_iter()
            .map(|(section, name, qty)| Entry { section, qty, name })
            .collect();
        Ok(merge_sections(&e))
    };
    let holdings = db.holdings_by_card(layers)?;
    let mut minus_left: Vec<(String, HashMap<String, i64>)> = Vec::new();
    for (name, id) in minus {
        let m = to_entries(*id)?.into_iter().map(|(n, q)| (n.to_lowercase(), q)).collect();
        minus_left.push((name.clone(), m));
    }
    let mut rows = Vec::new();
    for (name, need) in to_entries(list_id)? {
        let key = name.to_lowercase();
        let mut left = need;
        let mut covered = Vec::new();
        if let Some(h) = holdings.get(&key) {
            for layer in layers {
                let have: i64 = h.iter().filter(|(l, _)| l.eq_ignore_ascii_case(layer)).map(|(_, q)| q).sum();
                let take = have.min(left);
                if take > 0 {
                    covered.push((layer.clone(), take));
                    left -= take;
                }
            }
        }
        // A copy in another list is used up once, so two cards on one list can't both claim it.
        for (list_name, m) in minus_left.iter_mut() {
            if let Some(have) = m.get_mut(&key) {
                let take = (*have).min(left);
                if take > 0 {
                    covered.push((format!("list {list_name}"), take));
                    *have -= take;
                    left -= take;
                }
            }
        }
        rows.push(DeltaRow { name, need, covered, missing: left });
    }
    Ok(rows)
}

/// The `layers` and `minus_lists` arguments of deck_delta and cardmarket_wants.
fn delta_args(db: &Db, a: &Value, id: i64) -> Result<(Vec<String>, Vec<(String, i64)>)> {
    let layers = match opt_strs(a, "layers")? {
        Some(l) => l.into_iter().map(|s| s.to_lowercase()).collect(),
        None => all_layers(db)?,
    };
    let mut minus = Vec::new();
    for m in opt_strs(a, "minus_lists")?.unwrap_or_default() {
        let mid = require_list(db, &m)?;
        if mid == id {
            bail!("'minus_lists' contains the list itself");
        }
        minus.push((db.list_meta(mid)?.0, mid));
    }
    Ok((layers, minus))
}

/// "Layers subtracted: owned, promised. Lists subtracted: none."
fn subtracted_text(layers: &[String], minus: &[(String, i64)]) -> String {
    let layer_text = if layers.is_empty() { "none".to_string() } else { layers.join(", ") };
    let minus_text = if minus.is_empty() {
        "none".to_string()
    } else {
        minus.iter().map(|(n, _)| n.as_str()).collect::<Vec<_>>().join(", ")
    };
    format!("Layers subtracted: {layer_text}. Lists subtracted: {minus_text}.")
}

fn deck_delta(db: &Db, a: &Value) -> Result<String> {
    let id = require_list(db, req_str(a, "name")?)?;
    let (list_name, _, _) = db.list_meta(id)?;
    let (layers, minus) = delta_args(db, a, id)?;
    let rows = compute_delta(db, id, &layers, &minus)?;

    let need: i64 = rows.iter().map(|r| r.need).sum();
    let missing: i64 = rows.iter().map(|r| r.missing).sum();
    let missing_rows: Vec<&DeltaRow> = rows.iter().filter(|r| r.missing > 0).collect();
    let mut out = format!(
        "Delta for '{list_name}': missing {missing} of {need} cards ({} of {} entries)\n{}\n",
        missing_rows.len(),
        rows.len(),
        subtracted_text(&layers, &minus)
    );
    if missing_rows.is_empty() {
        out.push_str("\nNothing missing.\n");
    } else {
        out.push_str("\nMissing:\n");
        for r in &missing_rows {
            writeln!(out, "{} {}", r.missing, r.name)?;
        }
        let items: Vec<(String, i64)> = missing_rows.iter().map(|r| (r.name.clone(), r.missing)).collect();
        out.push_str(&cost_section(db, &items, 5)?);
    }
    let covered: Vec<&DeltaRow> = rows.iter().filter(|r| !r.covered.is_empty()).collect();
    if !covered.is_empty() {
        out.push_str("\nCovered:\n");
        for r in covered {
            let parts: Vec<String> = r.covered.iter().map(|(src, q)| format!("{src} {q}")).collect();
            let status = if r.missing == 0 { "complete".to_string() } else { format!("missing {}", r.missing) };
            writeln!(out, "{}: need {}; {}; {status}", r.name, r.need, parts.join(", "))?;
        }
    }
    Ok(out)
}

fn cardmarket_wants(db: &Db, a: &Value) -> Result<String> {
    let id = require_list(db, req_str(a, "name")?)?;
    let (list_name, _, _) = db.list_meta(id)?;
    let missing_only = opt_bool(a, "missing_only")?.unwrap_or(true);
    // With nothing subtracted, the delta is the whole list.
    let (layers, minus) = if missing_only { delta_args(db, a, id)? } else { (vec![], vec![]) };
    let rows = compute_delta(db, id, &layers, &minus)?;
    let have_names = db.cardmarket_count()? > 0;

    let mut lines = Vec::new();
    let mut not_sold = Vec::new();
    for r in rows.iter().filter(|r| r.missing > 0) {
        match have_names.then(|| db.cardmarket_name(&r.name)).transpose()? {
            Some(Some(cm)) => lines.push(format!("{} {cm}", r.missing)),
            Some(None) => not_sold.push(format!("{} {}", r.missing, r.name)),
            None => lines.push(format!("{} {}", r.missing, r.name)),
        }
    }
    let copies: i64 = lines.iter().filter_map(|l| l.split_once(' ')?.0.parse::<i64>().ok()).sum();
    let what = if missing_only { format!("missing cards. {}", subtracted_text(&layers, &minus)) } else { "whole list.".into() };
    let mut out = format!("Cardmarket wants for '{list_name}', {what}\n");
    if !have_names {
        out.push_str("Note: Cardmarket names are not synced (run sync_cards), so card names are used as they are. Tokens may not match and cards Cardmarket doesn't sell are included.\n");
    }
    if lines.is_empty() {
        out.push_str("\nNothing to export.\n");
    } else {
        let blocks: Vec<&[String]> = lines.chunks(CARDMARKET_MAX_LINES).collect();
        writeln!(
            out,
            "{copies} copies in {} lines. Paste each block into a Cardmarket wants list (at most {CARDMARKET_MAX_LINES} lines per list).",
            lines.len()
        )?;
        for (i, block) in blocks.iter().enumerate() {
            writeln!(out, "\nList {} of {}:\n{}", i + 1, blocks.len(), block.join("\n"))?;
        }
    }
    if !not_sold.is_empty() {
        writeln!(out, "\nNot sold on Cardmarket (left out):\n{}", not_sold.join("\n"))?;
    }
    let items: Vec<(String, i64)> = rows.iter().filter(|r| r.missing > 0).map(|r| (r.name.clone(), r.missing)).collect();
    if !items.is_empty() {
        out.push_str(&cost_section(db, &items, 0)?);
    }
    Ok(out)
}

/// "Cost: ..." with the `top` most expensive cards. Empty when prices were never synced.
fn cost_section(db: &Db, items: &[(String, i64)], top: usize) -> Result<String> {
    let Some(note) = price_note(db)? else { return Ok(String::new()) };
    let (total, priced, unpriced) = valuate(&db.prices()?, items);
    let mut out = format!("\nCost: {} for the priced cards. {note}\n", eur(total));
    if top > 0 && !priced.is_empty() {
        out.push_str("Most expensive:\n");
        for v in priced.iter().take(top) {
            writeln!(out, "{}", valued_line(v))?;
        }
    }
    if !unpriced.is_empty() {
        writeln!(out, "No price (not on Cardmarket or no sales): {}", unpriced.join(", "))?;
    }
    Ok(out)
}

/// Lists valued cards and totals; shared by collection_value and list_value.
fn value_report(db: &Db, title: &str, items: &[(String, i64)], min_price: f64, limit: usize) -> Result<String> {
    let Some(note) = price_note(db)? else { bail!("{NO_PRICES}") };
    let (total, priced, unpriced) = valuate(&db.prices()?, items);
    let copies: i64 = items.iter().map(|(_, q)| q).sum();
    let mut out = format!("{title}: {} for {copies} copies. {note}\n", eur(total));
    out.push_str("Copies from older sets (Alpha especially) are usually worth more than this.\n");
    let shown: Vec<&Valued> = priced.iter().filter(|v| v.unit >= min_price).collect();
    if min_price > 0.0 {
        let sum: f64 = shown.iter().map(|v| v.unit * v.qty as f64).sum();
        let n: i64 = shown.iter().map(|v| v.qty).sum();
        let cards = if shown.len() == 1 { "card" } else { "cards" };
        writeln!(out, "Worth at least {} each: {} {cards}, {n} copies, {}.", eur(min_price), shown.len(), eur(sum))?;
    }
    out.push('\n');
    for v in shown.iter().take(limit) {
        writeln!(out, "{}", valued_line(v))?;
    }
    if shown.len() > limit {
        writeln!(out, "... {} more cards (raise 'limit' to see them)", shown.len() - limit)?;
    }
    if !unpriced.is_empty() {
        writeln!(out, "\nNo price (not on Cardmarket or no sales): {}", unpriced.join(", "))?;
    }
    Ok(out)
}

fn collection_value(db: &Db, a: &Value) -> Result<String> {
    let layer = layer_arg(a, "layer", Some("owned"))?;
    let min_price = match a.get("min_price") {
        None | Some(Value::Null) => 0.0,
        Some(v) => v
            .as_f64()
            .or_else(|| v.as_str().and_then(|s| s.trim().parse().ok()))
            .ok_or_else(|| anyhow!("'min_price' must be a number"))?,
    };
    let limit = opt_int(a, "limit")?.unwrap_or(50).max(1) as usize;
    let items: Vec<(String, i64)> = db.holdings_list(Some(&layer), None)?.into_iter().map(|(c, _, q)| (c, q)).collect();
    if items.is_empty() {
        return Ok(format!("Layer '{layer}' is empty."));
    }
    value_report(db, &format!("Value of {layer}"), &items, min_price, limit)
}

fn list_value(db: &Db, a: &Value) -> Result<String> {
    let id = require_list(db, req_str(a, "name")?)?;
    let (name, _, _) = db.list_meta(id)?;
    let items: Vec<(String, i64)> = compute_delta(db, id, &[], &[])?.into_iter().map(|r| (r.name, r.need)).collect();
    if items.is_empty() {
        return Ok(format!("List '{name}' is empty."));
    }
    value_report(db, &format!("Value of list '{name}'"), &items, 0.0, usize::MAX)
}

// ---------- tests ----------

#[cfg(test)]
mod tests {
    use super::*;

    const FIXTURES: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/docs/fixtures");

    fn fixture(name: &str) -> String {
        std::fs::read_to_string(format!("{FIXTURES}/{name}")).unwrap()
    }

    fn run(db: &mut Db, tool: &str, args: Value) -> String {
        call(db, tool, &args).unwrap_or_else(|e| panic!("{tool} failed: {e:#}"))
    }

    fn sample_cards() -> Value {
        json!([
            {"name": "Blink", "engine": {"type": "Magic", "rarity": "Ordinary", "cost": 1, "air": 1, "keywords": [], "rules": "Teleport an ally."},
             "printings": [{"set": {"name": "Beta"}}, {"slug": "001-blink-b-s", "set": {"name": "Alpha"}, "meta": {"finish": "Standard", "product": "Booster"}}, {"set": {"name": "Beta"}}]},
            {"name": "Wyvern", "engine": {"type": "Minion", "rarity": "Elite", "cost": 5, "attack": 4, "defense": 4, "fire": 2, "keywords": ["Airborne"], "rules": "Airborne"}},
            {"name": "Zap!", "engine": {"type": "Magic", "rarity": "Exceptional", "cost": 2, "air": 1, "rules": "Deal damage."}},
            {"name": "Archimago", "engine": {"type": "Avatar", "rules": "Avatar."}},
            {"name": "Frost Mage", "engine": {"type": "Avatar", "rarity": "Elite", "rules": "Avatar."}},
            {"name": "Maelström", "engine": {"type": "Magic", "rarity": "Elite", "water": 2, "rules": "Storm."}},
            {"name": "13 Treasures of Britain", "engine": {"type": "Artifact", "rarity": "Unique", "rules": "Treasures."}},
            {"name": "Skeleton", "engine": {"type": "Minion", "rules": "Token."}}
        ])
    }

    fn db_with_cards() -> Db {
        let mut db = Db::memory().unwrap();
        db.import_cards(&sample_cards()).unwrap();
        db
    }

    #[test]
    fn import_and_resolve() {
        let db = db_with_cards();
        assert_eq!(db.card_count().unwrap(), 8);
        assert_eq!(db.get_card("blink").unwrap().unwrap().sets, "Alpha, Beta");
        let printing: (String, String, String, String) = db
            .conn
            .query_row("SELECT card, set_name, finish, product FROM printings WHERE slug = '001-blink-b-s'", [], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
            })
            .unwrap();
        assert_eq!(printing, ("Blink".into(), "Alpha".into(), "Standard".into(), "Booster".into()));
        assert_eq!(db.resolve("zap").unwrap(), ("Zap!".into(), true, vec![]));
        let (_, ok, sugg) = db.resolve("Wyvern Hatchling").unwrap();
        assert!(!ok);
        assert_eq!(sugg, vec!["Wyvern".to_string()]);
    }

    #[test]
    fn resolve_ignores_accents_and_suggests_typos() {
        let db = db_with_cards();
        assert_eq!(db.resolve("maelstrom").unwrap(), ("Maelström".into(), true, vec![]));
        assert_eq!(db.resolve("Wyvren").unwrap(), ("Wyvren".into(), false, vec!["Wyvern".to_string()]));
        let (_, ok, sugg) = db.resolve("Maelstro").unwrap();
        assert!(!ok);
        assert_eq!(sugg, vec!["Maelström".to_string()]);
    }

    #[test]
    fn search_ignores_accents() {
        let mut db = db_with_cards();
        let out = run(&mut db, "search_cards", json!({"query": "maelstrom"}));
        assert!(out.starts_with("1 card:") && out.contains("Maelström"), "{out}");
        let out = run(&mut db, "search_cards", json!({"query": "MAELSTRÖM!"}));
        assert!(out.contains("Maelström"), "{out}");
        let out = run(&mut db, "search_cards", json!({"query": "teleport an"}));
        assert!(out.contains("Blink"), "{out}");
    }

    fn cardmarket_products() -> Value {
        json!({"products": [
            {"idProduct": 3, "name": "Blink", "idExpansion": 2},
            {"idProduct": 1, "name": "Blink", "idExpansion": 1},
            {"idProduct": 2, "name": "Skeleton Token", "idExpansion": 6780},
            {"idProduct": 4, "name": "Maelström", "idExpansion": 2},
            {"idProduct": 5, "name": "Zap&#33;", "idExpansion": 2},
            {"idProduct": 6, "name": "Not A Sorcery Card", "idExpansion": 2}
        ]})
    }

    /// Cards, Cardmarket products, set names and prices, as after a full sync.
    fn db_with_prices() -> Db {
        let mut db = db_with_cards();
        db.import_cardmarket(&cardmarket_products()).unwrap();
        db.import_cm_expansions(&json!({"products": [
            {"idProduct": 10, "name": "Beta Booster", "idExpansion": 2},
            {"idProduct": 11, "name": "Alpha: \"\"Air\"\" Deck", "idExpansion": 1},
            {"idProduct": 12, "name": "Alpha Booster Box", "idExpansion": 1}
        ]}))
        .unwrap();
        let (n, date) = db
            .import_cm_prices(&json!({"createdAt": "2026-12-11T02:42:41+0100", "priceGuides": [
                {"idProduct": 1, "trend": null, "avg30": null, "low": 0.5, "trend-foil": 0, "low-foil": 105},
                {"idProduct": 3, "trend": 0.16, "avg30": 0.2, "low": 0.02, "trend-foil": 17.93},
                {"idProduct": 4, "trend": 2.5},
                {"idProduct": 5, "trend": 0, "avg30": 0, "low": 0.3},
                {"idProduct": 6, "trend": 9.0},
                {"idProduct": 99, "trend": 0}
            ]}))
            .unwrap();
        assert_eq!((n, date.as_str()), (5, "2026-12-11"));
        db
    }

    #[test]
    fn cheapest_price_per_card() {
        let db = db_with_prices();
        let p = db.prices().unwrap();
        let blink = &p["blink"];
        assert_eq!(blink.normal, Some((0.16, "Beta".to_string())));
        assert_eq!(blink.foil, Some((17.93, "Beta".to_string())));
        assert_eq!(p["zap!"].normal, Some((0.3, "Beta".to_string())));
        // On Cardmarket, but no price.
        assert_eq!(p["skeleton"], CardPrice::default());
        assert!(!p.contains_key("wyvern"));
    }

    #[test]
    fn get_card_shows_price() {
        let mut db = db_with_prices();
        let out = run(&mut db, "get_card", json!({"name": "blink"}));
        assert!(out.contains("Price: 0.16 EUR (Beta), foil 17.93 EUR (Beta)"), "{out}");
        let out = run(&mut db, "get_card", json!({"name": "Wyvern"}));
        assert!(out.contains("Price: not sold on Cardmarket"), "{out}");
        // No price line at all before prices were synced.
        let mut plain = db_with_cards();
        assert!(!run(&mut plain, "get_card", json!({"name": "blink"})).contains("Price"));
    }

    #[test]
    fn collection_and_list_value() {
        let mut db = db_with_prices();
        run(&mut db, "collection_add", json!({"cards": "3 Blink\n2 Maelström\n1 Skeleton"}));
        let out = run(&mut db, "collection_value", json!({}));
        assert!(out.starts_with("Value of owned: 5.48 EUR for 6 copies. Prices: Cardmarket trend in EUR from 2026-12-11"), "{out}");
        assert!(out.contains("\n2 Maelström: 2.50 EUR each (Beta), 5.00 EUR\n3 Blink: 0.16 EUR each (Beta), 0.48 EUR\n"), "{out}");
        assert!(out.contains("No price (not on Cardmarket or no sales): Skeleton"), "{out}");
        assert!(!out.contains("Over a week old"), "{out}");

        let out = run(&mut db, "collection_value", json!({"min_price": 1}));
        assert!(out.contains("Worth at least 1.00 EUR each: 1 card, 2 copies, 5.00 EUR."), "{out}");
        assert!(!out.contains("Blink:"), "{out}");

        run(&mut db, "list_import", json!({"name": "d", "text": "# Spellbook\n3 Blink\n# Collection\n1 Blink\n1 Zap!"}));
        let out = run(&mut db, "list_value", json!({"name": "d"}));
        assert!(out.starts_with("Value of list 'd': 0.94 EUR for 5 copies."), "{out}");

        db.conn.execute("UPDATE meta SET value = '0' WHERE key = 'prices_fetched'", []).unwrap();
        assert!(run(&mut db, "list_value", json!({"name": "d"})).contains("Over a week old; run sync_prices"));
    }

    #[test]
    fn delta_and_export_show_cost() {
        let mut db = db_with_prices();
        run(&mut db, "list_import", json!({"name": "w", "text": "4 Blink\n2 Maelström\n1 Wyvern", "kind": "want"}));
        let out = run(&mut db, "deck_delta", json!({"name": "w"}));
        assert!(out.contains("\nCost: 5.64 EUR for the priced cards."), "{out}");
        assert!(out.contains("Most expensive:\n2 Maelström: 2.50 EUR each (Beta), 5.00 EUR\n4 Blink:"), "{out}");
        assert!(out.contains("No price (not on Cardmarket or no sales): Wyvern"), "{out}");
        let out = run(&mut db, "cardmarket_wants", json!({"name": "w"}));
        assert!(out.contains("Cost: 5.64 EUR") && !out.contains("Most expensive"), "{out}");
    }

    #[test]
    fn value_tools_need_prices() {
        let mut db = db_with_cards();
        run(&mut db, "collection_add", json!({"cards": "1 Blink"}));
        let err = call(&mut db, "collection_value", &json!({})).unwrap_err();
        assert!(err.to_string().contains("run sync_prices"), "{err}");
        run(&mut db, "list_import", json!({"name": "w", "text": "1 Blink"}));
        assert!(!run(&mut db, "deck_delta", json!({"name": "w"})).contains("Cost:"));
    }

    #[test]
    fn cardmarket_names_import() {
        let mut db = db_with_cards();
        assert_eq!(db.import_cardmarket(&cardmarket_products()).unwrap(), (4, 6));
        assert_eq!(db.cardmarket_name("skeleton").unwrap().as_deref(), Some("Skeleton Token"));
        assert_eq!(db.cardmarket_name("Zap!").unwrap().as_deref(), Some("Zap!"));
        assert_eq!(db.cardmarket_name("Wyvern").unwrap(), None);
    }

    #[test]
    fn cardmarket_wants_export() {
        let mut db = db_with_cards();
        db.import_cardmarket(&cardmarket_products()).unwrap();
        run(&mut db, "list_import", json!({"name": "w", "text": "4 Blink\n2 Skeleton\n1 Wyvern\n3 Zap!", "kind": "want"}));
        run(&mut db, "collection_add", json!({"cards": "1 Blink\n3 Zap!"}));

        let out = run(&mut db, "cardmarket_wants", json!({"name": "w"}));
        assert!(out.contains("5 copies in 2 lines"), "{out}");
        assert!(out.contains("List 1 of 1:\n3 Blink\n2 Skeleton Token\n"), "{out}");
        assert!(out.contains("Not sold on Cardmarket (left out):\n1 Wyvern"), "{out}");
        assert!(!out.contains("Zap!\n"), "{out}");

        let out = run(&mut db, "cardmarket_wants", json!({"name": "w", "missing_only": false}));
        assert!(out.contains("List 1 of 1:\n4 Blink\n2 Skeleton Token\n3 Zap!"), "{out}");
    }

    #[test]
    fn cardmarket_wants_splits_at_150_lines() {
        let mut db = Db::memory().unwrap();
        let text: String = (0..160).map(|i| format!("1 Card {i}\n")).collect();
        run(&mut db, "list_import", json!({"name": "big", "text": text, "kind": "want"}));
        let out = run(&mut db, "cardmarket_wants", json!({"name": "big"}));
        assert!(out.contains("Cardmarket names are not synced"), "{out}");
        assert!(out.contains("List 1 of 2:\n1 Card 0\n") && out.contains("1 Card 149\n\nList 2 of 2:\n1 Card 150\n"), "{out}");
    }

    #[test]
    fn two_connections_write_the_same_file() {
        // The MCP server and the entry app each hold a connection to one database file.
        let dir = std::env::temp_dir().join(format!("sorcery-mcp-wal-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("shared.db");
        let mut server = Db::open(&path).unwrap();
        let entry = Db::open(&path).unwrap();
        let mode: String = entry.conn.query_row("PRAGMA journal_mode", [], |r| r.get(0)).unwrap();
        assert_eq!(mode, "wal");

        // The entry app holds the write lock for a moment; the server's tool call waits for it.
        let writer = std::thread::spawn(move || {
            entry.conn.execute_batch("BEGIN IMMEDIATE").unwrap();
            entry.holdings_add("Blink", "owned", 1).unwrap();
            std::thread::sleep(std::time::Duration::from_millis(300));
            entry.conn.execute_batch("COMMIT").unwrap();
            entry
        });
        std::thread::sleep(std::time::Duration::from_millis(50));
        run(&mut server, "collection_add", json!({"cards": "2 Blink"}));
        let entry = writer.join().unwrap();
        assert_eq!(entry.holding("Blink", "owned").unwrap(), 3);
        drop((server, entry));
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn changes_write_a_copy_for_the_phone() {
        let dir = std::env::temp_dir().join(format!("sorcery-mcp-export-{}", std::process::id()));
        let copy = dir.join("phone").join("sorcery-collection.db");
        let mut db = db_with_cards();
        db.export_path = Some(copy.clone());
        // Reading doesn't write a copy; changing does.
        run(&mut db, "lists", json!({}));
        assert!(!copy.exists());
        run(&mut db, "collection_add", json!({"cards": "2 Blink"}));
        let phone = Db::open(&copy).unwrap();
        assert_eq!(phone.holding("Blink", "owned").unwrap(), 2);
        assert_eq!(phone.card_count().unwrap(), 8);
        drop(phone);
        run(&mut db, "collection_add", json!({"cards": "1 Blink"}));
        assert_eq!(Db::open(&copy).unwrap().holding("Blink", "owned").unwrap(), 3);
        assert!(!copy.with_extension("db.tmp").exists());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn imports_lists_sent_from_the_phone() {
        let dir = std::env::temp_dir().join(format!("sorcery-mcp-inbox-{}", std::process::id()));
        let inbox = dir.join("Inbox");
        std::fs::create_dir_all(&inbox).unwrap();
        let mut db = db_with_cards();
        db.export_path = Some(dir.join("sorcery-collection.db"));
        assert!(run(&mut db, "import_phone_scans", json!({})).starts_with("No scans from the phone"));

        std::fs::write(inbox.join("scan-1.txt"), "// Sorcery Check\n// layer: ordered\n2 Blink\n1 Wyvren Hatchling\n").unwrap();
        std::fs::write(inbox.join("scan-2.txt"), "1 Blink\n").unwrap();
        std::fs::write(inbox.join("notes.md"), "not a scan").unwrap();
        let out = run(&mut db, "import_phone_scans", json!({}));
        assert!(out.starts_with("Imported 2 list(s)"), "{out}");
        assert!(out.contains("scan-1.txt → ordered:\n+2 Blink (now 2)"), "{out}");
        assert!(out.contains("Wyvren Hatchling"), "{out}");
        // Without a layer line: owned.
        assert_eq!(db.holding("Blink", "owned").unwrap(), 1);
        assert!(!inbox.join("scan-1.txt").exists() && !inbox.join("scan-2.txt").exists());
        assert!(inbox.join("notes.md").exists());
        // The copy for the phone is rewritten.
        assert_eq!(Db::open(&dir.join("sorcery-collection.db")).unwrap().holding("Blink", "ordered").unwrap(), 2);

        // 'layer' overrides; a file name used again with other cards is a new list.
        std::fs::write(inbox.join("scan-1.txt"), "// layer: ordered\n1 Zap!\n").unwrap();
        run(&mut db, "import_phone_scans", json!({"layer": "promised"}));
        assert_eq!(db.holding("Zap!", "promised").unwrap(), 1);
        assert!(!inbox.join("scan-1.txt").exists());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_second_program_finds_the_inbox_empty() {
        let dir = std::env::temp_dir().join(format!("sorcery-mcp-inbox2-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("Inbox")).unwrap();
        let path = dir.join("sorcery.db");
        let mut a = Db::open(&path).unwrap();
        a.import_cards(&json!([{"name": "Blink", "engine": {"type": "Magic", "rarity": "Ordinary"}}])).unwrap();
        a.export_path = Some(dir.join("sorcery-collection.db"));
        let mut b = Db::open(&path).unwrap();
        b.export_path = a.export_path.clone();
        assert!(import_inbox(&mut a, None).unwrap().is_none());

        std::fs::write(dir.join("Inbox/phone-1.txt"), "// layer: owned\n3 Blink\n").unwrap();
        let (n, out) = import_inbox(&mut a, None).unwrap().unwrap();
        assert_eq!(n, 1);
        assert!(out.contains("+3 Blink (now 3)"), "{out}");
        assert!(import_inbox(&mut b, None).unwrap().is_none());
        assert_eq!(b.holding("Blink", "owned").unwrap(), 3);
        assert!(!dir.join("Inbox/phone-1.txt").exists());
        // The phone stops counting the file once its copy lists it.
        let listed: i64 = b.conn.query_row("SELECT count(*) FROM inbox_imports WHERE file = 'phone-1.txt'", [], |r| r.get(0)).unwrap();
        assert_eq!(listed, 1);

        // The other program read the Inbox just before the delete: the file is still there for
        // it, but recorded, so it only deletes it.
        std::fs::write(dir.join("Inbox/phone-1.txt"), "// layer: owned\n3 Blink\n").unwrap();
        assert!(import_inbox(&mut b, None).unwrap().is_none());
        assert_eq!(b.holding("Blink", "owned").unwrap(), 3);
        assert!(!dir.join("Inbox/phone-1.txt").exists());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn card_names_starting_with_a_number() {
        let mut db = db_with_cards();
        let out = run(&mut db, "collection_add", json!({"cards": "13 Treasures of Britain\n2 13 Treasures of Britain"}));
        assert!(out.contains("+3 13 Treasures of Britain (now 3)"), "{out}");
    }

    #[test]
    fn copy_limits_for_avatars_and_tokens() {
        let mut db = db_with_cards();
        assert!(run(&mut db, "get_card", json!({"name": "Frost Mage"})).contains("Copy limit: 1"));
        assert!(run(&mut db, "get_card", json!({"name": "Archimago"})).contains("Copy limit: 1"));
        assert!(run(&mut db, "get_card", json!({"name": "Skeleton"})).contains("Copy limit: none"));
        let out = run(&mut db, "list_import", json!({"name": "d", "text": "# Avatar\n2 Frost Mage\n1 Archimago"}));
        assert!(out.contains("Frost Mage: 2 copies, Avatar limit is 1"), "{out}");
        assert!(out.contains("2 Avatars (2 Frost Mage, 1 Archimago); a deck has exactly one"), "{out}");
    }

    #[test]
    fn empty_card_table_accepts_names_as_typed() {
        let db = Db::memory().unwrap();
        assert_eq!(db.resolve(" Anything Goes ").unwrap(), ("Anything Goes".into(), true, vec![]));
    }

    #[test]
    fn holdings_add_remove_set() {
        let db = Db::memory().unwrap();
        assert_eq!(db.holdings_add("Blink", "owned", 2).unwrap(), 2);
        assert_eq!(db.holdings_add("blink", "OWNED", 1).unwrap(), 3);
        assert_eq!(db.holdings_remove("Blink", "owned", 5).unwrap(), 3);
        assert_eq!(db.holding("Blink", "owned").unwrap(), 0);
        assert!(db.holdings_list(None, None).unwrap().is_empty());
        db.holdings_set("Blink", "proxy", 4).unwrap();
        db.holdings_set("Blink", "proxy", 0).unwrap();
        assert!(db.holdings_list(None, None).unwrap().is_empty());
    }

    #[test]
    fn list_remove_spans_sections() {
        let db = Db::memory().unwrap();
        let id = db.list_upsert("d", "deck", None).unwrap();
        db.list_add(id, "spellbook", "Blink", 3).unwrap();
        db.list_add(id, "collection", "Blink", 1).unwrap();
        assert_eq!(db.list_remove(id, None, "Blink", 4).unwrap(), 4);
        assert!(db.list_cards(id).unwrap().is_empty());
    }

    #[test]
    fn collection_tools_report_unknown_names_and_store_nothing_for_them() {
        let mut db = db_with_cards();
        let out = run(&mut db, "collection_add", json!({"cards": "3 blink\n1 Wyvrn Hatchling"}));
        assert!(out.contains("+3 Blink (now 3)"), "{out}");
        assert!(out.contains("Wyvrn Hatchling"), "{out}");
        assert_eq!(db.holdings_list(None, None).unwrap().len(), 1);

        run(&mut db, "collection_add", json!({"cards": "2 Zap!", "layer": "Ordered"}));
        let out = run(&mut db, "collection_move", json!({"from": "ordered", "to": "owned"}));
        assert!(out.contains("2 Zap!"), "{out}");
        assert_eq!(db.holding("Zap!", "owned").unwrap(), 2);
        assert_eq!(db.holding("Zap!", "ordered").unwrap(), 0);

        let out = run(&mut db, "collection_move", json!({"from": "owned", "to": "lent", "cards": "5 Blink"}));
        assert!(out.contains("asked for 5, owned had 3"), "{out}");
        assert_eq!(db.holding("Blink", "lent").unwrap(), 3);

        let out = run(&mut db, "get_card", json!({"name": "zap"}));
        assert!(out.contains("Copy limit: 3") && out.contains("Holdings: owned 2"), "{out}");

        assert!(call(&mut db, "collection_set", &json!({"name": "Nope", "qty": 1, "layer": "owned"})).is_err());
    }

    #[test]
    fn failed_tool_rolls_back() {
        let mut db = Db::memory().unwrap();
        // collection_set fails on negative qty after nothing was written; check the transaction is closed.
        assert!(call(&mut db, "collection_set", &json!({"name": "Blink", "qty": -1, "layer": "owned"})).is_err());
        run(&mut db, "collection_add", json!({"cards": "1 Blink"}));
        assert_eq!(db.holding("Blink", "owned").unwrap(), 1);
    }

    #[test]
    fn list_import_warns_about_copy_limits_and_round_trips() {
        let mut db = db_with_cards();
        let text = "# Avatar\n1 Archimago\n# Spellbook\n2 Wyvern\n3 Zap!\n# Collection\n1 Zap!\n";
        let out = run(&mut db, "list_import", json!({"name": "Test", "text": text}));
        assert!(out.contains("Created list 'Test' (deck): 7 cards"), "{out}");
        assert!(out.contains("Zap!: 4 copies, Exceptional limit is 3"), "{out}");
        assert!(!out.contains("Wyvern:"), "{out}");

        let shown = run(&mut db, "list_show", json!({"name": "test"}));
        assert!(shown.contains("# Spellbook\n2 Wyvern\n3 Zap!"), "{shown}");
        run(&mut db, "list_import", json!({"name": "Copy", "text": shown}));
        let id = db.list_id("Copy").unwrap().unwrap();
        assert_eq!(db.list_cards(id).unwrap(), db.list_cards(db.list_id("Test").unwrap().unwrap()).unwrap());

        // want lists are not checked
        let out = run(&mut db, "list_import", json!({"name": "W", "text": "5 Zap!", "kind": "want"}));
        assert!(!out.contains("limit"), "{out}");
    }

    #[test]
    fn delta_matches_hand_computed_fixture() {
        let mut db = Db::memory().unwrap();
        run(&mut db, "list_import", json!({"name": "want", "text": fixture("want.txt"), "kind": "want"}));
        run(&mut db, "collection_add", json!({"cards": fixture("promised.txt"), "layer": "promised"}));
        let id = db.list_id("want").unwrap().unwrap();
        let rows = compute_delta(&db, id, &all_layers(&db).unwrap(), &[]).unwrap();
        let got: Vec<(i64, String)> = rows.iter().filter(|r| r.missing > 0).map(|r| (r.missing, r.name.clone())).collect();
        let expected: Vec<(i64, String)> = parse_list(&fixture("expected-delta.txt")).into_iter().map(|e| (e.qty, e.name)).collect();
        assert_eq!(got, expected);
    }

    #[test]
    fn delta_uses_layers_and_minus_lists() {
        let mut db = Db::memory().unwrap();
        run(&mut db, "list_import", json!({"name": "deck", "text": "# Spellbook\n3 Blink\n# Collection\n1 Blink\n2 Zap!"}));
        run(&mut db, "list_import", json!({"name": "other", "text": "1 Blink", "kind": "upgrade"}));
        run(&mut db, "collection_add", json!({"cards": "1 Blink"}));
        run(&mut db, "collection_add", json!({"cards": "1 Blink\n2 Zap!", "layer": "promised"}));

        let out = run(&mut db, "deck_delta", json!({"name": "deck", "layers": ["owned"], "minus_lists": "other"}));
        assert!(out.contains("Missing:\n2 Blink\n2 Zap!\n"), "{out}");
        assert!(out.contains("Blink: need 4; owned 1, list other 1; missing 2"), "{out}");

        let out = run(&mut db, "deck_delta", json!({"name": "deck"}));
        assert!(out.contains("Missing:\n2 Blink\n"), "{out}");
        assert!(out.contains("Zap!: need 2; promised 2; complete"), "{out}");
    }
}
