use super::*;
use serde_json::{Value, json};
use std::{
    fs,
    sync::atomic::{AtomicU64, Ordering},
};

struct Fixture {
    root: PathBuf,
    source: PathBuf,
    db: Registry,
}

impl Fixture {
    fn new() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let temp = env::temp_dir();
        #[cfg(unix)]
        let temp = temp.canonicalize().unwrap();
        // One name per PID and test, plus an atomic counter. Cargo reuses a
        // PID after a test binary exits, so the name alone can already exist.
        // Retry a create that raced an old directory still being removed; a
        // live test never removes a directory it is still using.
        let root = loop {
            let candidate = temp.join(format!(
                "pz-voice-test-{}-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            ));
            match fs::create_dir(&candidate) {
                Ok(()) => break candidate,
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                    std::thread::sleep(std::time::Duration::from_millis(10));
                    continue;
                }
                Err(e) => panic!("cannot create voice test directory: {e}"),
            }
        };
        let source = root.join("models.json");
        let db = Registry::new(root.join("cache"), root.join("bin")).unwrap();
        Self { root, source, db }
    }

    fn publish(&self, id: &str, data: &[u8]) {
        let mut model = self.db.seed.models[1].clone();
        model.id = id.into();
        model.name = "Custom English".into();
        for (asset, bytes) in model.assets.iter_mut().zip([data, b"pieces"]) {
            asset.url = format!("{}.bin", asset.role);
            asset.bytes = bytes.len() as u64;
            asset.sha256 = digest(bytes).unwrap();
            fs::write(self.root.join(&asset.url), bytes).unwrap();
        }
        let catalog = json!({"version":1, "models":[model]});
        fs::write(&self.source, catalog.to_string()).unwrap();
    }

    fn import(&self) -> Result<String> {
        self.db
            .command(&["registry".into(), self.source.to_str().unwrap().into()])
    }

    fn reopen(&self) -> Registry {
        Registry::new(self.db.home.clone(), self.db.bundle.clone()).unwrap()
    }

    fn selected(&self) -> Result<Selected> {
        let db = self.reopen();
        db.load(&db.active("stt")?, false)
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.root).unwrap();
    }
}

#[test]
fn offline_mode_accepts_only_local_sources_and_assets() {
    let mut f = Fixture::new();
    f.db.offline = true;
    f.publish("saved", b"local weights");
    f.import().unwrap();
    f.db.command(&["refresh".into()]).unwrap();
    f.db.select("saved", true, None).unwrap();
    assert_eq!(f.selected().unwrap().assets["acoustic"], b"local weights");
    assert_eq!(
        f.db.import(Some("https://example.org/catalog.json"))
            .unwrap_err(),
        "offline: voice registry downloads are off"
    );
    let mut catalog: Value = serde_json::from_slice(&fs::read(&f.source).unwrap()).unwrap();
    let model = &mut catalog["models"][0];
    model["id"] = json!("remote");
    model["assets"][0]["url"] = json!("https://example.org/other.bin");
    model["assets"][0]["sha256"] = json!(digest(b"other").unwrap());
    fs::write(&f.source, catalog.to_string()).unwrap();
    f.import().unwrap();
    assert_eq!(
        f.db.select("remote", true, None).unwrap_err(),
        "offline: voice downloads are off"
    );
    assert_eq!(f.selected().unwrap().id, "saved");
}

#[test]
fn offline_list_and_use_never_install_missing_files() {
    let f = Fixture::new();
    let list = f.db.list().unwrap();
    assert!(list.contains("stt\tmiskal-en\tavailable\t7751628\t"));
    assert!(list.contains("tts\tsystem\tactive\t0\t"));
    assert!(
        list.lines()
            .all(|row| row.split('\t').count() == 7 && row.len() <= 220)
    );
    assert!(!f.db.home.exists());
    assert!(f.db.select("chotu-heart", false, None).is_err());
    assert!(f.db.select("miskal-en", false, None).is_err());
    assert!(!f.db.home.join("stt.json").exists());
    assert!(!f.db.home.join("tts.json").exists());
    assert_eq!(fs::read_dir(&f.db.home).unwrap().count(), 1); // empty lock file only
}

