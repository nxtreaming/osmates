use crate::protocol::RpcError;

// How argv[0] names the program, which decides how `create` resolves it.
#[derive(Debug, PartialEq)]
pub enum Lookup {
    // A path from a drive's root or a share, kept as given.
    Absolute(String),
    // A path with a folder, a drive or a leading separator, taken from the working directory.
    WorkingDir(String),
    // A bare name, found with SearchPathW.
    Search(String),
}

pub fn classify(program: &str) -> Lookup {
    if is_absolute(program) {
        Lookup::Absolute(program.to_string())
    } else if program.contains(['\\', '/']) || drive(program).is_some() {
        Lookup::WorkingDir(program.to_string())
    } else {
        Lookup::Search(program.to_string())
    }
}

// `C:\x`, `\\server\share\x` or `\\?\C:\x`; `\x` and `C:x` depend on a current drive or folder.
fn is_absolute(path: &str) -> bool {
    let separator = |byte: &u8| matches!(byte, b'\\' | b'/');
    match path.as_bytes() {
        [first, second, ..] if separator(first) && separator(second) => true,
        [drive, b':', next, ..] => drive.is_ascii_alphabetic() && separator(next),
        _ => false,
    }
}

fn drive(path: &str) -> Option<char> {
    match path.as_bytes() {
        [drive, b':', ..] if drive.is_ascii_alphabetic() => Some(*drive as char),
        _ => None,
    }
}

// A relative path joined to the working directory, never to a current folder of the agent's: `C:x` only on the
// working directory's drive, and `\x` on its drive or share.
pub fn in_working_dir(path: &str, cwd: &str) -> Result<String, RpcError> {
    let cwd = cwd.trim_end_matches(['\\', '/']);
    if let Some(letter) = drive(path) {
        return match drive(cwd) {
            Some(own) if own.eq_ignore_ascii_case(&letter) => Ok(format!("{cwd}\\{}", &path[2..])),
            _ => Err(RpcError::invalid_params(format!(
                "{path} is relative to the current folder of drive {letter}:, which is not the working \
                 directory's drive; give its full path"
            ))),
        };
    }
    if path.starts_with(['\\', '/']) {
        return root(cwd)
            .map(|root| format!("{root}{path}"))
            .ok_or_else(|| {
                RpcError::invalid_params(format!(
                    "{path} needs a working directory on a drive or a share; give its full path"
                ))
            });
    }
    Ok(format!("{cwd}\\{path}"))
}

fn root(cwd: &str) -> Option<String> {
    if drive(cwd).is_some() {
        return Some(cwd[..2].to_string());
    }
    let mut parts = cwd.strip_prefix("\\\\")?.split(['\\', '/']);
    let (server, share) = (parts.next()?, parts.next()?);
    (!server.is_empty() && !share.is_empty()).then(|| format!("\\\\{server}\\{share}"))
}

// SearchPathW's path string: the request's PATH, then the system folder, then the Windows folder.
pub fn search_path(path: Option<&str>, system: &str, windows: &str) -> String {
    [path.unwrap_or(""), system, windows]
        .into_iter()
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>()
        .join(";")
}

// A batch file is run through `cmd.exe /c`, not created directly, so CreateProcessW never applies cmd's own parsing.
pub fn refuse_batch(resolved: &str) -> Result<(), RpcError> {
    let trimmed = resolved.trim_end_matches(['.', ' ']);
    let name = trimmed.rsplit(['\\', '/']).next().unwrap_or(trimmed);
    let batch = name.rsplit_once('.').is_some_and(|(_, extension)| {
        extension.eq_ignore_ascii_case("bat") || extension.eq_ignore_ascii_case("cmd")
    });
    if batch {
        return Err(RpcError::invalid_params(
            "run batch files through cmd.exe /c",
        ));
    }
    Ok(())
}

// The command line the C runtime parses back into argv. argv[0] is always quoted, and the rest follow the rules of
// Microsoft's "Parsing C++ command-line arguments".
pub fn command_line(argv: &[String]) -> Result<Vec<u16>, RpcError> {
    let mut line: Vec<u16> = Vec::new();
    let program = &argv[0];
    if program.contains('"') {
        return Err(RpcError::invalid_params(
            "a program's name cannot contain a quote",
        ));
    }
    if program.contains('\0') {
        return Err(nul_error(program));
    }
    line.push(b'"' as u16);
    line.extend(program.encode_utf16());
    line.push(b'"' as u16);
    for argument in &argv[1..] {
        line.push(b' ' as u16);
        append(&mut line, argument)?;
    }
    line.push(0);
    Ok(line)
}

fn append(line: &mut Vec<u16>, argument: &str) -> Result<(), RpcError> {
    if argument.contains('\0') {
        return Err(nul_error(argument));
    }
    let quote = argument.is_empty() || argument.contains([' ', '\t']);
    if quote {
        line.push(b'"' as u16);
    }
    let mut backslashes = 0;
    for unit in argument.encode_utf16() {
        if unit == b'\\' as u16 {
            backslashes += 1;
        } else {
            if unit == b'"' as u16 {
                line.extend(std::iter::repeat_n(b'\\' as u16, backslashes + 1));
            }
            backslashes = 0;
        }
        line.push(unit);
    }
    if quote {
        line.extend(std::iter::repeat_n(b'\\' as u16, backslashes));
        line.push(b'"' as u16);
    }
    Ok(())
}

