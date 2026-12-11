//! Fast card search for typed-as-you-go input: "app wiz" and "aw" find Apprentice Wizard.

use crate::text::{distance, normalize};

struct Entry {
    name: String,
    /// normalize(name): "apprenticewizard"
    compact: String,
    /// Normalized words: ["apprentice", "wizard"]. "Cave-In" gives ["cave", "in"].
    words: Vec<String>,
    /// First letter of each word: "otww" for Order of the White Wing.
    initials: String,
    /// The same without small words: "oww".
    short_initials: String,
}

const SMALL_WORDS: [&str; 5] = ["of", "the", "a", "an", "and"];

pub struct Index {
    entries: Vec<Entry>,
}

fn words(s: &str) -> Vec<String> {
    s.split(|c: char| c.is_whitespace() || c == '-')
        .map(normalize)
        .filter(|w| !w.is_empty())
        .collect()
}

/// Every query word is the start of a name word, in order: "app wiz" -> Apprentice Wizard.
fn word_prefixes(query: &[String], name: &[String]) -> bool {
    let mut rest = name.iter();
    query.iter().all(|q| rest.by_ref().any(|w| w.starts_with(q.as_str())))
}

impl Index {
    pub fn new(names: impl IntoIterator<Item = String>) -> Self {
        let entries = names
            .into_iter()
            .map(|name| {
                let words = words(&name);
                let initials = words.iter().filter_map(|w| w.chars().next()).collect();
                let short_initials = words
                    .iter()
                    .filter(|w| !SMALL_WORDS.contains(&w.as_str()))
                    .filter_map(|w| w.chars().next())
                    .collect();
                Entry { compact: normalize(&name), words, initials, short_initials, name }
            })
            .collect();
        Index { entries }
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Lower is better. None: no match.
    fn score(e: &Entry, compact: &str, query_words: &[String]) -> Option<u8> {
        if e.compact == compact {
            return Some(0);
        }
        if e.compact.starts_with(compact) {
            return Some(1);
        }
        if word_prefixes(query_words, &e.words) {
            return Some(2);
        }
        if query_words.len() == 1
            && compact.len() >= 2
            && (e.initials.starts_with(compact) || e.short_initials.starts_with(compact))
        {
            return Some(3);
        }
        if compact.len() >= 3 && e.compact.contains(compact) {
            return Some(4);
        }
        if compact.len() >= 4 {
            let limit = (compact.len() / 5).clamp(1, 3);
            if distance(compact, &e.compact, limit) <= limit {
                return Some(5);
            }
        }
        None
    }

    /// Best matches first, with their score (0 = exact name).
    pub fn search(&self, query: &str, limit: usize) -> Vec<(u8, &str)> {
        let compact = normalize(query);
        if compact.is_empty() {
            return vec![];
        }
        let query_words = words(query);
        let mut hits: Vec<(u8, &Entry)> = self
            .entries
            .iter()
            .filter_map(|e| Self::score(e, &compact, &query_words).map(|s| (s, e)))
            .collect();
        hits.sort_by(|(sa, a), (sb, b)| sa.cmp(sb).then(a.compact.len().cmp(&b.compact.len())).then(a.name.cmp(&b.name)));
        hits.into_iter().take(limit).map(|(s, e)| (s, e.name.as_str())).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn index() -> Index {
        Index::new(
            [
                "Apprentice Wizard",
                "Pudge Butcher",
                "Cave-In",
                "Maelström",
                "Wyvern",
                "Order of the White Wing",
                "Arcane Wizardry",
                "13 Treasures of Britain",
                "Blink",
                "Bury",
            ]
            .map(String::from),
        )
    }

    fn first(q: &str) -> Option<String> {
        index().search(q, 5).first().map(|(_, n)| n.to_string())
    }

    #[test]
    fn finds_by_word_starts_initials_and_typos() {
        assert_eq!(first("app wiz").as_deref(), Some("Apprentice Wizard"));
        let initials: Vec<String> = index().search("aw", 5).iter().map(|(_, n)| n.to_string()).collect();
        assert_eq!(initials, vec!["Arcane Wizardry", "Apprentice Wizard"]);
        assert_eq!(first("pudge").as_deref(), Some("Pudge Butcher"));
        assert_eq!(first("butch").as_deref(), Some("Pudge Butcher"));
        assert_eq!(first("cave in").as_deref(), Some("Cave-In"));
        assert_eq!(first("cavein").as_deref(), Some("Cave-In"));
        assert_eq!(first("maelstrom").as_deref(), Some("Maelström"));
        assert_eq!(first("wyvren").as_deref(), Some("Wyvern"));
        assert_eq!(first("ow").as_deref(), Some("Order of the White Wing"));
        assert_eq!(first("treasures").as_deref(), Some("13 Treasures of Britain"));
        assert_eq!(first("zzzz"), None);
        assert_eq!(first("  "), None);
    }

    #[test]
    fn exact_and_prefix_matches_rank_first() {
        let idx = index();
        let hits = idx.search("b", 5);
        // Names starting with the query come before names with a later word starting with it.
        let names: Vec<&str> = hits.iter().map(|(_, n)| *n).collect();
        assert_eq!(names, vec!["Bury", "Blink", "Pudge Butcher", "13 Treasures of Britain"]);
        let hits = idx.search("wiz", 5);
        // Equal matches: shorter name first.
        assert_eq!(hits.iter().map(|(_, n)| *n).collect::<Vec<_>>(), vec!["Arcane Wizardry", "Apprentice Wizard"]);
        assert_eq!(index().search("blink", 5)[0], (0, "Blink"));
    }
}
