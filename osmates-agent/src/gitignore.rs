// The rules of gitignore(5) as git's dir.c and wildmatch.c apply them, for the new files of a workspace's copy
// (ADR-0082 point 8): a UTF-8 byte order mark at the start skipped, a line read up to its first NUL, blank lines and
// `#` comments, trailing spaces unless escaped, `!` negation, a `/` at the start or in the middle anchoring a pattern
// to its file's folder, a trailing `/` matching folders only, `*`, `?`, `[...]`, the `**` forms and git's case
// folding. A file's own rules win over its folder's parents', those over `info/exclude`, and those over the person's
// global excludes; within one file the last matching pattern decides. A folder that is ignored is not walked, so
// nothing below it comes back.

#[derive(Debug, Clone)]
struct Pattern {
    // Its bytes, without `!`, the trailing `/` or a leading `/`.
    glob: Vec<u8>,
    negated: bool,
    folders_only: bool,
    // Matched against the path below its file's folder rather than against the last name.
    anchored: bool,
}

// The patterns of one source: a `.gitignore` of the folder `base`, below the workspace in `/` form, or a whole
// workspace's.
#[derive(Debug, Clone)]
pub struct Rules {
    base: String,
    patterns: Vec<Pattern>,
}

impl Rules {
    pub fn parse(base: &str, text: &[u8]) -> Rules {
        let text = text.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(text);
        let patterns = text
            .split(|&byte| byte == b'\n')
            .filter_map(|line| {
                let line = line.strip_suffix(b"\r").unwrap_or(line);
                // git drops only a `\r` right before the `\n`, then reads the line as a C string.
                let line = line.split(|&byte| byte == 0).next().unwrap_or(line);
                pattern(line)
            })
            .collect();
        Rules {
            base: base.to_string(),
            patterns,
        }
    }

    pub fn is_empty(&self) -> bool {
        self.patterns.is_empty()
    }

    // Some(true) when the last pattern that matches ignores the path, Some(false) when it negates, None when none
    // matches.
    fn decide(&self, path: &str, is_folder: bool, fold_case: bool) -> Option<bool> {
        let below = if self.base.is_empty() {
            path
        } else {
            path.strip_prefix(self.base.as_str())?.strip_prefix('/')?
        };
        let name = below.rsplit('/').next().unwrap_or(below);
        self.patterns.iter().rev().find_map(|pattern| {
            if pattern.folders_only && !is_folder {
                return None;
            }
            let text = if pattern.anchored { below } else { name };
            wildmatch(&pattern.glob, text.as_bytes(), fold_case).then_some(!pattern.negated)
        })
    }
}

// The rules a path is under, from the least to the most precedent.
#[derive(Debug, Default, Clone)]
pub struct Matcher {
    sources: Vec<Rules>,
    fold_case: bool,
}

impl Matcher {
    pub fn new(fold_case: bool) -> Matcher {
        Matcher {
            sources: Vec::new(),
            fold_case,
        }
    }

    // Each new source takes precedence over those before it: global excludes, then info/exclude, then `.gitignore`
    // files from the top down.
    pub fn push(&mut self, rules: Rules) {
        self.sources.push(rules);
    }

    pub fn pop(&mut self) {
        self.sources.pop();
    }

    pub fn is_ignored(&self, path: &str, is_folder: bool) -> bool {
        self.sources
            .iter()
            .rev()
            .find_map(|rules| rules.decide(path, is_folder, self.fold_case))
            .unwrap_or(false)
    }
}

fn pattern(line: &[u8]) -> Option<Pattern> {
    if line.is_empty() || line[0] == b'#' {
        return None;
    }
    let mut line = trim_trailing_spaces(line);
    if line.is_empty() {
        return None;
    }
    let mut negated = false;
    if line[0] == b'!' {
        negated = true;
        line = &line[1..];
    } else if line.starts_with(b"\\!") || line.starts_with(b"\\#") {
        line = &line[1..];
    }
    let mut folders_only = false;
    if line.len() > 1 && line.ends_with(b"/") {
        folders_only = true;
        line = &line[..line.len() - 1];
    }
    if line.is_empty() {
        return None;
    }
    let anchored = line.contains(&b'/');
    let glob = line.strip_prefix(b"/").unwrap_or(line);
    if glob.is_empty() {
        return None;
    }
    Some(Pattern {
        glob: glob.to_vec(),
        negated,
        folders_only,
        anchored,
    })
}

