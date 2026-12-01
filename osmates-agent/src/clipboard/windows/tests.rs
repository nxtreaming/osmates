// As LocalSystem in a Windows guest with a user signed in, beside the agent's executable; they share one clipboard.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use osmates_agent::clipboard_formats;
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

use crate::helper::Resident;
use crate::identity::hex;
use crate::process::PROCESSES;
use crate::protocol::RpcError;

static SERIAL: Mutex<()> = Mutex::new(());

pub(crate) fn turn() -> MutexGuard<'static, ()> {
    SERIAL
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

// Top row red and green, bottom row blue and transparent, premultiplied.
const PIXELS: [u8; 16] = [
    0, 0, 128, 128, 0, 255, 0, 255, //
    255, 0, 0, 255, 0, 0, 0, 0,
];

fn start(script: &str) -> String {
    let script = format!("Add-Type -AssemblyName System.Windows.Forms; {script}");
    let params = serde_json::from_value(json!({
        "id": crate::process::test_id(),
        "argv": ["powershell.exe", "-NoProfile", "-STA", "-Command", script],
        "timeoutMs": 120_000,
        "desktop": true,
    }))
    .unwrap();
    PROCESSES.start(params).unwrap().process
}

fn release(process: String) {
    PROCESSES
        .release(serde_json::from_value(json!({ "process": process })).unwrap())
        .unwrap();
}

fn printed(process: &str, text: &str) {
    let deadline = Instant::now() + Duration::from_secs(60);
    let mut output = Vec::new();
    while !String::from_utf8_lossy(&output).contains(text) {
        assert!(
            Instant::now() < deadline,
            "the program never printed {text}"
        );
        let params = serde_json::from_value(json!({
            "process": process, "stream": "stdout", "offset": output.len(), "max": 65536, "waitMs": 1000,
        }))
        .unwrap();
        output.extend_from_slice(&PROCESSES.output(params).unwrap().1);
    }
}

// Runs PowerShell on the user's desktop and returns what it printed.
fn powershell(script: &str) -> String {
    let process = start(script);
    loop {
        let params =
            serde_json::from_value(json!({ "process": process, "waitMs": 10_000 })).unwrap();
        let status = serde_json::to_value(PROCESSES.wait(params).unwrap()).unwrap();
        if status["running"] == false {
            break;
        }
    }
    let mut output = Vec::new();
    loop {
        let params = serde_json::from_value(json!({
            "process": process, "stream": "stdout", "offset": output.len(), "max": 65536,
        }))
        .unwrap();
        let (chunk, data) = PROCESSES.output(params).unwrap();
        output.extend_from_slice(&data);
        if chunk.end {
            break;
        }
    }
    release(process);
    String::from_utf8_lossy(&output).trim().to_string()
}

fn call(
    method: &str,
    params: Value,
    data: &[u8],
    wait: Duration,
) -> Result<(Value, Vec<u8>), RpcError> {
    Resident::current()
        .unwrap()
        .call(method, params, data, wait)
}

fn watch(after: Option<u64>, wait_ms: u64) -> Value {
    call(
        "watch",
        json!({ "after": after, "waitMs": wait_ms }),
        &[],
        Duration::from_millis(wait_ms),
    )
    .unwrap()
    .0
}

fn read(sequence: u64, part: &str) -> Result<Vec<u8>, RpcError> {
    let mut bytes = Vec::new();
    loop {
        let params =
            json!({ "sequence": sequence, "part": part, "offset": bytes.len(), "length": 524288 });
        let (reply, data) = call("read", params, &[], Duration::ZERO)?;
        bytes.extend_from_slice(&data);
        if bytes.len() as u64 >= reply["total"].as_u64().unwrap() {
            return Ok(bytes);
        }
    }
}

fn set(params: Value, data: &[u8]) -> u64 {
    call("set", params, data, Duration::ZERO).unwrap().0["sequence"]
        .as_u64()
        .unwrap()
}

