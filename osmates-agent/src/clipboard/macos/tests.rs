use std::sync::{Arc, Mutex};

use super::*;

// A pasteboard in memory: the tests never touch the Mac's, which is the person's.
#[derive(Default)]
pub(crate) struct Board {
    pub count: i64,
    pub contents: Option<Contents>,
    pub reads: usize,
    pub puts: Vec<Written>,
    // A program's copy that lands while the helper reads, once.
    pub copy_during_read: Option<Contents>,
    pub broken: Option<RpcError>,
}

// What a put wrote.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Written {
    pub origin: Origin,
    pub concealed: bool,
    pub text: Option<Vec<u8>>,
    pub png: Option<Vec<u8>>,
    pub pixels: Option<Vec<u8>>,
    pub files: Option<Vec<String>>,
}

impl Board {
    // Another program's copy.
    pub fn copy(&mut self, contents: Contents) {
        self.count += 1;
        self.contents = Some(contents);
    }
}

#[derive(Clone, Default)]
pub(crate) struct FakePasteboard(pub Arc<Mutex<Board>>);

impl Pasteboard for FakePasteboard {
    fn change_count(&mut self) -> Result<i64, RpcError> {
        Ok(self.0.lock().unwrap().count)
    }

    fn contents(&mut self) -> Result<Contents, RpcError> {
        let mut board = self.0.lock().unwrap();
        board.reads += 1;
        let contents = board.contents.clone().unwrap_or_else(|| guest(None));
        if let Some(copy) = board.copy_during_read.take() {
            board.copy(copy);
        }
        Ok(contents)
    }

    fn put(&mut self, put: &Put<'_>) -> Result<i64, RpcError> {
        let mut board = self.0.lock().unwrap();
        if let Some(error) = board.broken.clone() {
            return Err(error);
        }
        board.count += 1;
        board.puts.push(Written {
            origin: put.origin,
            concealed: put.concealed,
            text: put.text.map(<[u8]>::to_vec),
            png: put.png.map(<[u8]>::to_vec),
            pixels: put.image.map(|image| image.bgra.to_vec()),
            files: put.files.map(<[String]>::to_vec),
        });
        board.contents = None;
        Ok(board.count)
    }
}

pub(crate) fn guest(text: Option<&str>) -> Contents {
    Contents {
        origin: Origin::Guest,
        concealed: false,
        text: text.map(|text| Text::Bytes(text.as_bytes().to_vec())),
        image: None,
        files: None,
    }
}

fn scratch(name: &str) -> PathBuf {
    let folder =
        std::env::temp_dir().join(format!("osmates-pasteboard-{}-{name}", std::process::id()));
    let _ = fs::remove_dir_all(&folder);
    fs::create_dir_all(&folder).unwrap();
    folder
}

fn service(name: &str) -> (Service, Arc<Mutex<Board>>, PathBuf) {
    let board = FakePasteboard::default();
    let shared = Arc::clone(&board.0);
    let folder = scratch(name);
    (
        Service::new(Box::new(board), folder.clone()),
        shared,
        folder,
    )
}

fn sha256(bytes: &[u8]) -> String {
    hex(&Sha256::digest(bytes))
}

fn read(service: &mut Service, part: Part, sequence: u64) -> Result<Vec<u8>, RpcError> {
    let (answer, bytes) = service.read(&ReadParams {
        sequence,
        part,
        offset: 0,
        length: super::super::MAX_CHUNK,
    })?;
    assert_eq!(answer["total"], json!(bytes.len()));
    assert_eq!(answer["sha256"], json!(sha256(&bytes)));
    Ok(bytes)
}

fn set(json: Value) -> SetParams {
    serde_json::from_value(json).unwrap()
}