// Spaces at the end go unless a backslash escapes them, which keeps that one.
fn trim_trailing_spaces(line: &[u8]) -> &[u8] {
    let mut end = line.len();
    while end > 0 && line[end - 1] == b' ' {
        let backslashes = line[..end - 1]
            .iter()
            .rev()
            .take_while(|&&byte| byte == b'\\')
            .count();
        if backslashes % 2 == 1 {
            break;
        }
        end -= 1;
    }
    &line[..end]
}

// git's wildmatch with WM_PATHNAME: `*`, `?` and a bracket never match `/`; `**/` at the start or after a `/`
// matches any folders or none, `**\/` there any folders, and a trailing `/**` everything below; any other `**` is a
// `*`. With fold_case, as with WM_CASEFOLD, the text and the pattern's plain letters are folded, and an escaped
// letter or a bracket's member is not.
pub fn wildmatch(pattern: &[u8], text: &[u8], fold_case: bool) -> bool {
    matches(pattern, 0, text, fold_case) == Outcome::Match
}

// The outcomes of git's dowild: an abort tells the stars around it that no later start of theirs can match, which
// keeps a pattern of many stars from trying every split of the text (wildmatch.c).
#[derive(Debug, Clone, Copy, PartialEq)]
enum Outcome {
    Match,
    NoMatch,
    // No later start of any star can match.
    AbortAll,
    // No later start can match without crossing a `/`, which only a `**/` does.
    AbortToStarStar,
}

fn matches(pattern: &[u8], mut p: usize, text: &[u8], fold_case: bool) -> Outcome {
    let mut t = 0;
    while p < pattern.len() {
        if t >= text.len() && pattern[p] != b'*' {
            return Outcome::AbortAll;
        }
        match pattern[p] {
            b'\\' if p + 1 < pattern.len() => {
                if pattern[p + 1] != folded(text[t], fold_case) {
                    return Outcome::NoMatch;
                }
                p += 2;
                t += 1;
            }
            b'\\' => return Outcome::NoMatch,
            b'?' => {
                if text[t] == b'/' {
                    return Outcome::NoMatch;
                }
                p += 1;
                t += 1;
            }
            b'*' => {
                let start = p;
                while p < pattern.len() && pattern[p] == b'*' {
                    p += 1;
                }
                let double = p - start >= 2;
                let after_slash = start == 0 || pattern[start - 1] == b'/';
                let escaped_slash = pattern[p..].starts_with(b"\\/");
                if double
                    && after_slash
                    && (p == pattern.len() || pattern[p] == b'/' || escaped_slash)
                {
                    if p == pattern.len() {
                        return Outcome::Match;
                    }
                    // `**/`: none or any folders, each ending at a `/` of the text; `**\/` takes at least one folder.
                    let rest = if escaped_slash { p + 2 } else { p + 1 };
                    if !escaped_slash
                        && matches(pattern, rest, &text[t..], fold_case) == Outcome::Match
                    {
                        return Outcome::Match;
                    }
                    let slashes = text
                        .iter()
                        .enumerate()
                        .skip(t)
                        .filter(|(_, byte)| **byte == b'/');
                    for (index, _) in slashes {
                        match matches(pattern, rest, &text[index + 1..], fold_case) {
                            Outcome::NoMatch | Outcome::AbortToStarStar => {}
                            outcome => return outcome,
                        }
                    }
                    return Outcome::AbortAll;
                }
                if p == pattern.len() {
                    return if text[t..].contains(&b'/') {
                        Outcome::AbortToStarStar
                    } else {
                        Outcome::Match
                    };
                }
                if pattern[p] == b'/' {
                    // The star takes the rest of this folder's name, and the pattern's `/` the text's next one.
                    let Some(slash) = text[t..].iter().position(|&byte| byte == b'/') else {
                        return Outcome::AbortAll;
                    };
                    t += slash;
                    continue;
                }
                for index in t..=text.len() {
                    match matches(pattern, p, &text[index..], fold_case) {
                        Outcome::NoMatch => {}
                        outcome => return outcome,
                    }
                    if index < text.len() && text[index] == b'/' {
                        return Outcome::AbortToStarStar;
                    }
                }
                return Outcome::AbortAll;
            }
            b'[' => {
                // git's wildmatch gives up on a bracket that never closes or names an unknown class, as at the end
                // of the text.
                let Some((matched, end)) = bracket(pattern, p, text[t], fold_case) else {
                    return Outcome::AbortAll;
                };
                if !matched {
                    return Outcome::NoMatch;
                }
                p = end;
                t += 1;
            }
            byte => {
                if !same(byte, text[t], fold_case) {
                    return Outcome::NoMatch;
                }
                p += 1;
                t += 1;
            }
        }
    }
    if t == text.len() {
        Outcome::Match
    } else {
        Outcome::NoMatch
    }
}