fn sequence(state: &Value) -> u64 {
    state["sequence"].as_u64().unwrap()
}

// PowerShell prints bytes as hex digits, which need no decoder.
fn bytes_from_hex(text: &str) -> Vec<u8> {
    let digits: Vec<u8> = text.bytes().filter(u8::is_ascii_hexdigit).collect();
    digits
        .chunks(2)
        .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
        .collect()
}

#[test]
fn the_helper_reports_a_change_on_an_idle_pipe() {
    let _turn = turn();
    let before = sequence(&watch(None, 0));
    let waiter = thread::spawn(move || {
        let state = watch(Some(before), 10_000);
        (state, Instant::now())
    });
    thread::sleep(Duration::from_millis(500));
    powershell("Set-Clipboard -Value 'from the guest'");
    let set_at = Instant::now();
    let (state, answered) = waiter.join().unwrap();
    assert!(
        answered.saturating_duration_since(set_at) < Duration::from_secs(1),
        "{state}"
    );
    assert_ne!(sequence(&state), before);
    assert_eq!(state["origin"], "guest");
}

#[test]
fn a_read_goes_on_while_a_wait_is_parked() {
    let _turn = turn();
    powershell("Set-Clipboard -Value 'parked'");
    let current = sequence(&watch(None, 0));
    let waiter = thread::spawn(move || watch(Some(current), 3000));
    thread::sleep(Duration::from_millis(200));
    let started = Instant::now();
    let text = read(current, "text").unwrap();
    assert!(started.elapsed() < Duration::from_millis(100));
    assert!(text.starts_with(b"parked"));
    assert_eq!(sequence(&waiter.join().unwrap()), current);
}

// .NET's SetDataObject with copy sets the clipboard, then flushes it, and fails when another program has it open.
#[test]
fn a_copy_that_flushes_is_not_held_up() {
    let _turn = turn();
    let watching = Arc::new(AtomicBool::new(true));
    let host = {
        let watching = Arc::clone(&watching);
        thread::spawn(move || {
            let mut after = sequence(&watch(None, 0));
            while watching.load(Ordering::Relaxed) {
                let state = watch(Some(after), 10_000);
                after = sequence(&state);
                if state["text"].is_object() {
                    let _ = read(after, "text");
                }
            }
        })
    };
    let failures = powershell(
        "$failures = 0; for ($i = 0; $i -lt 10; $i++) { \
         $o = New-Object Windows.Forms.DataObject; $o.SetData('UnicodeText', \"copy $i\"); \
         try { [Windows.Forms.Clipboard]::SetDataObject($o, $true) } catch { $failures++ }; \
         Start-Sleep -Milliseconds 400 }; $failures",
    );
    watching.store(false, Ordering::Relaxed);
    host.join().unwrap();
    assert_eq!(failures, "0");
}

#[test]
fn a_delayed_render_is_no_change() {
    let _turn = turn();
    let owner = start(
        "$o = New-Object Windows.Forms.DataObject; $o.SetData('UnicodeText', 'delayed'); \
         [Windows.Forms.Clipboard]::SetDataObject($o, $false); \
         $end = (Get-Date).AddSeconds(30); \
         while ((Get-Date) -lt $end) { [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 20 }",
    );
    thread::sleep(Duration::from_secs(3));
    let state = watch(None, 0);
    let first = read(sequence(&state), "text").unwrap();
    let second = read(sequence(&state), "text").unwrap();
    assert_eq!(
        (first.as_slice(), second.as_slice()),
        (&b"delayed"[..], &b"delayed"[..])
    );
    assert_eq!(sequence(&watch(None, 0)), sequence(&state));
    release(owner);
}

