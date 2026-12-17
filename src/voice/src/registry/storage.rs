//! Only registry, refresh and install can reach the network. Keep every
//! connection in this process so cancellation also closes stalled downloads.
use super::Result;
use serde::{Serialize, de::DeserializeOwned};
use std::{
    env,
    fs::{self, File, Metadata, OpenOptions},
    io::{ErrorKind, Read, Write},
    path::{Component, Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
    time::Duration,
};

const BAD_PATH: &str = "Use an absolute local path without links or parent components";
const READ_ERROR: &str = "Could not read voice file";
const WRITE_ERROR: &str = "Could not save voice data";
const DOWNLOAD_ERROR: &str = "Voice download failed. Check the connection and HTTPS source";
pub const CATALOG_LIMIT: u64 = 256 * 1024;

fn absolute(path: &Path) -> bool {
    if !path.is_absolute() || path.components().any(|p| p == Component::ParentDir) {
        return false;
    }
    // No network drives via UNC, device namespaces or alternate data streams.
    #[cfg(windows)]
    {
        use std::path::Prefix;
        if !matches!(path.components().next(), Some(Component::Prefix(p)) if matches!(p.kind(), Prefix::Disk(_)))
            || path
                .components()
                .any(|p| matches!(p, Component::Normal(s) if s.to_string_lossy().contains(':')))
        {
            return false;
        }
    }
    true
}

pub fn home() -> Result<PathBuf> {
    let dir = match env::var_os("PZ_VOICE_DIR") {
        Some(path) => PathBuf::from(path),
        None => env::home_dir()
            .ok_or("Cannot locate voice home")?
            .join(".pz")
            .join("voice"),
    };
    if !absolute(&dir) {
        return Err("PZ_VOICE_DIR must be an absolute local path".into());
    }
    Ok(dir)
}

fn link(meta: &Metadata) -> bool {
    // A junction is also a redirect, even when it is not a symlink.
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        meta.file_attributes() & 0x400 != 0
    }
    #[cfg(not(windows))]
    meta.is_symlink()
}

pub fn inspect(path: &Path) -> Result<Option<Metadata>> {
    if !absolute(path) {
        return Err(BAD_PATH.into());
    }
    let mut entry = PathBuf::new();
    for part in path.components() {
        entry.push(part);
        if matches!(part, Component::Prefix(_)) {
            continue;
        }
        match fs::symlink_metadata(&entry) {
            Ok(meta) if link(&meta) => return Err(BAD_PATH.into()),
            Ok(meta) if entry == path && meta.is_file() => return Ok(Some(meta)),
            Ok(meta) if entry != path && meta.is_dir() => {}
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
            _ => return Err(READ_ERROR.into()),
        }
    }
    Err(BAD_PATH.into())
}

fn bounded(reader: impl Read, limit: u64) -> Result<Vec<u8>> {
    let mut data = Vec::new();
    reader
        .take(limit + 1)
        .read_to_end(&mut data)
        .map_err(|_| READ_ERROR)?;
    if data.len() as u64 > limit {
        return Err("Voice file exceeds size limit".into());
    }
    Ok(data)
}

pub fn read(path: &Path, limit: u64) -> Result<Vec<u8>> {
    let meta = inspect(path)?.ok_or("Voice file missing. Install the model again")?;
    if meta.len() > limit {
        return Err("Voice file exceeds size limit".into());
    }
    bounded(File::open(path).map_err(|_| READ_ERROR)?, limit)
}

pub fn load<T: DeserializeOwned>(path: &Path) -> Result<Option<T>> {
    if inspect(path)?.is_none() {
        return Ok(None);
    }
    let data = read(path, 2 * CATALOG_LIMIT)?;
    serde_json::from_slice(&data).map_err(|_| "Invalid saved voice settings".into())
}

pub fn save(path: &Path, value: &impl Serialize) -> Result<()> {
    let data = serde_json::to_vec(value).map_err(|_| WRITE_ERROR)?;
    if data.len() as u64 > 2 * CATALOG_LIMIT {
        return Err("Voice settings too large".into());
    }
    store(path, &data)
}

fn prepare(path: &Path) -> Result<OpenOptions> {
    inspect(path)?;
    let dir = path.parent().ok_or(BAD_PATH)?;
    let mut dirs = fs::DirBuilder::new();
    let mut opts = OpenOptions::new();
    opts.write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
        dirs.mode(0o700);
        opts.mode(0o600);
    }
    dirs.recursive(true).create(dir).map_err(|_| WRITE_ERROR)?;
    Ok(opts)
}

