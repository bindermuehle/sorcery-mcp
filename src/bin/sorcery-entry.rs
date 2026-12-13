//! sorcery-entry: type card names fast and add them to a collection layer.
//! Uses the same database as the MCP server, so Claude sees every change at once.

use anyhow::Result;
use ratatui::crossterm::event::{self, Event, KeyCode, KeyEvent, KeyEventKind, KeyModifiers};
use ratatui::layout::{Constraint, Flex, Layout};
use ratatui::style::{Color, Modifier, Style, Stylize};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Clear, List, ListItem, ListState, Paragraph, Wrap};
use ratatui::{DefaultTerminal, Frame};
use sorcery_mcp::db::{copy_limit, default_path, CardPrice, Db};
use sorcery_mcp::parse::split_qty;
use sorcery_mcp::search::Index;
use sorcery_mcp::tools::{all_layers, compute_delta, import_inbox};
use std::collections::HashMap;
use std::time::{Duration, Instant};

const RESULTS: usize = 12;

const HELP: &[(&str, &str)] = &[
    ("app wiz, aw, pudge", "search: word starts, initials, parts, typos"),
    ("3 app wiz, app wiz x3", "set the quantity"),
    ("↑ ↓", "choose a card"),
    ("Enter", "add to the layer"),
    ("Ctrl+D", "remove from the layer"),
    ("Ctrl+Z", "undo the last add or remove"),
    ("Tab, Shift+Tab", "switch layer"),
    ("Esc", "clear the input; quit when empty"),
    ("★ 2", "a deck or list still needs 2 more"),
    ("Ctrl+C", "quit"),
];

/// One add or remove, kept for undo.
struct Action {
    card: String,
    layer: String,
    delta: i64,
    /// The add gave Ben his first copy of the card.
    was_new: bool,
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Tone {
    Add,
    Remove,
    Warn,
    Info,
}

struct LogLine {
    tone: Tone,
    text: String,
}

/// A list (deck, want list, ...) that contains a card.
struct Want {
    list: String,
    kind: String,
    need: i64,
    /// Copies still missing after all layers, as deck_delta computes it by default.
    missing: i64,
}

#[derive(Default)]
struct Session {
    copies: i64,
    new_cards: i64,
    value: f64,
}

struct App {
    db: Db,
    index: Index,
    prices: HashMap<String, CardPrice>,
    layers: Vec<String>,
    layer: usize,
    input: String,
    qty: i64,
    results: Vec<String>,
    selected: usize,
    log: Vec<LogLine>,
    undo: Vec<Action>,
    session: Session,
    /// Lowercase card name -> lists that contain it.
    wants: HashMap<String, Vec<Want>>,
    help: bool,
    quit: bool,
}

impl App {
    fn new(db: Db) -> Result<Self> {
        let index = Index::new(db.card_names()?);
        let prices = db.prices()?;
        let mut layers: Vec<String> = ["owned", "ordered", "promised"].map(String::from).to_vec();
        for (l, _, _) in db.layer_summary()? {
            let l = l.to_lowercase();
            if !layers.contains(&l) {
                layers.push(l);
            }
        }
        let mut app = App {
            db,
            index,
            prices,
            layers,
            layer: 0,
            input: String::new(),
            qty: 1,
            results: vec![],
            selected: 0,
            log: vec![],
            undo: vec![],
            session: Session::default(),
            wants: HashMap::new(),
            help: false,
            quit: false,
        };
        app.refresh_wants()?;
        Ok(app)
    }

    /// Recomputes which lists still miss which cards. Sell lists don't count as wanting a card.
    fn refresh_wants(&mut self) -> Result<()> {
        let layers = all_layers(&self.db)?;
        let mut wants: HashMap<String, Vec<Want>> = HashMap::new();
        for (name, kind, _, _) in self.db.lists(None)? {
            if kind.eq_ignore_ascii_case("sell") {
                continue;
            }
            let Some(id) = self.db.list_id(&name)? else { continue };
            for r in compute_delta(&self.db, id, &layers, &[])? {
                let want = Want { list: name.clone(), kind: kind.clone(), need: r.need, missing: r.missing };
                wants.entry(r.name.to_lowercase()).or_default().push(want);
            }
        }
        self.wants = wants;
        Ok(())
    }

    /// Most copies any single list still misses: what building the neediest list takes.
    fn missing(&self, card: &str) -> i64 {
        self.wants.get(&card.to_lowercase()).map_or(0, |w| w.iter().map(|w| w.missing).max().unwrap_or(0))
    }