#[test]
fn set_marks_the_origin() {
    let _turn = turn();
    let host = set(
        json!({ "stage": 1, "text": { "offset": 0, "length": 4 }, "origin": "host" }),
        b"host",
    );
    let state = watch(None, 0);
    assert_eq!((sequence(&state), &state["origin"]), (host, &json!("host")));
    assert_eq!(read(host, "text").unwrap(), b"host");
    let mac = set(
        json!({ "stage": 1, "text": { "offset": 0, "length": 3 }, "origin": "mac" }),
        b"mac",
    );
    assert_eq!(watch(None, 0)["origin"], "mac");
    assert!(mac > host);
    powershell("Set-Clipboard -Value 'guest'");
    assert_eq!(watch(None, 0)["origin"], "guest");
}

// The holder stands in for the paste that opens the clipboard right after a set; a read back would fail.
#[test]
fn a_set_is_described_without_opening_the_clipboard() {
    let _turn = turn();
    let text = "pasted at once";
    let set = set(
        json!({ "stage": 1, "text": { "offset": 0, "length": text.len() }, "origin": "mac" }),
        text.as_bytes(),
    );
    let holder = start(
        "Add-Type -Namespace W -Name U -MemberDefinition \
         '[DllImport(\"user32.dll\")] public static extern bool OpenClipboard(System.IntPtr window);'; \
         if ([W.U]::OpenClipboard([IntPtr]::Zero)) { [Console]::WriteLine('open') }; Start-Sleep -Seconds 5",
    );
    printed(&holder, "open");
    let started = Instant::now();
    let state = watch(None, 0);
    let elapsed = started.elapsed();
    release(holder);
    assert!(elapsed < Duration::from_millis(500), "{elapsed:?}");
    assert_eq!(
        (sequence(&state), &state["origin"], &state["text"]["bytes"]),
        (set, &json!("mac"), &json!(text.len()))
    );
    assert_eq!(state["text"]["sha256"], hex(&Sha256::digest(text)));
}

#[test]
fn windows_reads_the_dibv5_the_helper_sets() {
    let _turn = turn();
    let png: Vec<u8> = [0x89, b'P', b'N', b'G', b'\r', b'\n', 0x1A, b'\n', 1, 2, 3].to_vec();
    let mut data = PIXELS.to_vec();
    data.extend_from_slice(&png);
    set(
        json!({
            "stage": 1, "image": { "offset": 0, "length": 16, "width": 2, "height": 2 },
            "png": { "offset": 16, "length": png.len() }, "origin": "mac",
        }),
        &data,
    );
    let hex = |format: &str| {
        bytes_from_hex(&powershell(&format!(
            "$s = [Windows.Forms.Clipboard]::GetDataObject().GetData('{format}'); \
             ($s.ToArray() | ForEach-Object {{ $_.ToString('x2') }}) -join ''"
        )))
    };
    assert_eq!(hex("PNG"), png);
    let dib = hex("DeviceIndependentBitmap");
    let layout = clipboard_formats::dib_layout(&dib).unwrap();
    let pixel = |x: usize, y: usize| {
        let row = if layout.top_down { y } else { 1 - y };
        let at = layout.offset + row * 8 + x * 4;
        [dib[at], dib[at + 1], dib[at + 2]]
    };
    assert_eq!(pixel(0, 0), [0, 0, 128]);
    assert_eq!(pixel(0, 1), [255, 0, 0]);
}

#[test]
fn the_helper_reads_a_dibv5_from_another_program() {
    let _turn = turn();
    let dib = clipboard_formats::dibv5_from_bgra(2, 2, &PIXELS);
    let digits: String = dib.iter().map(|byte| format!("{byte:02x}")).collect();
    powershell(&format!(
        "$h = '{digits}'; $b = [byte[]]::new($h.Length / 2); \
         for ($i = 0; $i -lt $b.Length; $i++) {{ $b[$i] = [Convert]::ToByte($h.Substring($i * 2, 2), 16) }}; \
         $f = [Windows.Forms.DataFormats]::GetFormat(17).Name; \
         $o = New-Object Windows.Forms.DataObject; $o.SetData($f, $false, (New-Object IO.MemoryStream(,$b))); \
         [Windows.Forms.Clipboard]::SetDataObject($o, $true)"
    ));
    let state = watch(None, 0);
    assert_eq!(
        (
            state["image"]["width"].as_u64(),
            state["image"]["height"].as_u64()
        ),
        (Some(2), Some(2))
    );
    assert_eq!(read(sequence(&state), "image").unwrap(), PIXELS);
}