#[test]
fn refresh_keeps_the_active_revision_until_explicit_install() {
    let f = Fixture::new();
    f.publish("english", b"first");
    f.import().unwrap();
    assert!(f.db.select("english", false, None).is_err());
    f.db.select("english", true, None).unwrap();
    f.publish("english", b"later");
    f.reopen().command(&["refresh".into()]).unwrap();
    assert!(f.db.list().unwrap().contains("english\tupdate\t"));
    assert_eq!(f.selected().unwrap().assets["acoustic"], b"first");
    assert!(f.db.select("english", false, None).is_err());
    f.db.select("english", true, None).unwrap();
    assert_eq!(f.selected().unwrap().assets["acoustic"], b"later");
    f.publish("different", b"other");
    f.import().unwrap();
    fs::remove_file(&f.source).unwrap();
    assert!(f.db.command(&["refresh".into()]).is_err());
    assert!(f.db.list().unwrap().contains("english\tactive\t"));
    f.db.import(Some("default")).unwrap();
    assert_eq!(f.selected().unwrap().assets["acoustic"], b"later");
    f.db.reset(Some("tts")).unwrap();
    assert_eq!(f.selected().unwrap().id, "english");
    f.db.reset(None).unwrap();
    assert_eq!(f.reopen().active("stt").unwrap().model.id, "miskal-en");
}

#[test]
fn corrupt_or_missing_cache_requires_repair_and_never_changes_loaded_bytes() {
    let f = Fixture::new();
    f.publish("test", b"model");
    f.import().unwrap();
    f.db.select("test", true, None).unwrap();
    let path = f.db.home.join(digest(b"model").unwrap());
    let selected = f.selected().unwrap();
    storage::store(&path, b"other").unwrap();
    assert_eq!(selected.assets["acoustic"], b"model");
    assert!(f.selected().is_err());
    assert!(f.db.select("test", false, None).is_err());
    f.db.select("test", true, None).unwrap();
    assert_eq!(fs::read(&path).unwrap(), b"model");
    fs::remove_file(&path).unwrap();
    assert!(f.db.list().unwrap().contains("test\tavailable\t"));
    assert!(f.selected().is_err());
    f.db.select("test", true, None).unwrap();
    assert_eq!(f.selected().unwrap().assets["acoustic"], b"model");
}

#[test]
fn bad_download_does_not_replace_selection_or_publish_unverified_bytes() {
    let f = Fixture::new();
    f.publish("working", b"original");
    f.import().unwrap();
    f.db.select("working", true, None).unwrap();
    f.publish("test", b"model");
    f.import().unwrap();
    for contents in ["too long", "wrong", "tiny"] {
        fs::write(f.root.join("acoustic.bin"), contents).unwrap();
        assert!(f.db.select("test", true, None).is_err());
        assert!(!f.db.home.join(digest(b"model").unwrap()).exists());
        assert_eq!(f.selected().unwrap().id, "working");
        assert_eq!(f.selected().unwrap().assets["acoustic"], b"original");
    }
}