    /// Rewrites the iPhone app's copy of the collection. A failure is logged, the change stays.
    fn export(&mut self) {
        if let Err(e) = self.db.export_snapshot() {
            self.push_log(Tone::Warn, format!("copy for the iPhone app not written: {e:#}"));
        }
    }

    /// Imports the lists the iPhone app sent, as the MCP server does every 20 seconds.
    fn import_phone_scans(&mut self) -> Result<()> {
        if let Some((n, out)) = import_inbox(&mut self.db, None)? {
            let cards: i64 = out.lines().filter_map(|l| l.strip_prefix('+')?.split(' ').next()?.parse::<i64>().ok()).sum();
            self.push_log(Tone::Info, format!("imported {cards} cards from the phone ({n} list(s))"));
            self.refresh_wants()?;
            self.export();
        }
        Ok(())
    }

    fn layer(&self) -> &str {
        &self.layers[self.layer]
    }

    fn selected_card(&self) -> Option<&str> {
        self.results.get(self.selected).map(String::as_str)
    }

    fn price(&self, card: &str) -> Option<f64> {
        self.prices.get(&card.to_lowercase()).and_then(|p| p.normal.as_ref().map(|(x, _)| *x))
    }

    fn push_log(&mut self, tone: Tone, text: String) {
        self.log.push(LogLine { tone, text });
    }

    fn update_results(&mut self) {
        let input = self.input.trim();
        let (mut qty, mut query) = split_qty(input);
        // A name can start with a number ("13 Treasures of Britain"): when the whole input is the
        // start of a name, it is the name, not a quantity.
        if query != input && self.index.search(input, 1).first().is_some_and(|(score, _)| *score <= 1) {
            (qty, query) = (1, input.to_string());
        }
        self.qty = qty.max(1);
        self.results = self.index.search(&query, RESULTS).into_iter().map(|(_, n)| n.to_string()).collect();
        self.selected = 0;
    }

    fn handle_key(&mut self, key: KeyEvent) -> Result<()> {
        if key.kind != KeyEventKind::Press {
            return Ok(());
        }
        if self.help {
            self.help = false;
            return Ok(());
        }
        let ctrl = key.modifiers.contains(KeyModifiers::CONTROL);
        match key.code {
            KeyCode::Char('c') if ctrl => self.quit = true,
            KeyCode::Char('z') if ctrl => {
                self.undo()?;
                self.export();
            }
            KeyCode::Char('d') if ctrl => self.apply(false)?,
            KeyCode::Enter => self.apply(true)?,
            KeyCode::Esc if self.input.is_empty() => self.quit = true,
            KeyCode::Esc => {
                self.input.clear();
                self.update_results();
                // Claude may have changed lists or holdings in the meantime.
                self.refresh_wants()?;
            }
            KeyCode::Up => self.selected = self.selected.saturating_sub(1),
            KeyCode::Down if self.selected + 1 < self.results.len() => self.selected += 1,
            KeyCode::Tab => self.layer = (self.layer + 1) % self.layers.len(),
            KeyCode::BackTab => self.layer = (self.layer + self.layers.len() - 1) % self.layers.len(),
            KeyCode::Backspace => {
                self.input.pop();
                self.update_results();
            }
            KeyCode::Char('?') if self.input.is_empty() => self.help = true,
            KeyCode::Char(c) if !ctrl => {
                self.input.push(c);
                self.update_results();
            }
            _ => {}
        }
        Ok(())
    }

    fn apply(&mut self, add: bool) -> Result<()> {
        let Some(card) = self.selected_card().map(String::from) else { return Ok(()) };
        let layer = self.layer().to_string();
        if add {
            self.add(&card, &layer, self.qty)?;
        } else {
            self.remove(&card, &layer, self.qty)?;
        }
        self.export();
        self.input.clear();
        self.update_results();
        Ok(())
    }

    /// Copies in `owned` above the deck copy limit, if any.
    fn over_playset(&self, card: &str, owned: i64) -> Result<Option<i64>> {
        let Some(c) = self.db.get_card(card)? else { return Ok(None) };
        Ok(copy_limit(&c.card_type, &c.rarity).filter(|l| owned > *l).map(|l| owned - l))
    }