#[test]
fn files_round_trip_with_unicode_names() {
    let _turn = turn();
    let folder = watch(None, 0)["folder"].as_str().unwrap().to_string();
    let names = ["Xin chào.txt", "😀 ảnh.txt"];
    let paths: Vec<String> = names
        .iter()
        .map(|name| format!("{folder}\\round-trip\\{name}"))
        .collect();
    let quoted: Vec<String> = paths.iter().map(|path| format!("'{path}'")).collect();
    powershell(&format!(
        "New-Item -ItemType Directory -Force '{folder}\\round-trip' | Out-Null; \
         foreach ($p in @({})) {{ Set-Content -LiteralPath $p -Value 'x' }}",
        quoted.join(",")
    ));
    set(json!({ "files": paths, "origin": "mac" }), &[]);
    let listed = powershell(
        "[Console]::OutputEncoding = [Text.Encoding]::UTF8; \
         (Get-Clipboard -Format FileDropList | ForEach-Object { $_.FullName }) -join '|'; \
         [Windows.Forms.Clipboard]::GetDataObject().GetData('Preferred DropEffect').ReadByte()",
    );
    assert_eq!(listed, format!("{}\r\n1", paths.join("|")));

    powershell(&format!(
        "Set-Clipboard -LiteralPath @({})",
        quoted.join(",")
    ));
    let state = watch(None, 0);
    assert_eq!(state["origin"], "guest");
    assert_eq!(state["files"]["count"], 2);
    assert!(state["files"]["digest"].is_string());
    assert!(state["text"].is_null() && state["image"].is_null());
    let list = String::from_utf8(read(sequence(&state), "files").unwrap()).unwrap();
    assert_eq!(list.split('\n').collect::<Vec<_>>(), paths);
}

#[test]
fn host_content_stays_out_of_the_cloud() {
    let _turn = turn();
    let marks = || {
        powershell(
            "$d = [Windows.Forms.Clipboard]::GetDataObject(); \
             $c = ($d.GetData('CanUploadToCloudClipboard').ToArray() | ForEach-Object { $_.ToString('x2') }) -join ''; \
             \"$c $($d.GetDataPresent('ExcludeClipboardContentFromMonitorProcessing'))\"",
        )
    };
    let text = json!({ "offset": 0, "length": 1 });
    set(json!({ "stage": 1, "text": text, "origin": "host" }), b"a");
    assert_eq!(marks(), "00000000 False");
    set(
        json!({ "stage": 1, "text": text, "origin": "mac", "concealed": true }),
        b"b",
    );
    assert_eq!(marks(), "00000000 True");
    assert_eq!(watch(None, 0)["concealed"], true);
}

#[test]
fn content_kept_out_of_the_history_is_concealed() {
    let _turn = turn();
    powershell(
        "$o = New-Object Windows.Forms.DataObject; $o.SetData('UnicodeText', 'a token'); \
         $o.SetData('CanIncludeInClipboardHistory', $false, (New-Object IO.MemoryStream(,[byte[]](0, 0, 0, 0)))); \
         [Windows.Forms.Clipboard]::SetDataObject($o, $true)",
    );
    let state = watch(None, 0);
    assert_eq!(
        (&state["origin"], &state["concealed"]),
        (&json!("guest"), &json!(true))
    );
    powershell("Set-Clipboard -Value 'plain'");
    assert_eq!(watch(None, 0)["concealed"], false);
}