#[test]
fn invalid_catalog_cannot_replace_valid_saved_offers_or_inject_output() {
    let f = Fixture::new();
    f.publish("test", b"model");
    f.import().unwrap();
    f.db.select("test", true, None).unwrap();
    let original: Value = serde_json::from_slice(&fs::read(&f.source).unwrap()).unwrap();
    let invalid = [
        ("/version", json!(2)),
        ("/models/0/id", json!("miskal-en")),
        ("/models/0/id", json!("../secret")),
        ("/models/0/id", json!("a".repeat(41))),
        ("/models/0/name", json!("\u{1b}]secret\u{7}")),
        ("/models/0/name", json!("a\tb\nc")),
        ("/models/0/name", json!("a\u{202e}b")),
        ("/models/0/engine", json!("system")),
        ("/models/0/engine", json!("shell")),
        ("/models/0/assets/0/role", json!("tokens")),
        ("/models/0/assets/0/sha256", json!("f".repeat(63))),
        ("/models/0/assets/0/sha256", json!("z".repeat(64))),
        ("/models/0/assets/0/bytes", json!(0)),
        ("/models/0/assets/0/bytes", json!(MAX_BYTES)),
        ("/models/0/assets/0/bytes", json!(u64::MAX)),
        ("/models/0/assets/0/url", json!("file:///secret")),
        ("/models/0/assets/0/url", json!("../secret")),
        ("/models/0/assets/0/url", json!("..\\secret")),
        ("/models/0/assets/0/url", json!("NUL.bin")),
        ("/models/0/assets/0/url", json!("https://secret@host/asset")),
        ("/models/0/assets/0/url", json!("http://host/secret")),
    ];
    for (field, value) in invalid {
        let mut catalog = original.clone();
        *catalog.pointer_mut(field).unwrap() = value;
        fs::write(&f.source, catalog.to_string()).unwrap();
        let msg = f.import().unwrap_err();
        assert!(msg.len() < 220 && !msg.contains("secret") && !msg.chars().any(char::is_control));
    }
    let model = &original["models"][0];
    for invalid in [
        json!({"version":1,"models":[model, model]}),
        json!({"version":1,"models":[model],"command":"run"}),
        json!({"version":1,"models":vec![model;MAX_MODELS+1]}),
    ] {
        fs::write(&f.source, invalid.to_string()).unwrap();
        assert!(f.import().is_err());
    }
    fs::write(&f.source, vec![b' '; storage::CATALOG_LIMIT as usize + 1]).unwrap();
    assert!(f.import().is_err());
    assert!(f.db.list().unwrap().contains("test\tactive\t"));
    assert_eq!(f.selected().unwrap().assets["acoustic"], b"model");
    assert_eq!(
        f.db.imported().unwrap().unwrap().catalog.models[0].id,
        "test"
    );
}

#[test]
fn remote_catalog_cannot_read_local_files_or_supply_command_options() {
    let f = Fixture::new();
    f.publish("test", b"model");
    let data: Catalog = serde_json::from_slice(&fs::read(&f.source).unwrap()).unwrap();
    assert!(
        data.validate(Some("https://example.org/catalog.json"), &[])
            .is_err()
    );
    for path in [
        "catalog.json",
        "../catalog.json",
        "file:///tmp/catalog",
        "--config",
        "https://host/?key=secret",
    ] {
        assert!(!storage::source(path));
    }
    assert!(!storage::asset_url(
        "--config",
        Some("https://example.org/list")
    ));
}

#[test]
fn custom_tts_reuses_pins_and_preserves_the_stt_choice() {
    let f = Fixture::new();
    f.publish("recognize", b"model");
    f.import().unwrap();
    f.db.select("recognize", true, None).unwrap();
    let mut model =
        f.db.seed
            .models
            .iter()
            .find(|m| m.id == "chotu-heart")
            .unwrap()
            .clone();
    model.id = "speak".into();
    for asset in &mut model.assets {
        let data = asset.role.as_bytes();
        asset.bytes = data.len() as u64;
        asset.sha256 = digest(data).unwrap();
        asset.url = format!("{}.bin", asset.role);
        if asset.role != "model" {
            fs::write(f.root.join(&asset.url), data).unwrap();
        }
    }
    fs::write(&f.source, json!({"version":1,"models":[model]}).to_string()).unwrap();
    f.import().unwrap();
    // There is no model.bin to read. The verified STT cache entry is shared.
    f.db.select("speak", true, None).unwrap();
    f.db.select("system", false, None).unwrap();
    f.reopen().select("speak", false, None).unwrap();
    let selected = f.db.load(&f.db.active("tts").unwrap(), false).unwrap();
    assert_eq!(selected.engine, "chotu-v03");
    assert_eq!(selected.assets["voice"], b"voice");
    assert_eq!(f.selected().unwrap().id, "recognize");
}