    fn add(&mut self, card: &str, layer: &str, qty: i64) -> Result<()> {
        let was_new = self.db.holdings_of(card)?.is_empty();
        let key = card.to_lowercase();
        let wanted_by: Vec<String> = self
            .wants
            .get(&key)
            .map(|w| w.iter().filter(|w| w.missing > 0).map(|w| w.list.clone()).collect())
            .unwrap_or_default();
        let now = self.db.holdings_add(card, layer, qty)?;
        self.refresh_wants()?;
        self.undo.push(Action { card: card.into(), layer: layer.into(), delta: qty, was_new });
        self.session.copies += qty;
        self.session.new_cards += i64::from(was_new);
        self.session.value += self.price(card).unwrap_or(0.0) * qty as f64;
        let mut text = format!("+{qty} {card} → {layer} (now {now})");
        let mut tone = Tone::Add;
        if was_new {
            text.push_str("  NEW");
        }
        for list in &wanted_by {
            let left = self.wants.get(&key).and_then(|w| w.iter().find(|w| &w.list == list)).map_or(0, |w| w.missing);
            if left == 0 {
                text.push_str(&format!("  {list}: done"));
            } else {
                text.push_str(&format!("  {list}: {left} more"));
            }
        }
        if layer == "owned" {
            if let Some(over) = self.over_playset(card, now)? {
                text.push_str(&format!("  {over} over playset"));
                tone = Tone::Warn;
            }
        }
        self.push_log(tone, text);
        Ok(())
    }

    fn remove(&mut self, card: &str, layer: &str, qty: i64) -> Result<()> {
        let removed = self.db.holdings_remove(card, layer, qty)?;
        if removed == 0 {
            self.push_log(Tone::Warn, format!("{card}: none in {layer}"));
            return Ok(());
        }
        let now = self.db.holding(card, layer)?;
        self.refresh_wants()?;
        self.undo.push(Action { card: card.into(), layer: layer.into(), delta: -removed, was_new: false });
        self.session.copies -= removed;
        self.session.value -= self.price(card).unwrap_or(0.0) * removed as f64;
        self.push_log(Tone::Remove, format!("-{removed} {card} ← {layer} (now {now})"));
        Ok(())
    }

    fn undo(&mut self) -> Result<()> {
        let Some(a) = self.undo.pop() else {
            self.push_log(Tone::Info, "nothing to undo".into());
            return Ok(());
        };
        let price = self.price(&a.card).unwrap_or(0.0);
        if a.delta > 0 {
            // Claude may have changed the layer in between: undo only what is still there.
            let removed = self.db.holdings_remove(&a.card, &a.layer, a.delta)?;
            self.session.copies -= removed;
            self.session.new_cards -= i64::from(a.was_new);
            self.session.value -= price * removed as f64;
            self.push_log(Tone::Info, format!("undo: -{removed} {} ← {}", a.card, a.layer));
        } else {
            let qty = -a.delta;
            self.db.holdings_add(&a.card, &a.layer, qty)?;
            self.session.copies += qty;
            self.session.value += price * qty as f64;
            self.push_log(Tone::Info, format!("undo: +{qty} {} → {}", a.card, a.layer));
        }
        self.refresh_wants()?;
        Ok(())
    }

    fn summary(&self) -> String {
        let n = |x: i64, one: &str, many: &str| format!("{x} {}", if x == 1 { one } else { many });
        format!(
            "{}, {}, {:.2} EUR",
            n(self.session.copies, "copy", "copies"),
            n(self.session.new_cards, "new card", "new cards"),
            self.session.value
        )
    }

    // ---------- drawing ----------