// Only folders of the staging folder go, and only when the new files are all in one of them.
#[test]
fn a_set_of_files_prunes_older_staging_folders() {
    let _turn = turn();
    let folder = watch(None, 0)["folder"].as_str().unwrap().to_string();
    let elsewhere = format!("{folder}-elsewhere");
    for name in [r"prune-a\x.txt", r"prune-b\y.txt", r"prune-c\z.txt"] {
        powershell(&format!(
            "New-Item -ItemType File -Force '{folder}\\{name}' | Out-Null"
        ));
    }
    powershell(&format!(
        "New-Item -ItemType File -Force '{elsewhere}\\w.txt' | Out-Null"
    ));
    let exists = |path: &str| std::path::Path::new(path).exists();

    set(
        json!({ "files": [format!("{elsewhere}\\w.txt")], "origin": "mac" }),
        &[],
    );
    let both = [
        format!(r"{folder}\prune-a\x.txt"),
        format!(r"{folder}\prune-b\y.txt"),
    ];
    set(json!({ "files": both, "origin": "mac" }), &[]);
    assert!(exists(&format!(r"{folder}\prune-a")) && exists(&format!(r"{folder}\prune-c")));

    set(
        json!({ "files": [format!(r"{folder}\prune-b\y.txt")], "origin": "mac" }),
        &[],
    );
    assert!(exists(&format!(r"{folder}\prune-b\y.txt")));
    assert!(!exists(&format!(r"{folder}\prune-a")) && !exists(&format!(r"{folder}\prune-c")));
    assert!(
        exists(&format!(r"{elsewhere}\w.txt")),
        "nothing outside the staging folder goes"
    );
    let _ = std::fs::remove_dir_all(&elsewhere);
}

// Past MAX_PATH, which FindFirstFileW takes only as a \\?\ path.
#[test]
fn the_walk_goes_past_max_path() {
    let _turn = turn();
    let folder = watch(None, 0)["folder"].as_str().unwrap().to_string();
    let top = format!(r"{folder}\deep");
    let deep = format!(r"{top}\{}", vec!["d".repeat(60); 6].join(r"\"));
    powershell(&format!(
        "[IO.Directory]::CreateDirectory('\\\\?\\{deep}') | Out-Null; \
         [IO.File]::WriteAllText('\\\\?\\{deep}\\f.txt', 'x'); \
         Set-Clipboard -LiteralPath '{top}'"
    ));
    let state = watch(None, 0);
    assert_eq!(state["files"]["count"], 8, "{state}");
    assert!(state["files"]["digest"].is_string(), "{state}");
    let _ = std::fs::remove_dir_all(format!(r"\\?\{top}"));
}

#[test]
fn a_read_stops_at_its_deadline() {
    let _turn = turn();
    let owner = start(
        "Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition '\
         public class Late : System.Windows.Forms.DataObject { \
         public override object GetData(string format, bool convert) { System.Threading.Thread.Sleep(60000); return \"late\"; } \
         public override string[] GetFormats(bool convert) { return new[] { \"UnicodeText\" }; } \
         public override bool GetDataPresent(string format, bool convert) { return format == \"UnicodeText\"; } }'; \
         [Windows.Forms.Clipboard]::SetDataObject((New-Object Late), $false); \
         $end = (Get-Date).AddSeconds(60); \
         while ((Get-Date) -lt $end) { [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 20 }",
    );
    thread::sleep(Duration::from_secs(5));
    let started = Instant::now();
    let error = call("watch", json!({}), &[], Duration::ZERO).unwrap_err();
    let elapsed = started.elapsed();
    assert_eq!(error.code, RpcError::SYSTEM_ERROR);
    assert!(
        (Duration::from_secs(9)..Duration::from_secs(20)).contains(&elapsed),
        "{elapsed:?}"
    );
    release(owner);
    powershell("Set-Clipboard -Value 'after'");
    assert!(
        read(sequence(&watch(None, 0)), "text")
            .unwrap()
            .starts_with(b"after")
    );
}