#[test]
fn another_programs_copy_is_a_new_sequence_with_its_parts() {
    let (mut service, board, folder) = service("copy");
    board.lock().unwrap().copy(guest(Some("Xin chào")));
    assert!(service.notice());
    let state = service.describe().unwrap();
    let sequence = state["sequence"].as_u64().unwrap();
    assert!(sequence < 1 << 53);
    assert_eq!(state["origin"], json!("guest"));
    assert_eq!(state["concealed"], json!(false));
    assert_eq!(
        state["text"],
        json!({ "bytes": 9, "sha256": sha256("Xin chào".as_bytes()) })
    );
    assert_eq!(state["folder"], json!(folder.to_string_lossy()));
    assert_eq!(
        read(&mut service, Part::Text, sequence).unwrap(),
        "Xin chào".as_bytes()
    );

    let bgra = [1, 2, 3, 255].repeat(6);
    board.lock().unwrap().copy(Contents {
        origin: Origin::Guest,
        concealed: true,
        text: None,
        image: Some(Picture::Pixels {
            width: 3,
            height: 2,
            bgra: bgra.clone(),
        }),
        files: None,
    });
    let state = service.describe().unwrap();
    assert_eq!(state["sequence"].as_u64(), Some(sequence + 1));
    assert_eq!(state["concealed"], json!(true));
    assert_eq!(
        state["image"],
        json!({ "width": 3, "height": 2, "sha256": sha256(&bgra) })
    );
    assert!(state.get("text").is_none());
    assert_eq!(
        read(&mut service, Part::Text, sequence).unwrap_err().code,
        RpcError::CLIPBOARD_CHANGED
    );
    assert_eq!(read(&mut service, Part::Image, sequence + 1).unwrap(), bgra);
    assert_eq!(
        read(&mut service, Part::Text, sequence + 1)
            .unwrap_err()
            .code,
        RpcError::INVALID_PARAMS
    );
    assert_eq!(board.lock().unwrap().reads, 2, "each sequence is read once");
}

#[test]
fn a_set_is_described_from_its_bytes_and_never_read_back() {
    let (mut service, board, _) = service("set");
    let bgra = [9, 8, 7, 255].repeat(2);
    let png = [0x89, b'P', b'N', b'G', 0, 0, 0, 0];
    let mut data = "Mật khẩu".as_bytes().to_vec();
    let text_length = data.len() as u64;
    data.extend_from_slice(&bgra);
    data.extend_from_slice(&png);
    let answer = service
        .set(
            &set(json!({
                "stage": 1, "text": { "offset": 0, "length": text_length },
                "image": { "offset": text_length, "length": 8, "width": 2, "height": 1 },
                "png": { "offset": text_length + 8, "length": 8 },
                "origin": "mac", "concealed": true
            })),
            &data,
        )
        .unwrap();
    let state = service.describe().unwrap();
    assert_eq!(answer["sequence"], state["sequence"]);
    assert_eq!(
        (&state["origin"], &state["concealed"]),
        (&json!("mac"), &json!(true))
    );
    assert_eq!(
        state["text"]["sha256"],
        json!(sha256("Mật khẩu".as_bytes()))
    );
    assert_eq!(state["image"]["sha256"], json!(sha256(&bgra)));
    let board = board.lock().unwrap();
    assert_eq!(board.reads, 0);
    assert_eq!(
        board.puts,
        [Written {
            origin: Origin::Mac,
            concealed: true,
            text: Some("Mật khẩu".as_bytes().to_vec()),
            png: Some(png.to_vec()),
            pixels: Some(bgra),
            files: None,
        }]
    );
}

#[test]
fn an_empty_set_clears_and_keeps_its_origin() {
    let (mut service, board, _) = service("clear");
    board.lock().unwrap().copy(guest(Some("old")));
    service.set(&set(json!({ "origin": "host" })), &[]).unwrap();
    let state = service.describe().unwrap();
    assert_eq!(state["origin"], json!("host"));
    assert!(state.get("text").is_none());
    let put = &board.lock().unwrap().puts[0];
    assert_eq!((put.text.as_ref(), put.files.as_ref()), (None, None));
}

#[test]
fn a_set_that_fails_leaves_no_description_of_it() {
    let (mut service, board, _) = service("broken");
    board.lock().unwrap().copy(guest(Some("before")));
    let before = service.describe().unwrap()["sequence"].as_u64().unwrap();
    board.lock().unwrap().broken = Some(RpcError::new(RpcError::SYSTEM_ERROR, "no pboard"));
    let error = service
        .set(&set(json!({ "origin": "host" })), &[])
        .unwrap_err();
    assert_eq!(error.message, "no pboard");
    let state = service.describe().unwrap();
    assert_ne!(state["sequence"].as_u64(), Some(before));
    assert_eq!(state["origin"], json!("guest"));
}