fn nul_error(text: &str) -> RpcError {
    RpcError::invalid_params(format!(
        "\"{}\" contains a NUL character",
        text.replace('\0', "\\0")
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(argv: &[&str]) -> Result<String, RpcError> {
        let argv: Vec<String> = argv.iter().map(|argument| argument.to_string()).collect();
        command_line(&argv).map(|line| String::from_utf16(&line[..line.len() - 1]).unwrap())
    }

    #[test]
    fn quotes_as_the_c_runtime_parses() {
        assert_eq!(line(&["prog"]).unwrap(), "\"prog\"");
        assert_eq!(line(&["prog", "a b"]).unwrap(), "\"prog\" \"a b\"");
        assert_eq!(line(&["prog", "plain"]).unwrap(), "\"prog\" plain");
        assert_eq!(line(&["prog", ""]).unwrap(), "\"prog\" \"\"");
        assert_eq!(line(&["prog", "a\"b"]).unwrap(), "\"prog\" a\\\"b");
        assert_eq!(
            line(&["prog", "with \"quote"]).unwrap(),
            "\"prog\" \"with \\\"quote\""
        );
        // A trailing backslash before the closing quote is doubled.
        assert_eq!(line(&["prog", "ends\\"]).unwrap(), "\"prog\" ends\\");
        assert_eq!(line(&["prog", "a b\\"]).unwrap(), "\"prog\" \"a b\\\\\"");
        assert_eq!(
            line(&["prog", "a\\\\\"b"]).unwrap(),
            "\"prog\" a\\\\\\\\\\\"b"
        );

        assert_eq!(line(&["a\"b"]).unwrap_err().code, RpcError::INVALID_PARAMS);
        assert_eq!(
            line(&["prog", "a\0b"]).unwrap_err().code,
            RpcError::INVALID_PARAMS
        );
    }

    #[test]
    fn classifies_programs_and_refuses_batch_files() {
        assert_eq!(
            classify("C:\\x\\y.exe"),
            Lookup::Absolute("C:\\x\\y.exe".into())
        );
        assert_eq!(
            classify("\\\\host\\share\\y.exe"),
            Lookup::Absolute("\\\\host\\share\\y.exe".into())
        );
        assert_eq!(
            classify("bin\\y.exe"),
            Lookup::WorkingDir("bin\\y.exe".into())
        );
        assert_eq!(classify("C:y.exe"), Lookup::WorkingDir("C:y.exe".into()));
        assert_eq!(
            classify("\\tools\\y.exe"),
            Lookup::WorkingDir("\\tools\\y.exe".into())
        );
        assert_eq!(classify("y"), Lookup::Search("y".into()));
        assert_eq!(classify("y.exe"), Lookup::Search("y.exe".into()));

        for (path, cwd, joined) in [
            ("bin\\y.exe", "C:\\work", "C:\\work\\bin\\y.exe"),
            ("bin\\y.exe", "C:\\", "C:\\bin\\y.exe"),
            ("C:y.exe", "C:\\work\\", "C:\\work\\y.exe"),
            ("c:y.exe", "C:\\work", "C:\\work\\y.exe"),
            ("\\tools\\y.exe", "D:\\work", "D:\\tools\\y.exe"),
            (
                "\\tools\\y.exe",
                "\\\\host\\share\\work",
                "\\\\host\\share\\tools\\y.exe",
            ),
        ] {
            assert_eq!(
                in_working_dir(path, cwd).unwrap(),
                joined,
                "{path} in {cwd}"
            );
        }
        for (path, cwd) in [("D:y.exe", "C:\\work"), ("\\y.exe", "\\\\host")] {
            assert_eq!(
                in_working_dir(path, cwd).unwrap_err().code,
                RpcError::INVALID_PARAMS,
                "{path} in {cwd}"
            );
        }

        assert_eq!(
            search_path(Some("C:\\p"), "C:\\Windows\\System32", "C:\\Windows"),
            "C:\\p;C:\\Windows\\System32;C:\\Windows"
        );
        assert_eq!(
            search_path(None, "C:\\Windows\\System32", "C:\\Windows"),
            "C:\\Windows\\System32;C:\\Windows"
        );

        for name in [
            "C:\\x.bat",
            "x.BAT",
            "x.bat.",
            "x.cmd",
            "x.cmd...",
            "x.Cmd . ",
        ] {
            assert_eq!(
                refuse_batch(name).unwrap_err().code,
                RpcError::INVALID_PARAMS,
                "{name}"
            );
        }
        for name in ["C:\\x.exe", "x.com", "x", "batch\\x.exe"] {
            assert!(refuse_batch(name).is_ok(), "{name}");
        }
    }
}
