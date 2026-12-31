//! Text that an iPhone reports about itself, made safe for the checks here and in DeviceHub's Swift code.

/// The characters that Foundation calls `controlCharacters`: Unicode categories Cc and Cf.
fn is_hidden(c: char) -> bool {
    c.is_control()
        || matches!(c as u32,
            0xAD | 0x600..=0x605 | 0x61C | 0x6DD | 0x70F | 0x890..=0x891 | 0x8E2 | 0x180E
            | 0x200B..=0x200F | 0x202A..=0x202E | 0x2060..=0x2064 | 0x2066..=0x206F | 0xFEFF
            | 0xFFF9..=0xFFFB | 0x110BD | 0x110CD | 0x13430..=0x1343F | 0x1BCA0..=0x1BCA3
            | 0x1D173..=0x1D17A | 0xE0001 | 0xE0020..=0xE007F)
}

pub(crate) fn clean(text: &str, maximum: usize, fallback: &str) -> String {
    let visible: String = text.chars().filter(|c| !is_hidden(*c)).collect();
    let mut kept = String::new();
    for c in visible.trim().chars() {
        if kept.len() + c.len_utf8() > maximum { break; }
        kept.push(c);
    }
    match kept.trim() {
        "" => fallback.to_string(),
        name => name.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::clean;

    #[test]
    fn a_real_device_name_never_stops_the_pairing() {
        for (name, expected) in [
            ("Omar\u{2019}s iPhone", "Omar\u{2019}s iPhone"),
            ("Mohamad ", "Mohamad"),
            (" \u{A0}Sara\n", "Sara"),
            ("iPhone \u{200F}\u{645}\u{62D}\u{645}\u{62F}\u{200F} ", "iPhone \u{645}\u{62D}\u{645}\u{62F}"),
            ("Ali \u{1F468}\u{200D}\u{1F4BB}", "Ali \u{1F468}\u{1F4BB}"),
            ("", "iPhone"),
            (" \u{200E} ", "iPhone"),
        ] {
            assert_eq!(clean(name, 256, "iPhone"), expected);
        }
        assert_eq!(clean(&"\u{645}".repeat(300), 256, "iPhone").len(), 256);
        assert_eq!(clean("abc def", 4, "iPhone"), "abc");
    }
}