#[cfg(windows)]
#[test]
fn only_local_drive_paths_are_supported() {
    assert!(storage::source(r"C:\voice\manifest.json"));
    for path in [
        r"\\server\share\file",
        r"\\?\C:\voice\file",
        r"C:\voice\file:stream",
        r"\voice\file",
    ] {
        assert!(!storage::source(path));
    }
}

#[test]
fn stale_picker_rejects_changed_source_or_revision_before_any_install() {
    let f = Fixture::new();
    f.publish("pick", b"first");
    f.import().unwrap();
    let offer = || {
        f.reopen()
            .list()
            .unwrap()
            .lines()
            .find(|row| row.starts_with("stt\tpick\t"))
            .unwrap()
            .split('\t')
            .nth(6)
            .unwrap()
            .to_owned()
    };
    let original = offer();
    assert_eq!(original.len(), 64);
    assert_eq!(original, offer());
    let install = ["install".into(), "pick".into(), original.clone()];
    let select = ["use".into(), "pick".into(), original];
    f.publish("pick", b"later");
    f.db.command(&["refresh".into()]).unwrap();
    assert!(f.db.command(&install).is_err());
    assert!(!f.db.home.join(digest(b"later").unwrap()).exists());
    f.publish("pick", b"first");
    f.import().unwrap();
    f.db.command(&install).unwrap();
    f.db.reset(None).unwrap();
    f.db.command(&select).unwrap();
    f.db.reset(None).unwrap();
    let other = f.root.join("second.json");
    fs::copy(&f.source, &other).unwrap();
    f.db.import(other.to_str()).unwrap();
    assert_ne!(offer(), install[2]);
    assert!(f.db.command(&install).is_err());
    assert!(f.db.command(&select).is_err());
    assert_eq!(f.db.active("stt").unwrap().model.id, "miskal-en");
    f.db.command(&["use".into(), "pick".into()]).unwrap();
}

#[test]
fn reject_existing_opposite_kind_collisions_and_allow_recovery() {
    let f = Fixture::new();
    f.publish("shared", b"model");
    f.import().unwrap();
    f.db.select("shared", true, None).unwrap();
    let mut tts =
        f.db.seed
            .models
            .iter()
            .find(|m| m.id == "chotu-heart")
            .unwrap()
            .clone();
    tts.id = "shared".into();
    fs::write(
        &f.source,
        json!({"version": 1, "models": [&tts]}).to_string(),
    )
    .unwrap();
    assert!(f.import().is_err());
    let conflicting = Choice {
        source: Some(f.source.to_str().unwrap().into()),
        model: tts,
    };
    storage::save(&f.db.home.join("tts.json"), &conflicting).unwrap();
    assert!(f.db.list().is_err());
    assert!(f.db.select("shared", false, None).is_err());
    f.db.import(Some("default")).unwrap();
    assert!(f.db.list().is_err());
    f.db.reset(Some("tts")).unwrap();
    assert!(f.db.list().unwrap().contains("shared\tactive\t"));
}

