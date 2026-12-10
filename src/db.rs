use anyhow::{bail, Context, Result};
use rusqlite::functions::FunctionFlags;
use rusqlite::{params, Connection, OptionalExtension};
use serde_json::Value;
use std::collections::BTreeMap;
use std::path::Path;

use crate::text::{distance, normalize};

pub struct Db {
    pub conn: Connection,
}

#[derive(Debug, Clone)]
pub struct Card {
    pub name: String,
    pub card_type: String,
    pub rarity: String,
    pub cost: Option<i64>,
    pub attack: Option<i64>,
    pub defense: Option<i64>,
    pub earth: i64,
    pub fire: i64,
    pub water: i64,
    pub air: i64,
    pub keywords: String,
    pub rules: String,
    pub sets: String,
}

impl Card {
    pub fn threshold(&self) -> String {
        let mut s = String::new();
        for (n, c) in [(self.air, 'A'), (self.earth, 'E'), (self.fire, 'F'), (self.water, 'W')] {
            for _ in 0..n {
                s.push(c);
            }
        }
        if s.is_empty() { "-".into() } else { s }
    }

    pub fn describe(&self) -> String {
        let mut out = format!("{} — {} {}", self.name, self.rarity, self.card_type);
        if let Some(c) = self.cost {
            out.push_str(&format!(" | cost {c}"));
        }
        out.push_str(&format!(" | threshold {}", self.threshold()));
        if self.attack.is_some() || self.defense.is_some() {
            let f = |v: Option<i64>| v.map(|x| x.to_string()).unwrap_or_default();
            out.push_str(&format!(" | {}/{}", f(self.attack), f(self.defense)));
        }
        if !self.keywords.is_empty() {
            out.push_str(&format!(" | {}", self.keywords));
        }
        if !self.sets.is_empty() {
            out.push_str(&format!(" | sets: {}", self.sets));
        }
        if !self.rules.is_empty() {
            out.push_str(&format!("\n  {}", self.rules.replace('\n', " ")));
        }
        out
    }
}

/// Cardmarket's product names contain HTML entities such as `&#39;` and `&amp;`.
fn unescape_html(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(i) = rest.find('&') {
        out.push_str(&rest[..i]);
        rest = &rest[i..];
        let Some(end) = rest.find(';').filter(|e| *e <= 8) else {
            out.push('&');
            rest = &rest[1..];
            continue;
        };
        let entity = &rest[1..end];
        let decoded = match entity {
            "amp" => Some('&'),
            "quot" => Some('"'),
            "apos" => Some('\''),
            "lt" => Some('<'),
            "gt" => Some('>'),
            e => e.strip_prefix('#').and_then(|n| n.parse::<u32>().ok()).and_then(char::from_u32),
        };
        match decoded {
            Some(c) => {
                out.push(c);
                rest = &rest[end + 1..];
            }
            None => {
                out.push('&');
                rest = &rest[1..];
            }
        }
    }
    out.push_str(rest);
    out
}

/// Copies allowed in a constructed deck. A deck has one Avatar, whatever the API says its rarity is
/// (most Avatars have none, Frost Mage and Lavamancer are Elite). Cards without rarity (tokens) have no limit.
pub fn copy_limit(card_type: &str, rarity: &str) -> Option<i64> {
    if card_type.eq_ignore_ascii_case("avatar") {
        return Some(1);
    }
    match rarity.to_lowercase().as_str() {
        "ordinary" => Some(4),
        "exceptional" => Some(3),
        "elite" => Some(2),
        "unique" => Some(1),
        _ => None,
    }
}