pub(crate) fn folded(byte: u8, fold_case: bool) -> u8 {
    if fold_case {
        byte.to_ascii_lowercase()
    } else {
        byte
    }
}

pub(crate) fn same(a: u8, b: u8, fold_case: bool) -> bool {
    folded(a, fold_case) == folded(b, fold_case)
}

// Whether `byte` is in the bracket at `start`, and where the bracket ends; None when it does not close or names a
// class git does not know, where git's wildmatch gives up.
pub(crate) fn bracket(
    pattern: &[u8],
    start: usize,
    byte: u8,
    fold_case: bool,
) -> Option<(bool, usize)> {
    let byte = folded(byte, fold_case);
    let mut p = start + 1;
    let negated = matches!(pattern.get(p), Some(b'!') | Some(b'^'));
    if negated {
        p += 1;
    }
    let mut found = false;
    let mut first = true;
    loop {
        let &current = pattern.get(p)?;
        if current == b']' && !first {
            break;
        }
        first = false;
        if current == b'[' && pattern.get(p + 1) == Some(&b':') {
            // `[:` ends at the first `]`; without a `:` of its own before it, the `[` is a member and the `:` comes
            // next.
            let name = p + 2;
            let close = pattern[name..].iter().position(|&next| next == b']')?;
            if close >= 1 && pattern[name + close - 1] == b':' {
                found |= in_class(&pattern[name..name + close - 1], byte, fold_case)?;
                p = name + close + 1;
            } else {
                found |= byte == b'[';
                p += 1;
            }
            continue;
        }
        let low = if current == b'\\' {
            p += 1;
            *pattern.get(p)?
        } else {
            current
        };
        p += 1;
        found |= low == byte;
        if pattern.get(p) == Some(&b'-') && pattern.get(p + 1).is_some_and(|&next| next != b']') {
            p += 1;
            let high = if pattern[p] == b'\\' {
                p += 1;
                *pattern.get(p)?
            } else {
                pattern[p]
            };
            p += 1;
            let in_range = |value: u8| low <= value && value <= high;
            found |= in_range(byte)
                || (fold_case && byte.is_ascii_lowercase() && in_range(byte.to_ascii_uppercase()));
        }
    }
    if byte == b'/' {
        return Some((false, p + 1));
    }
    Some((found != negated, p + 1))
}

