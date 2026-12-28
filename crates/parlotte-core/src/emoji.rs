//! The emoji the composer offers.

pub use emojis::Group as EmojiGroup;

/// An emoji and what it's called.
#[derive(Debug, Clone)]
pub struct EmojiEntry {
    pub emoji: String,
    /// Such as "tada", without the colons; the usual one first.
    pub shortcodes: Vec<String>,
    pub group: EmojiGroup,
}

/// Every emoji that has a shortcode, in the order of the Unicode standard.
pub fn all_emoji() -> Vec<EmojiEntry> {
    emojis::iter()
        .map(|e| EmojiEntry {
            emoji: e.as_str().to_owned(),
            shortcodes: e.shortcodes().map(ToOwned::to_owned).collect(),
            group: e.group(),
        })
        .filter(|e| !e.shortcodes.is_empty())
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_emoji_has_a_name() {
        let all = all_emoji();
        assert!(all.len() > 1000);
        assert!(all.iter().all(|e| !e.shortcodes.is_empty()));
        let heart = all.iter().find(|e| e.shortcodes[0] == "heart").unwrap();
        // The coloured one, not the plain text symbol.
        assert_eq!(heart.emoji, "\u{2764}\u{fe0f}");
    }
}
