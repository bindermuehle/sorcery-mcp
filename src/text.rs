//! Name normalization and edit distance for matching typed card names.

use unicode_normalization::UnicodeNormalization;

/// Lowercase ASCII letters and digits only: accents stripped, '&' read as 'and', everything else dropped.
/// "Maelström" -> "maelstrom", "Courtesan Thaïs" -> "courtesanthais", "Fire & Ice" -> "fireandice".
pub fn normalize(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.nfd() {
        match c {
            '&' => out.push_str("and"),
            'ß' => out.push_str("ss"),
            'æ' | 'Æ' => out.push_str("ae"),
            'œ' | 'Œ' => out.push_str("oe"),
            'ø' | 'Ø' => out.push('o'),
            c if c.is_ascii_alphanumeric() => out.push(c.to_ascii_lowercase()),
            _ => {}
        }
    }
    out
}

/// Edit distance where insert, delete, substitute and swapping two adjacent letters each cost 1
/// (optimal string alignment). Returns `limit + 1` as soon as it is certain to exceed `limit`.
pub fn distance(a: &str, b: &str, limit: usize) -> usize {
    let a: Vec<char> = a.chars().collect();
    let b: Vec<char> = b.chars().collect();
    if a.len().abs_diff(b.len()) > limit {
        return limit + 1;
    }
    let mut before: Vec<usize> = Vec::new();
    let mut prev: Vec<usize> = (0..=b.len()).collect();
    for i in 1..=a.len() {
        let mut cur = vec![i; b.len() + 1];
        for j in 1..=b.len() {
            let mut d = (prev[j - 1] + usize::from(a[i - 1] != b[j - 1]))
                .min(prev[j] + 1)
                .min(cur[j - 1] + 1);
            if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                d = d.min(before[j - 2] + 1);
            }
            cur[j] = d;
        }
        // A swap reads two rows back, so stop only when both rows are over the limit.
        let row_min = cur.iter().chain(prev.iter()).min().copied().unwrap_or(0);
        if row_min > limit {
            return limit + 1;
        }
        before = std::mem::replace(&mut prev, cur);
    }
    prev[b.len()].min(limit + 1)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalize_strips_accents_and_punctuation() {
        assert_eq!(normalize("Maelström"), "maelstrom");
        assert_eq!(normalize("Courtesan Thaïs"), "courtesanthais");
        assert_eq!(normalize("Älvalinne Dryads"), "alvalinnedryads");
        assert_eq!(normalize("Zap!"), "zap");
        assert_eq!(normalize("Fire & Ice"), normalize("fire and ice"));
        assert_eq!(normalize("Dragon’s Lair"), normalize("Dragons Lair"));
    }

    #[test]
    fn distance_with_limit() {
        assert_eq!(distance("wyvern", "wyvren", 3), 1);
        assert_eq!(distance("abcd", "acbd", 0), 1);
        assert_eq!(distance("blink", "blink", 1), 0);
        assert_eq!(distance("blink", "brink", 1), 1);
        assert_eq!(distance("blink", "earthquake", 2), 3);
    }
}