    fn draw(&self, f: &mut Frame) {
        let [top, middle, log_area, footer] = Layout::vertical([
            Constraint::Length(3),
            Constraint::Min(8),
            Constraint::Length(9),
            Constraint::Length(1),
        ])
        .areas(f.area());

        let mut tabs = vec![Span::raw(" Layer: ")];
        for (i, l) in self.layers.iter().enumerate() {
            let style = if i == self.layer {
                Style::new().fg(Color::Black).bg(Color::Cyan).add_modifier(Modifier::BOLD)
            } else {
                Style::new().dim()
            };
            tabs.push(Span::styled(format!(" {l} "), style));
            tabs.push(Span::raw(" "));
        }
        let qty = if self.qty > 1 { format!(" × {} ", self.qty) } else { String::new() };
        let input_block = Block::bordered()
            .title(Line::from(tabs))
            .title_bottom(Line::from(qty).right_aligned().bold());
        let input = Paragraph::new(Line::from(vec![Span::raw("> ").dim(), Span::raw(self.input.as_str())]))
            .block(input_block);
        f.render_widget(input, top);
        f.set_cursor_position((top.x + 3 + self.input.chars().count() as u16, top.y + 1));

        let [list_area, card_area] =
            Layout::horizontal([Constraint::Percentage(40), Constraint::Percentage(60)]).areas(middle);
        let items: Vec<ListItem> = self
            .results
            .iter()
            .map(|n| {
                let have: i64 = self.db.holdings_of(n).map(|h| h.iter().map(|(_, q)| q).sum()).unwrap_or(0);
                let mut line = vec![Span::raw(n.as_str())];
                if have > 0 {
                    line.push(Span::raw(format!("  ({have})")).dim());
                }
                let missing = self.missing(n);
                if missing > 0 {
                    line.push(Span::raw(format!("  ★ {missing}")).fg(Color::Yellow));
                }
                ListItem::new(Line::from(line))
            })
            .collect();
        let title = if self.input.trim().is_empty() {
            " Type a card name ".to_string()
        } else if self.results.is_empty() {
            " No match ".to_string()
        } else {
            " Matches ".to_string()
        };
        let list = List::new(items)
            .block(Block::bordered().title(title))
            .highlight_style(Style::new().fg(Color::Black).bg(Color::Cyan))
            .highlight_symbol("▶ ");
        let mut state = ListState::default().with_selected((!self.results.is_empty()).then_some(self.selected));
        f.render_stateful_widget(list, list_area, &mut state);

        let card = Paragraph::new(self.card_lines()).wrap(Wrap { trim: false }).block(Block::bordered().title(" Card "));
        f.render_widget(card, card_area);

        let height = log_area.height.saturating_sub(2) as usize;
        let lines: Vec<Line> = self.log[self.log.len().saturating_sub(height)..]
            .iter()
            .map(|l| {
                let style = match l.tone {
                    Tone::Add => Style::new().fg(Color::Green),
                    Tone::Remove => Style::new().fg(Color::Yellow),
                    Tone::Warn => Style::new().fg(Color::Red),
                    Tone::Info => Style::new().dim(),
                };
                Line::styled(l.text.as_str(), style)
            })
            .collect();
        let log = Paragraph::new(lines).block(Block::bordered().title(format!(" This session: {} ", self.summary())));
        f.render_widget(log, log_area);

        let keys = " Enter add · Ctrl+D remove · Ctrl+Z undo · Tab layer · Esc clear/quit · ? help";
        f.render_widget(Paragraph::new(keys).dim(), footer);

        if self.help {
            self.draw_help(f);
        }
    }

    fn card_lines(&self) -> Vec<Line<'_>> {
        let Some(name) = self.selected_card() else { return vec![] };
        let mut lines = vec![Line::from(name.to_string()).bold()];
        if let Ok(Some(c)) = self.db.get_card(name) {
            let mut facts: Vec<String> = vec![[c.rarity.as_str(), c.card_type.as_str()]
                .iter()
                .filter(|s| !s.is_empty())
                .copied()
                .collect::<Vec<_>>()
                .join(" ")];
            if let Some(cost) = c.cost {
                facts.push(format!("cost {cost}"));
            }
            facts.push(format!("threshold {}", c.threshold()));
            if c.attack.is_some() || c.defense.is_some() {
                let f = |v: Option<i64>| v.map(|x| x.to_string()).unwrap_or_default();
                facts.push(format!("{}/{}", f(c.attack), f(c.defense)));
            }
            lines.push(Line::from(facts.join(" · ")));
            if !c.keywords.is_empty() {
                lines.push(Line::from(c.keywords.clone()).italic());
            }
            lines.push(Line::default());
            for r in c.rules.lines() {
                lines.push(Line::from(r.to_string()));
            }
            lines.push(Line::default());
            if let Some(limit) = copy_limit(&c.card_type, &c.rarity) {
                lines.push(Line::from(format!("Copy limit: {limit}")).dim());
            }
        }
        if !self.prices.is_empty() {
            let price = match self.prices.get(&name.to_lowercase()) {
                None => "not sold on Cardmarket".to_string(),
                Some(p) => {
                    let part = |p: &Option<(f64, String)>| match p {
                        Some((x, set)) => format!("{x:.2} EUR ({set})"),
                        None => "no price".into(),
                    };
                    format!("{}, foil {}", part(&p.normal), part(&p.foil))
                }
            };
            lines.push(Line::from(format!("Price: {price}")));
        }
        if let Some(wants) = self.wants.get(&name.to_lowercase()) {
            lines.push(Line::default());
            lines.push(Line::from("In lists:").bold());
            for w in wants {
                let line = format!("{} ({}): needs {}, {}", w.list, w.kind, w.need, match w.missing {
                    0 => "complete".to_string(),
                    m => format!("{m} missing"),
                });
                let style = if w.missing > 0 { Style::new().fg(Color::Yellow) } else { Style::new().dim() };
                lines.push(Line::styled(line, style));
            }
            lines.push(Line::default());
        }
        let holdings = self.db.holdings_of(name).unwrap_or_default();
        let have = if holdings.is_empty() {
            "none".to_string()
        } else {
            holdings.iter().map(|(l, q)| format!("{l} {q}")).collect::<Vec<_>>().join(" · ")
        };
        lines.push(Line::from(format!("You have: {have}")));
        lines
    }