#[test]
fn cancelling_stalled_tls_closes_socket_and_releases_profile_lock() {
    use std::{
        io::{ErrorKind, Read},
        net::TcpListener,
        process::Command,
        thread,
        time::{Duration, Instant},
    };
    const PORT: &str = "PZ_TEST_STALLED_TLS_PORT";
    if let Ok(port) = env::var(PORT) {
        let port: u16 = port.parse().unwrap();
        let _ = command(&["registry".into(), format!("https://127.0.0.1:{port}/test")]);
        panic!("stalled request unexpectedly completed");
    }

    let f = Fixture::new();
    f.publish("working", b"audio");
    f.import().unwrap();
    f.db.select("working", true, None).unwrap();
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    listener.set_nonblocking(true).unwrap();
    let mut test = Command::new(env::current_exe().unwrap());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        test.creation_flags(0x08000000); // CREATE_NO_WINDOW
    }
    let mut child = test
        .arg("cancelling_stalled_tls_closes_socket_and_releases_profile_lock")
        .env("PZ_VOICE_DIR", &f.db.home)
        .env(PORT, listener.local_addr().unwrap().port().to_string())
        .env("NO_PROXY", "*")
        .env("no_proxy", "*")
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(6);
    let mut connection = loop {
        match listener.accept() {
            Ok((socket, _)) => break socket,
            Err(e) if e.kind() == ErrorKind::WouldBlock && Instant::now() < deadline => {
                thread::sleep(Duration::from_millis(10))
            }
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                panic!("helper never reached local TLS listener: {e}");
            }
        }
    };
    // Some platforms inherit nonblocking mode from the listening socket.
    // Wait for the peer's TLS header with a bounded, blocking read.
    connection.set_nonblocking(false).unwrap();
    connection
        .set_read_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    let mut header = [0_u8; 5];
    let hello = connection.read_exact(&mut header);
    let blocked = [
        vec!["install".into(), "working".into()],
        vec!["use".into(), "system".into()],
        vec!["registry".into(), "default".into()],
        vec!["refresh".into()],
        vec!["reset".into()],
    ]
    .map(|args| f.reopen().command(&args));
    let reading = f.reopen().list();
    let killed = child.kill();
    child.wait().unwrap();
    killed.unwrap();
    hello.unwrap();
    assert_eq!(header[0], 22); // TLS handshake, deliberately left unanswered.
    for result in blocked {
        assert!(result.unwrap_err().contains("in progress"));
    }
    assert!(reading.unwrap().contains("working\tactive\t"));
    match connection.read_to_end(&mut Vec::new()) {
        Ok(_) => {}
        Err(e) => assert!(matches!(
            e.kind(),
            ErrorKind::ConnectionReset | ErrorKind::ConnectionAborted
        )),
    }
    assert_eq!(f.selected().unwrap().id, "working");
    f.db.command(&["refresh".into()]).unwrap();
}

#[test]
fn damaged_settings_do_not_silently_choose_a_different_model() {
    let f = Fixture::new();
    f.db.reset(None).unwrap();
    fs::write(f.db.home.join("stt.json"), b"{").unwrap();
    assert!(f.db.active("stt").is_err());
    assert_eq!(f.db.active("tts").unwrap().model.id, "system");
    f.db.reset(Some("stt")).unwrap();
    assert_eq!(f.db.active("stt").unwrap().model.id, "miskal-en");
    assert!(f.db.reset(Some("../target")).is_err());
}

#[cfg(unix)]
#[test]
fn links_may_not_redirect_reads_or_cache_writes() {
    use std::os::unix::fs::symlink;
    let f = Fixture::new();
    f.publish("test", b"model");
    f.import().unwrap();
    let path = f.root.join("acoustic.bin");
    let other = f.root.join("unrelated");
    fs::rename(&path, &other).unwrap();
    symlink(&other, &path).unwrap();
    assert!(f.db.select("test", true, None).is_err());
    symlink(&other, f.db.home.join("stt.json")).unwrap();
    assert!(f.db.reset(Some("stt")).is_err());
    let redirect = f.root.join("redirect");
    symlink(&f.db.home, &redirect).unwrap();
    assert!(storage::store(&redirect.join("other"), b"bad").is_err());
    assert_eq!(fs::read(&other).unwrap(), b"model");
    assert!(!f.db.home.join("other").exists());
}
