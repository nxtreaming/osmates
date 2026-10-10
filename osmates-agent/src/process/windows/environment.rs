use std::cmp::Ordering;
use std::collections::BTreeMap;

// A UTF-16 environment block: the base's variables with the request's over them, names compared without case, sorted
// by `order`, and ending in two NULs. `=C:` drive entries are kept.
pub fn block(
    base: &[(String, String)],
    overrides: &BTreeMap<String, String>,
    order: impl Fn(&str, &str) -> Ordering,
) -> Vec<u16> {
    let mut merged: Vec<(String, String)> = base.to_vec();
    for (name, value) in overrides {
        match merged
            .iter_mut()
            .find(|(existing, _)| existing.eq_ignore_ascii_case(name))
        {
            Some(entry) => entry.1 = value.clone(),
            None => merged.push((name.clone(), value.clone())),
        }
    }
    merged.sort_by(|a, b| order(&a.0, &b.0));
    let mut units = Vec::new();
    for (name, value) in merged {
        units.extend(name.encode_utf16());
        units.push(b'=' as u16);
        units.extend(value.encode_utf16());
        units.push(0);
    }
    units.push(0);
    units
}

// Splits a double-NUL-terminated block into name and value pairs. The `=` that marks the end of the name is the
// first one after index 0, so a hidden `=C:` drive entry keeps its name.
pub fn parse(raw: &[u16]) -> Vec<(String, String)> {
    raw.split(|&unit| unit == 0)
        .take_while(|segment| !segment.is_empty())
        .filter_map(|segment| {
            let equals = segment
                .iter()
                .skip(1)
                .position(|&unit| unit == b'=' as u16)?
                + 1;
            Some((
                String::from_utf16_lossy(&segment[..equals]),
                String::from_utf16_lossy(&segment[equals + 1..]),
            ))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    // ASCII case-insensitive ordering, which CompareStringOrdinal(ignore case) matches for the test's names.
    fn ascii(a: &str, b: &str) -> Ordering {
        a.to_ascii_uppercase().cmp(&b.to_ascii_uppercase())
    }

    fn entries(units: &[u16]) -> Vec<String> {
        String::from_utf16(&units[..units.len() - 1])
            .unwrap()
            .split('\0')
            .filter(|entry| !entry.is_empty())
            .map(str::to_string)
            .collect()
    }

    #[test]
    fn merges_without_case_and_sorts() {
        let base = vec![
            ("Path".to_string(), "C:\\old".to_string()),
            ("=C:".to_string(), "C:\\work".to_string()),
            ("WINDIR".to_string(), "C:\\Windows".to_string()),
        ];
        let overrides = BTreeMap::from([
            ("path".to_string(), "C:\\new".to_string()),
            ("ADDED".to_string(), "1".to_string()),
        ]);

        let units = block(&base, &overrides, ascii);

        assert_eq!(
            entries(&units),
            [
                "=C:=C:\\work",
                "ADDED=1",
                "Path=C:\\new",
                "WINDIR=C:\\Windows"
            ]
        );
        assert_eq!(&units[units.len() - 2..], &[0, 0], "two trailing NULs");
    }

    #[test]
    fn parses_a_raw_block() {
        let raw: Vec<u16> = "=C:=C:\\work\0Path=C:\\p\0\0".encode_utf16().collect();
        assert_eq!(
            parse(&raw),
            [
                ("=C:".to_string(), "C:\\work".to_string()),
                ("Path".to_string(), "C:\\p".to_string())
            ]
        );
    }
}
