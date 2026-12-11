//! Parsing of paste-style card lists, e.g.
//!
//! ```text
//! # Avatar
//! 1 Archimago
//!
//! # Spellbook
//! 4 Common Sense
//! 3x Cave-In
//! Wyvern
//! ```

#[derive(Debug, Clone, PartialEq)]
pub struct Entry {
    pub section: String,
    pub qty: i64,
    pub name: String,
}

/// Section used for lines that appear before any `# Header`.
pub const DEFAULT_SECTION: &str = "main";

pub fn parse_list(text: &str) -> Vec<Entry> {
    let mut section = DEFAULT_SECTION.to_string();
    let mut out: Vec<Entry> = Vec::new();

    for raw in text.lines() {
        let line = strip_bullet(raw.trim());
        if line.is_empty() || line.starts_with("//") {
            continue;
        }
        if let Some(h) = line.strip_prefix('#') {
            section = normalize_section(h);
            continue;
        }
        // Headers like "SPELLBOOK (60)" or "Atlas:" from other sites.
        if let Some(s) = header_without_hash(line) {
            section = s;
            continue;
        }
        let (qty, name) = split_qty(line);
        let name = clean_name(&name);
        if name.is_empty() || qty <= 0 {
            continue;
        }
        // Merge duplicates within the same section.
        if let Some(e) = out
            .iter_mut()
            .find(|e| e.section == section && e.name.eq_ignore_ascii_case(&name))
        {
            e.qty += qty;
        } else {
            out.push(Entry { section: section.clone(), qty, name });
        }
    }
    out
}

fn normalize_section(h: &str) -> String {
    // Drop trailing counts like "Spellbook (60)", "Atlas: 30", "Spellbook — 50".
    let s = h.trim();
    let s = match s.find([':', '(', '—', '–']) {
        Some(i) => s[..i].trim(),
        None => s,
    };
    let s = s.to_lowercase();
    if s.is_empty() { DEFAULT_SECTION.to_string() } else { s }
}

fn header_without_hash(line: &str) -> Option<String> {
    let known = ["avatar", "spellbook", "atlas", "collection", "maindeck", "sideboard"];
    let s = normalize_section(line);
    if known.contains(&s.as_str()) && !line.trim_start().starts_with(|c: char| c.is_ascii_digit()) {
        Some(s)
    } else {
        None
    }
}

/// Drops list bullets: "- 2 Blink", "• 2 Blink", "* 2 Blink".
fn strip_bullet(line: &str) -> &str {
    for b in ["- ", "• ", "* "] {
        if let Some(rest) = line.strip_prefix(b) {
            return rest.trim_start();
        }
    }
    line
}

fn is_x(s: &str) -> bool {
    matches!(s, "x" | "X" | "×")
}

/// "3 Cave-In" / "3x Cave-In" / "3 x Cave-In" / "Cave-In x3" / "Cave-In" -> (qty, name)
pub fn split_qty(line: &str) -> (i64, String) {
    let mut parts = line.splitn(2, char::is_whitespace);
    let first = parts.next().unwrap_or("");
    let rest = parts.next().unwrap_or("").trim();
    let num = first.trim_end_matches(['x', 'X', '×']);
    if let Ok(n) = num.parse::<i64>() {
        let rest = match rest.split_once(char::is_whitespace) {
            Some((x, r)) if is_x(x) => r.trim(),
            _ => rest,
        };
        return (n, rest.to_string());
    }
    // Count at the end: "Cave-In x3", "Cave-In ×3", "Cave-In x 3".
    if let Some((head, last)) = line.rsplit_once(char::is_whitespace) {
        let head = head.trim_end();
        let digits = last.strip_prefix(['x', 'X', '×']).unwrap_or("");
        if let Ok(n) = digits.parse::<i64>() {
            return (n, head.to_string());
        }
        if let (Ok(n), Some((name, x))) = (last.parse::<i64>(), head.rsplit_once(char::is_whitespace)) {
            if is_x(x) {
                return (n, name.trim_end().to_string());
            }
        }
    }
    (1, line.to_string())
}

/// Drops a trailing set note ("Blink (Beta)") and a trailing slug as in SorceryCard.io exports
/// ("Arc Lightning arc-lightning").
fn clean_name(name: &str) -> String {
    let mut name = name.trim();
    if name.ends_with(')') {
        if let Some(i) = name.rfind('(') {
            if !name[..i].trim().is_empty() {
                name = name[..i].trim_end();
            }
        }
    }
    if let Some((head, tail)) = name.rsplit_once(' ') {
        let slug_chars = tail.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' || c == '_');
        if slug_chars && crate::text::normalize(head) == crate::text::normalize(tail) {
            name = head.trim_end();
        }
    }
    name.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_sections_and_quantities() {
        let t = "# Avatar\n1 Archimago\n\n# Spellbook\n4 Common Sense\n3x Cave-In\nWyvern\n2 x Bury\n\n# Atlas\n4 Valley\n";
        let e = parse_list(t);
        assert_eq!(e[0], Entry { section: "avatar".into(), qty: 1, name: "Archimago".into() });
        assert_eq!(e[2], Entry { section: "spellbook".into(), qty: 3, name: "Cave-In".into() });
        assert_eq!(e[3], Entry { section: "spellbook".into(), qty: 1, name: "Wyvern".into() });
        assert_eq!(e[4], Entry { section: "spellbook".into(), qty: 2, name: "Bury".into() });
        assert_eq!(e[5], Entry { section: "atlas".into(), qty: 4, name: "Valley".into() });
    }

    #[test]
    fn parses_tcg_contender_headers_and_merges_duplicates() {
        let t = "SPELLBOOK (60)\n2 Zap!\nCOLLECTION (8)\n1 Zap!\n1 Zap!\n";
        let e = parse_list(t);
        assert_eq!(e.len(), 2);
        assert_eq!(e[0].section, "spellbook");
        assert_eq!(e[1], Entry { section: "collection".into(), qty: 2, name: "Zap!".into() });
    }

    #[test]
    fn parses_other_site_formats() {
        let t = "Atlas: 30\n- Cave-In x2\n• Blink ×3\n* 2 Bury (Beta)\n1 Arc Lightning arc-lightning\nZap! x 4\n2× Wyvern\n";
        let e = parse_list(t);
        let got: Vec<(&str, i64, &str)> = e.iter().map(|e| (e.section.as_str(), e.qty, e.name.as_str())).collect();
        assert_eq!(
            got,
            vec![
                ("atlas", 2, "Cave-In"),
                ("atlas", 3, "Blink"),
                ("atlas", 2, "Bury"),
                ("atlas", 1, "Arc Lightning"),
                ("atlas", 4, "Zap!"),
                ("atlas", 2, "Wyvern"),
            ]
        );
    }

    #[test]
    fn lines_without_header_go_to_main() {
        let e = parse_list("3 Blink\n1 Boil");
        assert!(e.iter().all(|e| e.section == DEFAULT_SECTION));
    }
}