    fn draw_help(&self, f: &mut Frame) {
        let width = 64.min(f.area().width);
        let height = (HELP.len() as u16 + 4).min(f.area().height);
        let [area] = Layout::horizontal([Constraint::Length(width)]).flex(Flex::Center).areas(f.area());
        let [area] = Layout::vertical([Constraint::Length(height)]).flex(Flex::Center).areas::<1>(area);
        let lines: Vec<Line> = HELP
            .iter()
            .map(|(k, v)| Line::from(vec![Span::raw(format!("{k:<24}")).bold(), Span::raw(*v)]))
            .collect();
        f.render_widget(Clear, area);
        f.render_widget(Paragraph::new(lines).block(Block::bordered().title(" Keys (any key closes) ")), area);
    }
}

fn run(terminal: &mut DefaultTerminal, app: &mut App) -> Result<()> {
    let mut inbox_checked: Option<Instant> = None;
    while !app.quit {
        // Cards sent from the phone, every 20 seconds.
        if inbox_checked.is_none_or(|t| t.elapsed() >= Duration::from_secs(20)) {
            inbox_checked = Some(Instant::now());
            if let Err(e) = app.import_phone_scans() {
                app.push_log(Tone::Warn, format!("phone scans not imported: {e:#}"));
            }
        }
        terminal.draw(|f| app.draw(f))?;
        if !event::poll(Duration::from_secs(1))? {
            continue;
        }
        if let Event::Key(key) = event::read()? {
            if let Err(e) = app.handle_key(key) {
                app.push_log(Tone::Warn, format!("error: {e:#}"));
            }
        }
    }
    Ok(())
}