// Keep the same file across writers. The OS releases its lock even on a
// forced quit. Unlinking it would let two writers lock different files.
pub fn writer(home: &Path) -> Result<File> {
    let path = home.join(".writer");
    let file = prepare(&path)?
        .create(true)
        .truncate(false)
        .read(true)
        .open(path)
        .map_err(|_| WRITE_ERROR)?;
    match file.try_lock() {
        Ok(()) => Ok(file),
        Err(fs::TryLockError::WouldBlock) => {
            Err("Another voice model change is in progress. Try again shortly".into())
        }
        Err(fs::TryLockError::Error(_)) => Err("Cannot lock the voice model directory".into()),
    }
}

// Readers see either the old complete file or the new one. Never remove a
// pre-existing temporary file, even if the process ID has been reused.
pub fn store(path: &Path, data: &[u8]) -> Result<()> {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let mut opts = prepare(path)?;
    let dir = path.parent().ok_or(BAD_PATH)?;
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|_| WRITE_ERROR)?
        .as_nanos();
    let name = format!(
        ".stage-{}-{stamp}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    );
    let tmp = dir.join(name);
    let mut file = opts.create_new(true).open(&tmp).map_err(|_| WRITE_ERROR)?;
    let result = file.write_all(data).and_then(|_| file.sync_all());
    drop(file);
    if result.and_then(|_| fs::rename(&tmp, path)).is_err() {
        let _ = fs::remove_file(&tmp);
        return Err(WRITE_ERROR.into());
    }
    Ok(())
}

fn https(url: &str) -> bool {
    let Some(rest) = url.strip_prefix("https://") else {
        return false;
    };
    let host = rest.split('/').next().unwrap_or_default();
    let host = match host.split_once(':') {
        Some((name, port)) if port.parse::<u16>().is_ok_and(|port| port > 0) => name,
        Some(_) => return false,
        None => host,
    };
    url.len() <= 2048
        && url
            .bytes()
            .all(|b| b.is_ascii_graphic() && !b"\\@?#".contains(&b))
        && host.split('.').all(|part| {
            !part.is_empty() && part.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}

pub fn source(value: &str) -> bool {
    https(value)
        || (value.len() <= 4096
            && !value.chars().any(char::is_control)
            && absolute(Path::new(value)))
}

pub fn asset_url(value: &str, source: Option<&str>) -> bool {
    if https(value) {
        return true;
    }
    // Local manifests may reference a single sibling file. Even on Unix,
    // reject names that would select a Windows device on another machine.
    let base = value
        .split('.')
        .next()
        .unwrap_or_default()
        .to_ascii_uppercase();
    source.is_some_and(|s| absolute(Path::new(s)))
        && (1..=128).contains(&value.len())
        && value.as_bytes()[0].is_ascii_alphanumeric()
        && !value.ends_with('.')
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        && !matches!(base.as_str(), "CON" | "PRN" | "AUX" | "NUL")
        && !(base.len() == 4
            && (base.starts_with("COM") || base.starts_with("LPT"))
            && base.as_bytes()[3].is_ascii_digit())
}

pub fn fetch(url: &str, limit: u64) -> Result<Vec<u8>> {
    if !https(url) {
        return Err("Invalid HTTPS source".into());
    }
    #[expect(
        deprecated,
        reason = "Ring supports our cross builds and uses classical TLS key exchange"
    )]
    let provider = rustls::crypto::ring::default_provider();
    let tls = ureq::tls::TlsConfig::builder()
        .unversioned_rustls_crypto_provider(provider.into())
        .build();
    // Use ureq's environment proxy and NO_PROXY handling. HTTPS-only is
    // checked on every hop and the global timeout includes the response body.
    let agent = ureq::Agent::config_builder()
        .tls_config(tls)
        .https_only(true)
        .max_redirects(5)
        .timeout_resolve(Some(Duration::from_secs(10)))
        .timeout_connect(Some(Duration::from_secs(10)))
        .timeout_global(Some(Duration::from_secs(180)))
        .build()
        .new_agent();
    let mut response = agent.get(url).call().map_err(|_| DOWNLOAD_ERROR)?;
    if !response.status().is_success() {
        return Err(DOWNLOAD_ERROR.into());
    }
    bounded(response.body_mut().as_reader(), limit)
}