impl Db {
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).ok();
        }
        let conn = Connection::open(path).with_context(|| format!("opening {}", path.display()))?;
        let db = Db { conn };
        db.migrate()?;
        Ok(db)
    }

    #[cfg(test)]
    pub fn memory() -> Result<Self> {
        let db = Db { conn: Connection::open_in_memory()? };
        db.migrate()?;
        Ok(db)
    }

    fn migrate(&self) -> Result<()> {
        // norm(text) = text::normalize, so searches can ignore case, accents and punctuation.
        self.conn.create_scalar_function(
            "norm",
            1,
            FunctionFlags::SQLITE_UTF8 | FunctionFlags::SQLITE_DETERMINISTIC,
            |ctx| Ok(ctx.get::<Option<String>>(0)?.map(|s| normalize(&s))),
        )?;
        self.conn.execute_batch(
            r#"
            PRAGMA foreign_keys = ON;
            CREATE TABLE IF NOT EXISTS cards (
                name TEXT PRIMARY KEY COLLATE NOCASE,
                type TEXT, rarity TEXT, cost INTEGER, attack INTEGER, defense INTEGER,
                earth INTEGER DEFAULT 0, fire INTEGER DEFAULT 0, water INTEGER DEFAULT 0, air INTEGER DEFAULT 0,
                keywords TEXT, rules TEXT, sets TEXT
            );
            CREATE TABLE IF NOT EXISTS holdings (
                card TEXT NOT NULL COLLATE NOCASE,
                layer TEXT NOT NULL COLLATE NOCASE,
                qty INTEGER NOT NULL CHECK (qty > 0),
                PRIMARY KEY (card, layer)
            );
            CREATE TABLE IF NOT EXISTS lists (
                id INTEGER PRIMARY KEY,
                name TEXT NOT NULL UNIQUE COLLATE NOCASE,
                kind TEXT NOT NULL DEFAULT 'deck',
                note TEXT
            );
            CREATE TABLE IF NOT EXISTS list_cards (
                list_id INTEGER NOT NULL REFERENCES lists(id) ON DELETE CASCADE,
                section TEXT NOT NULL,
                card TEXT NOT NULL COLLATE NOCASE,
                qty INTEGER NOT NULL CHECK (qty > 0),
                pos INTEGER NOT NULL,
                PRIMARY KEY (list_id, section, card)
            );
            -- Cardmarket's product name per card, e.g. 'Frog Token' for Frog. Cards missing here
            -- are not sold on Cardmarket (e.g. the Frost Mage Vs. Lavamancer precon cards).
            CREATE TABLE IF NOT EXISTS cardmarket (
                card TEXT PRIMARY KEY COLLATE NOCASE,
                name TEXT NOT NULL
            );
            "#,
        )?;
        Ok(())
    }

    // ---------- card database ----------

    /// Replaces the Cardmarket names from Cardmarket's product list for Sorcery
    /// (`{"products": [{"idProduct", "name", ...}]}`). Products are matched to cards by normalized
    /// name, with a trailing " Token" ignored. Returns (cards matched, products read).
    pub fn import_cardmarket(&mut self, json: &Value) -> Result<(usize, usize)> {
        let mut products: Vec<(i64, String)> = json
            .get("products")
            .and_then(|v| v.as_array())
            .context("Cardmarket data has no 'products' array")?
            .iter()
            .filter_map(|p| {
                let name = unescape_html(p.get("name")?.as_str()?);
                Some((p.get("idProduct").and_then(|v| v.as_i64()).unwrap_or(i64::MAX), name))
            })
            .collect();
        // The oldest product wins when a card has several (e.g. a promo with its own product).
        products.sort();
        let cards: BTreeMap<String, String> = {
            let mut stmt = self.conn.prepare("SELECT name FROM cards")?;
            let names = stmt.query_map([], |r| r.get::<_, String>(0))?;
            names.map(|n| n.map(|n| (normalize(&n), n))).collect::<rusqlite::Result<_>>()?
        };
        let tx = self.conn.transaction()?;
        tx.execute("DELETE FROM cardmarket", [])?;
        let mut matched = 0;
        {
            let mut stmt = tx.prepare("INSERT OR IGNORE INTO cardmarket (card, name) VALUES (?1, ?2)")?;
            for (_, cm_name) in &products {
                let key = normalize(cm_name);
                let card = cards.get(&key).or_else(|| key.strip_suffix("token").and_then(|k| cards.get(k)));
                if let Some(card) = card {
                    matched += stmt.execute(params![card, cm_name])?;
                }
            }
        }
        tx.commit()?;
        Ok((matched, products.len()))
    }

    pub fn cardmarket_count(&self) -> Result<i64> {
        Ok(self.conn.query_row("SELECT COUNT(*) FROM cardmarket", [], |r| r.get(0))?)
    }

    pub fn cardmarket_name(&self, card: &str) -> Result<Option<String>> {
        Ok(self
            .conn
            .query_row("SELECT name FROM cardmarket WHERE card = ?1", [card], |r| r.get(0))
            .optional()?)
    }

    pub fn card_count(&self) -> Result<i64> {
        Ok(self.conn.query_row("SELECT COUNT(*) FROM cards", [], |r| r.get(0))?)
    }

    /// Imports the official card JSON (array of cards). Tolerant of shape differences.
    pub fn import_cards(&mut self, json: &Value) -> Result<usize> {
        let arr = json
            .as_array()
            .or_else(|| json.get("cards").and_then(|v| v.as_array()))
            .context("card data is not a JSON array")?;
        let tx = self.conn.transaction()?;
        let mut n = 0;
        {
            let mut stmt = tx.prepare(
                "INSERT INTO cards (name,type,rarity,cost,attack,defense,earth,fire,water,air,keywords,rules,sets)
                 VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13)
                 ON CONFLICT(name) DO UPDATE SET type=excluded.type, rarity=excluded.rarity, cost=excluded.cost,
                   attack=excluded.attack, defense=excluded.defense, earth=excluded.earth, fire=excluded.fire,
                   water=excluded.water, air=excluded.air, keywords=excluded.keywords, rules=excluded.rules,
                   sets=excluded.sets",
            )?;
            for c in arr {
                let Some(name) = c.get("name").and_then(|v| v.as_str()) else { continue };
                let e = c.get("engine").or_else(|| c.get("guardian")).unwrap_or(c);
                let s = |k: &str| e.get(k).and_then(|v| v.as_str()).unwrap_or("").to_string();
                let i = |k: &str| e.get(k).and_then(|v| v.as_i64());
                let t = |k: &str| e.get(k).and_then(|v| v.as_i64()).unwrap_or(0);
                let keywords = e
                    .get("keywords")
                    .and_then(|v| v.as_array())
                    .map(|a| a.iter().filter_map(|x| x.as_str()).collect::<Vec<_>>().join(", "))
                    .unwrap_or_default();
                let mut sets: Vec<String> = c
                    .get("printings")
                    .or_else(|| c.get("sets"))
                    .and_then(|v| v.as_array())
                    .map(|a| {
                        a.iter()
                            .filter_map(|p| {
                                p.get("set")
                                    .and_then(|s| s.get("name"))
                                    .or_else(|| p.get("name"))
                                    .and_then(|x| x.as_str())
                                    .map(String::from)
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                sets.sort();
                sets.dedup();
                let card_type = if s("type").is_empty() { s("category") } else { s("type") };
                stmt.execute(params![
                    name,
                    card_type,
                    s("rarity"),
                    i("cost"),
                    i("attack"),
                    i("defense"),
                    t("earth"),
                    t("fire"),
                    t("water"),
                    t("air"),
                    keywords,
                    s("rules"),
                    sets.join(", "),
                ])?;
                n += 1;
            }
        }
        tx.commit()?;
        Ok(n)
    }

    fn row_to_card(r: &rusqlite::Row) -> rusqlite::Result<Card> {
        Ok(Card {
            name: r.get(0)?,
            card_type: r.get::<_, Option<String>>(1)?.unwrap_or_default(),
            rarity: r.get::<_, Option<String>>(2)?.unwrap_or_default(),
            cost: r.get(3)?,
            attack: r.get(4)?,
            defense: r.get(5)?,
            earth: r.get(6)?,
            fire: r.get(7)?,
            water: r.get(8)?,
            air: r.get(9)?,
            keywords: r.get::<_, Option<String>>(10)?.unwrap_or_default(),
            rules: r.get::<_, Option<String>>(11)?.unwrap_or_default(),
            sets: r.get::<_, Option<String>>(12)?.unwrap_or_default(),
        })
    }

    const CARD_COLS: &'static str =
        "name,type,rarity,cost,attack,defense,earth,fire,water,air,keywords,rules,sets";

    pub fn get_card(&self, name: &str) -> Result<Option<Card>> {
        let sql = format!("SELECT {} FROM cards WHERE name = ?1", Self::CARD_COLS);
        Ok(self.conn.query_row(&sql, [name.trim()], Self::row_to_card).optional()?)
    }

    pub fn search_cards(
        &self,
        query: Option<&str>,
        card_type: Option<&str>,
        element: Option<&str>,
        rarity: Option<&str>,
        limit: i64,
    ) -> Result<Vec<Card>> {
        let mut sql = format!("SELECT {} FROM cards WHERE 1=1", Self::CARD_COLS);
        let mut args: Vec<String> = Vec::new();
        if let Some(q) = query.filter(|q| !q.trim().is_empty()) {
            // Compare normalized text so "maelstrom" finds "Maelström". The normalized query has only
            // letters and digits, so it can't contain LIKE wildcards.
            let nq = normalize(q);
            let col = |c: &str| if nq.is_empty() { c.to_string() } else { format!("norm({c})") };
            args.push(format!("%{}%", if nq.is_empty() { q.trim() } else { nq.as_str() }));
            let i = args.len();
            sql.push_str(&format!(
                " AND ({} LIKE ?{i} OR {} LIKE ?{i} OR {} LIKE ?{i})",
                col("name"),
                col("rules"),
                col("keywords")
            ));
        }
        if let Some(t) = card_type.filter(|t| !t.is_empty()) {
            args.push(t.to_string());
            sql.push_str(&format!(" AND type = ?{} COLLATE NOCASE", args.len()));
        }
        if let Some(r) = rarity.filter(|r| !r.is_empty()) {
            args.push(r.to_string());
            sql.push_str(&format!(" AND rarity = ?{} COLLATE NOCASE", args.len()));
        }
        if let Some(e) = element {
            let col = match e.to_lowercase().as_str() {
                "earth" | "e" => "earth",
                "fire" | "f" => "fire",
                "water" | "w" => "water",
                "air" | "a" => "air",
                other => bail!("unknown element '{other}' (use air, earth, fire or water)"),
            };
            sql.push_str(&format!(" AND {col} > 0"));
        }
        sql.push_str(&format!(" ORDER BY name LIMIT {}", limit.clamp(1, 200)));
        let mut stmt = self.conn.prepare(&sql)?;
        let rows = stmt.query_map(rusqlite::params_from_iter(args.iter()), Self::row_to_card)?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    /// Maps a typed name to the canonical card name. Returns (name, known, suggestions).
    pub fn resolve(&self, typed: &str) -> Result<(String, bool, Vec<String>)> {
        let typed = typed.trim();
        if self.card_count()? == 0 {
            return Ok((typed.to_string(), true, vec![]));
        }
        if let Some(c) = self.get_card(typed)? {
            return Ok((c.name, true, vec![]));
        }
        // Ignore case, accents and punctuation: "maelstrom" finds "Maelström".
        let want = normalize(typed);
        if want.is_empty() {
            return Ok((typed.to_string(), false, vec![]));
        }
        let mut stmt = self.conn.prepare("SELECT name FROM cards")?;
        let names: Vec<(String, String)> = stmt
            .query_map([], |r| r.get::<_, String>(0))?
            .map(|n| n.map(|n| (normalize(&n), n)))
            .collect::<rusqlite::Result<_>>()?;
        if let Some((_, n)) = names.iter().find(|(norm, _)| *norm == want) {
            return Ok((n.clone(), true, vec![]));
        }
        // Not found: suggest close names (typos first, then prefix and substring matches). Never auto-accept.
        let limit = (want.len() / 5).clamp(1, 3);
        let first = normalize(typed.split_whitespace().next().unwrap_or(typed));
        let mut scored: Vec<(usize, &str)> = names
            .iter()
            .filter_map(|(norm, name)| {
                let d = distance(&want, norm, limit);
                let score = if d <= limit {
                    d
                } else if want.len() >= 3 && norm.starts_with(&want) {
                    limit + 1
                } else if want.len() >= 3 && norm.contains(&want) {
                    limit + 2
                } else if first.len() >= 4 && norm.contains(&first) {
                    limit + 3
                } else {
                    return None;
                };
                Some((score, name.as_str()))
            })
            .collect();
        scored.sort();
        let sugg = scored.into_iter().take(5).map(|(_, n)| n.to_string()).collect();
        Ok((typed.to_string(), false, sugg))
    }

    // ---------- holdings (collection layers) ----------

    pub fn holdings_add(&self, card: &str, layer: &str, qty: i64) -> Result<i64> {
        self.conn.execute(
            "INSERT INTO holdings (card, layer, qty) VALUES (?1, ?2, ?3)
             ON CONFLICT(card, layer) DO UPDATE SET qty = qty + excluded.qty",
            params![card, layer, qty],
        )?;
        self.holding(card, layer)
    }

    pub fn holding(&self, card: &str, layer: &str) -> Result<i64> {
        Ok(self
            .conn
            .query_row(
                "SELECT qty FROM holdings WHERE card = ?1 AND layer = ?2",
                params![card, layer],
                |r| r.get(0),
            )
            .optional()?
            .unwrap_or(0))
    }

    /// Removes up to `qty` copies; returns how many were actually removed.
    pub fn holdings_remove(&self, card: &str, layer: &str, qty: i64) -> Result<i64> {
        let have = self.holding(card, layer)?;
        let take = have.min(qty);
        if take == 0 {
            return Ok(0);
        }
        if have - take == 0 {
            self.conn.execute("DELETE FROM holdings WHERE card = ?1 AND layer = ?2", params![card, layer])?;
        } else {
            self.conn.execute(
                "UPDATE holdings SET qty = ?3 WHERE card = ?1 AND layer = ?2",
                params![card, layer, have - take],
            )?;
        }
        Ok(take)
    }

    pub fn holdings_set(&self, card: &str, layer: &str, qty: i64) -> Result<()> {
        if qty <= 0 {
            self.conn.execute("DELETE FROM holdings WHERE card = ?1 AND layer = ?2", params![card, layer])?;
        } else {
            self.conn.execute(
                "INSERT INTO holdings (card, layer, qty) VALUES (?1, ?2, ?3)
                 ON CONFLICT(card, layer) DO UPDATE SET qty = excluded.qty",
                params![card, layer, qty],
            )?;
        }
        Ok(())
    }

    /// All holdings, optionally filtered by layer or name substring. (card, layer, qty)
    pub fn holdings_list(&self, layer: Option<&str>, query: Option<&str>) -> Result<Vec<(String, String, i64)>> {
        let mut stmt = self.conn.prepare(
            "SELECT card, layer, qty FROM holdings
             WHERE (?1 IS NULL OR layer = ?1) AND (?2 IS NULL OR card LIKE '%' || ?2 || '%')
             ORDER BY layer, card",
        )?;
        let rows = stmt.query_map(params![layer, query], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    /// (layer, qty) for one card, ordered by layer.
    pub fn holdings_of(&self, card: &str) -> Result<Vec<(String, i64)>> {
        let mut stmt = self.conn.prepare("SELECT layer, qty FROM holdings WHERE card = ?1 ORDER BY layer")?;
        let rows = stmt.query_map([card], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    pub fn layer_summary(&self) -> Result<Vec<(String, i64, i64)>> {
        let mut stmt = self.conn.prepare(
            "SELECT layer, COUNT(*), SUM(qty) FROM holdings GROUP BY layer ORDER BY layer",
        )?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    /// card -> (layer -> qty), for the given layers (case-insensitive).
    pub fn holdings_by_card(&self, layers: &[String]) -> Result<BTreeMap<String, BTreeMap<String, i64>>> {
        let mut out: BTreeMap<String, BTreeMap<String, i64>> = BTreeMap::new();
        for (card, layer, qty) in self.holdings_list(None, None)? {
            if layers.iter().any(|l| l.eq_ignore_ascii_case(&layer)) {
                *out.entry(card.to_lowercase()).or_default().entry(layer).or_default() += qty;
            }
        }
        Ok(out)
    }

    // ---------- lists (decks, want, sell, ...) ----------

    pub fn list_id(&self, name: &str) -> Result<Option<i64>> {
        Ok(self
            .conn
            .query_row("SELECT id FROM lists WHERE name = ?1", [name.trim()], |r| r.get(0))
            .optional()?)
    }

    pub fn list_upsert(&self, name: &str, kind: &str, note: Option<&str>) -> Result<i64> {
        if let Some(id) = self.list_id(name)? {
            self.conn.execute("UPDATE lists SET kind = ?2 WHERE id = ?1", params![id, kind])?;
            if let Some(n) = note {
                self.conn.execute("UPDATE lists SET note = ?2 WHERE id = ?1", params![id, n])?;
            }
            return Ok(id);
        }
        self.conn.execute(
            "INSERT INTO lists (name, kind, note) VALUES (?1, ?2, ?3)",
            params![name.trim(), kind, note],
        )?;
        Ok(self.conn.last_insert_rowid())
    }

    pub fn list_clear(&self, id: i64) -> Result<()> {
        self.conn.execute("DELETE FROM list_cards WHERE list_id = ?1", [id])?;
        Ok(())
    }

    pub fn list_add(&self, id: i64, section: &str, card: &str, qty: i64) -> Result<()> {
        let pos: i64 = self.conn.query_row(
            "SELECT COALESCE(MAX(pos), 0) + 1 FROM list_cards WHERE list_id = ?1",
            [id],
            |r| r.get(0),
        )?;
        self.conn.execute(
            "INSERT INTO list_cards (list_id, section, card, qty, pos) VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(list_id, section, card) DO UPDATE SET qty = qty + excluded.qty",
            params![id, section, card, qty, pos],
        )?;
        Ok(())
    }

    pub fn list_remove(&self, id: i64, section: Option<&str>, card: &str, qty: i64) -> Result<i64> {
        let mut stmt = self.conn.prepare(
            "SELECT section, qty FROM list_cards WHERE list_id = ?1 AND card = ?2 AND (?3 IS NULL OR section = ?3)
             ORDER BY pos",
        )?;
        let rows: Vec<(String, i64)> = stmt
            .query_map(params![id, card, section], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?;
        let mut left = qty;
        let mut removed = 0;
        for (sec, have) in rows {
            if left == 0 {
                break;
            }
            let take = have.min(left);
            if have == take {
                self.conn.execute(
                    "DELETE FROM list_cards WHERE list_id = ?1 AND section = ?2 AND card = ?3",
                    params![id, sec, card],
                )?;
            } else {
                self.conn.execute(
                    "UPDATE list_cards SET qty = ?4 WHERE list_id = ?1 AND section = ?2 AND card = ?3",
                    params![id, sec, card, have - take],
                )?;
            }
            left -= take;
            removed += take;
        }
        Ok(removed)
    }

    /// (name, kind, note, total cards)
    pub fn lists(&self, kind: Option<&str>) -> Result<Vec<(String, String, Option<String>, i64)>> {
        let mut stmt = self.conn.prepare(
            "SELECT l.name, l.kind, l.note, COALESCE(SUM(c.qty), 0)
             FROM lists l LEFT JOIN list_cards c ON c.list_id = l.id
             WHERE (?1 IS NULL OR l.kind = ?1 COLLATE NOCASE)
             GROUP BY l.id ORDER BY l.kind, l.name",
        )?;
        let rows = stmt.query_map([kind], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    /// (section, card, qty) in insertion order, sections grouped in first-seen order.
    pub fn list_cards(&self, id: i64) -> Result<Vec<(String, String, i64)>> {
        let mut stmt = self.conn.prepare(
            "SELECT section, card, qty FROM list_cards WHERE list_id = ?1
             ORDER BY (SELECT MIN(pos) FROM list_cards x WHERE x.list_id = list_cards.list_id AND x.section = list_cards.section), pos",
        )?;
        let rows = stmt.query_map([id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    pub fn list_meta(&self, id: i64) -> Result<(String, String, Option<String>)> {
        Ok(self.conn.query_row("SELECT name, kind, note FROM lists WHERE id = ?1", [id], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })?)
    }

    pub fn list_delete(&self, id: i64) -> Result<()> {
        self.conn.execute("DELETE FROM lists WHERE id = ?1", [id])?;
        Ok(())
    }
}