// git's classes (wildmatch.c over its ctype.c and sane-ctype.h) on the folded byte, where with fold_case `upper` and
// `lower` take any letter; None for another name.
fn in_class(class: &[u8], byte: u8, fold_case: bool) -> Option<bool> {
    Some(match class {
        b"alnum" => byte.is_ascii_alphanumeric(),
        b"alpha" => byte.is_ascii_alphabetic(),
        b"blank" => byte == b' ' || byte == b'\t',
        b"cntrl" => byte.is_ascii_control(),
        b"digit" => byte.is_ascii_digit(),
        b"graph" => byte.is_ascii_graphic(),
        b"lower" => byte.is_ascii_lowercase(),
        b"print" => byte.is_ascii_graphic() || byte == b' ',
        b"punct" => byte.is_ascii_punctuation(),
        b"space" => matches!(byte, b' ' | b'\t' | b'\n' | b'\r'),
        b"upper" => byte.is_ascii_uppercase() || (fold_case && byte.is_ascii_lowercase()),
        b"xdigit" => byte.is_ascii_hexdigit(),
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ignored(rules: &[(&str, &str)], path: &str, is_folder: bool) -> bool {
        let mut matcher = Matcher::new(false);
        for (base, text) in rules {
            matcher.push(Rules::parse(base, text.as_bytes()));
        }
        matcher.is_ignored(path, is_folder)
    }

    // The examples of gitignore(5).
    #[test]
    fn ignores_as_gitignore_says() {
        // "doc/frotz/" matches doc/frotz but not a/doc/frotz; "frotz/" matches both.
        assert!(ignored(&[("", "doc/frotz/")], "doc/frotz", true));
        assert!(!ignored(&[("", "doc/frotz/")], "a/doc/frotz", true));
        assert!(ignored(&[("", "frotz/")], "a/doc/frotz", true));
        assert!(!ignored(&[("", "frotz/")], "a/doc/frotz", false));
        // "foo/*" matches foo/test.json, not foo/bar/hello.c.
        assert!(ignored(&[("", "foo/*")], "foo/test.json", false));
        assert!(!ignored(&[("", "foo/*")], "foo/bar/hello.c", false));
        // "**/foo" matches foo anywhere; "**/foo/bar" matches bar directly under any foo.
        assert!(ignored(&[("", "**/foo")], "a/b/foo", false));
        assert!(ignored(&[("", "**/foo")], "foo", true));
        assert!(ignored(&[("", "**/foo/bar")], "x/foo/bar", false));
        assert!(!ignored(&[("", "**/foo/bar")], "x/foo/y/bar", false));
        // "abc/**" matches everything inside abc.
        assert!(ignored(&[("", "abc/**")], "abc/x/y", false));
        assert!(!ignored(&[("", "abc/**")], "abc", true));
        // "a/**/b" matches a/b, a/x/b and a/x/y/b.
        for path in ["a/b", "a/x/b", "a/x/y/b"] {
            assert!(ignored(&[("", "a/**/b")], path, false), "{path}");
        }
        assert!(!ignored(&[("", "a/**/b")], "a/xb", false));
        // Other consecutive asterisks are a `*`.
        assert!(ignored(&[("", "a**b")], "axyb", false));
        assert!(!ignored(&[("", "a/x**/b")], "a/x/y/b", false));
        // A name without a slash matches at any depth, `*` never crosses one.
        assert!(ignored(&[("", "*.log")], "build/out/a.log", false));
        assert!(!ignored(&[("", "/*.log")], "build/a.log", false));
        assert!(ignored(&[("", "/*.log")], "a.log", false));
        // A bracket, `?`, and a negation that wins as the last match.
        assert!(ignored(&[("", "file[0-9].txt")], "file7.txt", false));
        assert!(!ignored(&[("", "file[!0-9].txt")], "file7.txt", false));
        assert!(ignored(&[("", "?.c")], "x.c", false));
        assert!(!ignored(&[("", "*.log\n!keep.log")], "keep.log", false));
        assert!(ignored(&[("", "!keep.log\n*.log")], "keep.log", false));
        // A deeper file wins over its parents', and info/exclude and the global file come below both.
        assert!(!ignored(
            &[("", "*.tmp"), ("sub", "!*.tmp")],
            "sub/a.tmp",
            false
        ));
        assert!(ignored(
            &[("", "*.tmp"), ("sub", "!*.tmp")],
            "other/a.tmp",
            false
        ));
        assert!(!ignored(&[("", "*.o"), ("", "!x.o")], "x.o", false));
        // A sub folder's anchored pattern is relative to it.
        assert!(ignored(&[("sub", "/out")], "sub/out", true));
        assert!(!ignored(&[("sub", "/out")], "out", true));
        // Comments and blank lines; CRLF files.
        assert!(!ignored(&[("", "# a.c\n\n")], "a.c", false));
        assert!(ignored(&[("", "a.c\r\nb.c\r\n")], "b.c", false));
        assert!(ignored(&[("", "a.c\r\nb.c\r")], "b.c", false));
    }

    #[test]
    fn escapes_and_trailing_spaces() {
        assert!(ignored(&[("", "\\#notes")], "#notes", false));
        assert!(ignored(&[("", "\\!bang")], "!bang", false));
        assert!(ignored(&[("", "a.txt   ")], "a.txt", false));
        assert!(!ignored(&[("", "a.txt   ")], "a.txt ", false));
        assert!(ignored(&[("", "space\\ ")], "space ", false));
        assert!(ignored(&[("", "star\\*")], "star*", false));
        assert!(!ignored(&[("", "star\\*")], "starx", false));
        assert!(ignored(&[("", "[[:digit:]]x")], "7x", false));
        assert!(
            !ignored(&[("", "foo[")], "foo[", false),
            "an unclosed bracket matches nothing"
        );
        assert!(!ignored(&[("", "*[ab")], "x[ab", false));
    }

    // Each star tried every split of the text before git's aborts: 16 `*a` and a `*b` against 200 `a` took
    // C(200, 16) tries.
    #[test]
    fn many_stars_end_quickly() {
        let (sender, receiver) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let pattern = format!("{}*b", "*a".repeat(16));
            let _ = sender.send(wildmatch(pattern.as_bytes(), &[b'a'; 200], false));
        });
        let matched = receiver
            .recv_timeout(std::time::Duration::from_secs(10))
            .expect("the match ended within 10 seconds");
        assert!(!matched);
    }

    #[test]
    fn matches_git_t3070_vectors() {
        // git's test-wildmatch.c drops `XXX` from an argument that starts with `XXX/`.
        let argument = |text: &'static str| {
            text.strip_prefix("XXX")
                .filter(|rest| rest.starts_with('/'))
                .unwrap_or(text)
        };
        let mut vectors = 0;
        let mut mismatches = Vec::new();
        let fixture = include_str!("../tests/fixtures/t3070-wildmatch.txt");
        for (index, line) in fixture.lines().enumerate() {
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let number = index + 1;
            let parts: Vec<&str> = line.split('\'').collect();
            assert!(
                parts.len() == 5 && parts[2] == " " && parts[4].is_empty(),
                "line {number}: {line}"
            );
            let answers: Vec<bool> = parts[0]
                .split_whitespace()
                .map(|answer| match answer {
                    "0" => false,
                    "1" => true,
                    _ => panic!("line {number}: {answer}"),
                })
                .collect();
            assert_eq!(answers.len(), 2, "line {number}: {line}");
            let (text, pattern) = (argument(parts[1]), argument(parts[3]));
            for (fold_case, expected) in [(false, answers[0]), (true, answers[1])] {
                if wildmatch(pattern.as_bytes(), text.as_bytes(), fold_case) != expected {
                    mismatches.push(format!(
                        "line {number}: '{text}' '{pattern}' folding {fold_case}, git: {expected}"
                    ));
                }
            }
            vectors += 1;
        }
        assert_eq!(vectors, 190);
        assert!(
            mismatches.is_empty(),
            "{} of {} checks differ from git:\n{}",
            mismatches.len(),
            vectors * 2,
            mismatches.join("\n")
        );
    }

    // git's wildmatch.c, ctype.c and sane-ctype.h where t3070 has no vector.
    #[test]
    fn follows_git_beyond_t3070() {
        let matches = |pattern: &str, text: &str, fold_case: bool| {
            wildmatch(pattern.as_bytes(), text.as_bytes(), fold_case)
        };
        for text in ["\t", "\n", "\r", " "] {
            assert!(matches("[[:space:]]", text, false), "{text:?}");
        }
        assert!(!matches("[[:space:]]", "\x0c", false));
        assert!(matches("[z-a]", "z", false));
        assert!(!matches("[z-a]", "m", false));
        assert!(!matches("[z-a]", "a", false));
        assert!(matches("**\\/x", "a/b/x", false));
        assert!(!matches("**\\/x", "x", false));
        assert!(!matches("a/**\\/b", "a/b", false));
        for text in ["a", ":", "["] {
            assert!(matches("[az[:]", text, false), "{text}");
        }
        assert!(!matches("[[:foo:]a]", "a", false));
        assert!(!matches("a\\", "a\\", false));
        assert!(!matches("a\\", "a", false));
        // Folding takes the text's letters, not a bracket's members or an escaped letter.
        assert!(!matches("[A]", "A", true));
        assert!(!matches("[A]", "a", true));
        assert!(!matches("\\A", "A", true));
        assert!(matches("[a]", "A", true));
        assert!(matches("\\a", "A", true));
        assert!(matches("[A-Z]", "a", true));
        assert!(matches("[A-z]", "_", true));
        assert!(!matches("[_-:]", "z", true));
    }

    #[test]
    fn skips_a_byte_order_mark() {
        let mut matcher = Matcher::new(false);
        matcher.push(Rules::parse("", b"\xEF\xBB\xBFa.log\n"));
        assert!(matcher.is_ignored("a.log", false));
        // Only the file's first line can start with one.
        matcher.push(Rules::parse("", "a.log\n\u{FEFF}b.log\n".as_bytes()));
        assert!(!matcher.is_ignored("b.log", false));
    }

    #[test]
    fn reads_a_line_up_to_a_nul() {
        assert!(ignored(&[("", "a.log \0x\n")], "a.log", false));
        assert!(!ignored(
            &[("", "*.txt\n!keep.txt\0z\n")],
            "keep.txt",
            false
        ));
        assert!(ignored(&[("", "b.c\0\r\n")], "b.c", false));
        assert!(!ignored(&[("", "d.c\r\0\n")], "d.c", false));
    }

    #[test]
    fn folds_case_when_the_guest_does() {
        let mut matcher = Matcher::new(true);
        matcher.push(Rules::parse("", b"Build/\n*.LOG"));
        assert!(matcher.is_ignored("build", true));
        assert!(matcher.is_ignored("x/a.log", false));
        assert!(!ignored(&[("", "*.LOG")], "a.log", false));
    }
}