#[test]
fn a_set_refuses_text_that_is_not_utf8_and_ranges_past_its_bytes() {
    let (mut service, board, _) = service("refused");
    let text = set(json!({ "stage": 1, "text": { "offset": 0, "length": 2 }, "origin": "host" }));
    assert_eq!(
        service.set(&text, &[0xFF, 0xFE]).unwrap_err().code,
        RpcError::INVALID_PARAMS
    );
    assert_eq!(
        service.set(&text, b"a").unwrap_err().code,
        RpcError::INVALID_PARAMS
    );
    assert!(board.lock().unwrap().puts.is_empty());
}

#[test]
fn files_are_walked_and_listed_one_a_line() {
    let (mut service, board, folder) = service("files");
    let photos = folder.join("Ảnh");
    fs::create_dir_all(photos.join("deep")).unwrap();
    fs::write(photos.join("deep").join("a.png"), [0u8; 10]).unwrap();
    fs::write(folder.join("Ghi chú.txt"), "note").unwrap();
    std::os::unix::fs::symlink("/etc/hosts", photos.join("link")).unwrap();
    let paths = vec![folder.join("Ghi chú.txt"), photos.clone()];
    board.lock().unwrap().copy(Contents {
        files: Some(paths.clone()),
        ..guest(Some("the names as text"))
    });
    let state = service.describe().unwrap();
    assert!(state.get("text").is_none(), "files leave their text out");
    assert_eq!(state["files"]["count"], json!(5));
    assert_eq!(state["files"]["bytes"], json!(14));
    assert!(state["files"]["digest"].is_string());
    let sequence = state["sequence"].as_u64().unwrap();
    let list = read(&mut service, Part::Files, sequence).unwrap();
    assert_eq!(
        String::from_utf8(list).unwrap(),
        format!("{}\n{}", paths[0].display(), paths[1].display())
    );

    for odd in [folder.join("a\nb"), PathBuf::from("relative")] {
        board.lock().unwrap().copy(Contents {
            files: Some(vec![odd.clone()]),
            ..guest(None)
        });
        let state = service.describe().unwrap();
        assert!(state["files"]["digest"].is_null(), "{odd:?}");
        let sequence = state["sequence"].as_u64().unwrap();
        assert_eq!(
            read(&mut service, Part::Files, sequence).unwrap_err().code,
            RpcError::INVALID_PARAMS
        );
    }
}

#[test]
fn text_past_the_limit_is_measured_without_a_digest() {
    let (mut service, board, _) = service("large");
    board.lock().unwrap().copy(Contents {
        text: Some(Text::TooLarge(MAX_TEXT + 1)),
        image: Some(Picture::TooLarge {
            width: 20000,
            height: 1,
        }),
        ..guest(None)
    });
    let state = service.describe().unwrap();
    assert_eq!(
        state["text"],
        json!({ "bytes": MAX_TEXT + 1, "sha256": null })
    );
    assert_eq!(
        state["image"],
        json!({ "width": 20000, "height": 1, "sha256": null })
    );
}

#[test]
fn a_copy_while_the_helper_reads_is_read_again() {
    let (mut service, board, _) = service("race");
    {
        let mut board = board.lock().unwrap();
        board.copy(guest(Some("first")));
        board.copy_during_read = Some(guest(Some("second")));
    }
    let state = service.describe().unwrap();
    assert_eq!(state["text"]["sha256"], json!(sha256(b"second")));
    assert_eq!(board.lock().unwrap().reads, 2);
}

#[test]
fn a_set_of_files_prunes_older_staging_folders() {
    let (mut service, _, folder) = service("prune");
    for name in ["old1", "old2", "new"] {
        fs::create_dir_all(folder.join(name)).unwrap();
        fs::write(folder.join(name).join("a.txt"), name).unwrap();
    }
    let path = folder
        .join("new")
        .join("a.txt")
        .to_string_lossy()
        .into_owned();
    service
        .set(&set(json!({ "files": [path], "origin": "mac" })), &[])
        .unwrap();
    let mut left: Vec<String> = fs::read_dir(&folder)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    left.sort();
    assert_eq!(left, ["new"]);
    let state = service.describe().unwrap();
    assert_eq!(state["files"]["count"], json!(1));
}

#[test]
fn the_staging_folder_is_in_the_users_temporary_folder() {
    let folder = staging_folder().unwrap();
    assert!(folder.ends_with("OSMates Clipboard"));
    assert!(folder.is_dir());
    assert!(folder.starts_with(user_temporary_folder().unwrap()));
}