fn main() -> Result<()> {
    let path = default_path();
    let mut db = Db::open(&path)?;
    db.export_path = sorcery_mcp::db::default_export_path();
    if db.card_count()? == 0 {
        eprintln!("The card database at {} is empty. Ask Claude to run sync_cards first.", path.display());
        std::process::exit(1);
    }
    let mut app = App::new(db)?;
    ratatui::run(|t| run(t, &mut app))?;
    // Leave a record in the terminal's scrollback.
    for l in &app.log {
        println!("{}", l.text);
    }
    if !app.log.is_empty() {
        println!("This session: {}", app.summary());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use ratatui::backend::TestBackend;
    use ratatui::Terminal;
    use serde_json::json;

    fn app() -> App {
        let mut db = Db::memory().unwrap();
        db.import_cards(&json!([
            {"name": "Apprentice Wizard", "engine": {"type": "Minion", "rarity": "Ordinary", "cost": 3, "air": 1, "rules": "Spellcaster"}},
            {"name": "Blink", "engine": {"type": "Magic", "rarity": "Ordinary", "cost": 1, "air": 1, "rules": "Teleport an ally."}},
            {"name": "Wyvern", "engine": {"type": "Minion", "rarity": "Elite", "cost": 5, "fire": 2, "rules": "Airborne"}},
            {"name": "13 Treasures of Britain", "engine": {"type": "Artifact", "rarity": "Unique", "rules": "Treasures."}}
        ]))
        .unwrap();
        App::new(db).unwrap()
    }

    fn key(app: &mut App, code: KeyCode) {
        app.handle_key(KeyEvent::new(code, KeyModifiers::NONE)).unwrap();
    }

    fn ctrl(app: &mut App, c: char) {
        app.handle_key(KeyEvent::new(KeyCode::Char(c), KeyModifiers::CONTROL)).unwrap();
    }

    fn typ(app: &mut App, s: &str) {
        for c in s.chars() {
            key(app, KeyCode::Char(c));
        }
    }

    #[test]
    fn add_remove_undo() {
        let mut a = app();
        typ(&mut a, "app wiz");
        assert_eq!(a.selected_card(), Some("Apprentice Wizard"));
        key(&mut a, KeyCode::Enter);
        assert_eq!(a.db.holding("Apprentice Wizard", "owned").unwrap(), 1);
        assert!(a.input.is_empty());
        assert!(a.log[0].text.ends_with("(now 1)  NEW"), "{}", a.log[0].text);

        typ(&mut a, "blink x5");
        assert_eq!(a.qty, 5);
        key(&mut a, KeyCode::Enter);
        assert_eq!(a.log[1].tone, Tone::Warn);
        assert!(a.log[1].text.contains("1 over playset"), "{}", a.log[1].text);

        typ(&mut a, "2 blink");
        ctrl(&mut a, 'd');
        assert_eq!(a.db.holding("Blink", "owned").unwrap(), 3);
        assert_eq!(a.session.copies, 4);

        ctrl(&mut a, 'z');
        assert_eq!(a.db.holding("Blink", "owned").unwrap(), 5);
        ctrl(&mut a, 'z');
        assert_eq!(a.db.holding("Blink", "owned").unwrap(), 0);
        ctrl(&mut a, 'z');
        assert!(a.db.holdings_list(None, None).unwrap().is_empty());
        assert_eq!((a.session.copies, a.session.new_cards), (0, 0));
    }

    #[test]
    fn layers_and_number_names() {
        let mut a = app();
        key(&mut a, KeyCode::Tab);
        assert_eq!(a.layer(), "ordered");
        typ(&mut a, "13 treas");
        assert_eq!((a.qty, a.selected_card()), (1, Some("13 Treasures of Britain")));
        key(&mut a, KeyCode::Enter);
        assert_eq!(a.db.holding("13 Treasures of Britain", "ordered").unwrap(), 1);
        typ(&mut a, "2 wyv");
        assert_eq!((a.qty, a.selected_card()), (2, Some("Wyvern")));
        key(&mut a, KeyCode::BackTab);
        key(&mut a, KeyCode::BackTab);
        assert_eq!(a.layer(), "promised");
    }

    #[test]
    fn shows_cards_lists_still_need() {
        let mut a = app();
        a.db.holdings_add("Blink", "promised", 1).unwrap();
        let deck = a.db.list_upsert("archimago", "deck", None).unwrap();
        a.db.list_add(deck, "spellbook", "Blink", 3).unwrap();
        let sell = a.db.list_upsert("binder", "sell", None).unwrap();
        a.db.list_add(sell, "main", "Wyvern", 1).unwrap();
        a.refresh_wants().unwrap();
        // Promised copies count, as in deck_delta.
        assert_eq!(a.missing("Blink"), 2);
        assert_eq!(a.missing("Wyvern"), 0);

        typ(&mut a, "blink");
        let lines: Vec<String> = a.card_lines().iter().map(|l| l.to_string()).collect();
        assert!(lines.contains(&"archimago (deck): needs 3, 2 missing".to_string()), "{lines:?}");
        key(&mut a, KeyCode::Enter);
        assert!(a.log[0].text.ends_with("archimago: 1 more"), "{}", a.log[0].text);
        typ(&mut a, "blink");
        key(&mut a, KeyCode::Enter);
        assert!(a.log[1].text.ends_with("archimago: done"), "{}", a.log[1].text);
        assert_eq!(a.missing("Blink"), 0);
        ctrl(&mut a, 'z');
        assert_eq!(a.missing("Blink"), 1);
    }

    #[test]
    fn esc_clears_then_quits() {
        let mut a = app();
        typ(&mut a, "bl");
        key(&mut a, KeyCode::Esc);
        assert!(a.input.is_empty() && !a.quit);
        key(&mut a, KeyCode::Esc);
        assert!(a.quit);
    }

    #[test]
    fn draws_without_panicking() {
        let mut a = app();
        typ(&mut a, "wyv");
        let mut t = Terminal::new(TestBackend::new(100, 30)).unwrap();
        t.draw(|f| a.draw(f)).unwrap();
        let screen: String = t.backend().buffer().content().iter().map(|c| c.symbol()).collect();
        assert!(screen.contains("Wyvern") && screen.contains("threshold FF"), "{screen}");
        a.help = true;
        let mut small = Terminal::new(TestBackend::new(30, 10)).unwrap();
        small.draw(|f| a.draw(f)).unwrap();
    }
}
