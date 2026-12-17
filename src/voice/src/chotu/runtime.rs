//! Load the optional CPU runtime without a process-wide DLL search path.
use super::Result;
use libloading::Library;
use ort::{environment::Environment, sys};
use std::{
    env, fs,
    path::{Path, PathBuf},
    sync::OnceLock,
};

#[cfg(windows)]
const LIB: &str = "onnxruntime.dll";
#[cfg(target_os = "macos")]
const LIB: &str = "libonnxruntime.dylib";
#[cfg(not(any(windows, target_os = "macos")))]
const LIB: &str = "libonnxruntime.so";
const MISSING: &str = "Install the Chotu voice-runtime pack or set PZ_VOICE_ORT to an absolute ONNX Runtime library path";

fn absolute(path: &Path) -> bool {
    #[cfg(windows)]
    {
        use std::path::{Component, Prefix};
        if !matches!(path.components().next(), Some(Component::Prefix(p)) if matches!(p.kind(), Prefix::Disk(_) | Prefix::VerbatimDisk(_)))
        {
            return false;
        }
    }
    path.is_absolute()
}

fn library_path(exe: &Path, explicit: Option<PathBuf>) -> Result<PathBuf> {
    let file = match explicit {
        Some(path) => {
            if !absolute(&path) {
                return Err("PZ_VOICE_ORT must be an absolute local path".into());
            }
            path.canonicalize().map_err(|_| MISSING)?
        }
        None => {
            let voice = exe
                .parent()
                .filter(|p| p.ends_with("voice"))
                .ok_or(MISSING)?;
            let bin = voice
                .parent()
                .ok_or(MISSING)?
                .canonicalize()
                .map_err(|_| MISSING)?;
            let path = bin.join("voice-runtime").join(LIB);
            // Reject a redirected pack or library. Explicit, trusted symlinks are
            // supported only through the override above.
            if path.canonicalize().map_err(|_| MISSING)? != path {
                return Err("Chotu voice-runtime must reside inside the installation".into());
            }
            path
        }
    };
    if !absolute(&file) || !fs::metadata(&file).is_ok_and(|m| m.is_file()) {
        return Err(MISSING.into());
    }
    Ok(file)
}

fn load() -> Result<Library> {
    let exe = env::current_exe().map_err(|_| MISSING)?;
    let path = library_path(&exe, env::var_os("PZ_VOICE_ORT").map(PathBuf::from))?;
    // SAFETY: the installer verifies the optional pack. The explicit override
    // is operator-supplied executable code. Model files never choose this path.
    let library: Library = unsafe {
        #[cfg(windows)]
        {
            use libloading::os::windows::{
                LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR, LOAD_LIBRARY_SEARCH_SYSTEM32, Library,
            };
            Library::load_with_flags(
                &path,
                LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32,
            )
            .map(Into::into)
        }
        #[cfg(not(windows))]
        Library::new(&path)
    }
    .map_err(|_| "Cannot load Chotu ONNX Runtime for this platform")?;

    // SAFETY: the official runtime exports this system ABI. GetApi returns
    // null if it cannot provide the requested table. Once installed, the
    // library stays live in LIBRARY for every use of the copied pointers.
    unsafe {
        type GetBase = unsafe extern "system" fn() -> *const sys::OrtApiBase;
        let get_base = library
            .get::<GetBase>(b"OrtGetApiBase\0")
            .map_err(|_| "Invalid Chotu ONNX Runtime library")?;
        let base = get_base().as_ref().ok_or("Missing ONNX Runtime API")?;
        let api = (base.GetApi)(sys::ORT_API_VERSION)
            .as_ref()
            .ok_or("Chotu requires ONNX Runtime 1.27 or newer")?;
        if !ort::set_api(api.clone()) {
            return Err("ONNX Runtime API is already configured".into());
        }
    }
    Ok(library)
}

pub(super) fn environment() -> Result<&'static Environment> {
    static LIBRARY: OnceLock<Result<Library>> = OnceLock::new();
    static ENV: OnceLock<Result<Environment>> = OnceLock::new();
    LIBRARY.get_or_init(load).as_ref().map_err(Clone::clone)?;
    ENV.get_or_init(|| {
        ort::init()
            .with_telemetry(false)
            .build()
            .map_err(|_| "Cannot initialize Chotu ONNX Runtime".into())
    })
    .as_ref()
    .map_err(Clone::clone)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_explicit_absolute_regular_files_or_pack() {
        let exe = env::current_exe().unwrap();
        let dir = exe.parent().unwrap();
        assert!(library_path(&exe, Some(PathBuf::from(LIB))).is_err());
        assert!(library_path(&exe, Some(dir.to_path_buf())).is_err());
        assert!(library_path(&exe, Some(PathBuf::new())).is_err());
        assert_eq!(
            library_path(&exe, Some(exe.clone())).unwrap(),
            exe.canonicalize().unwrap()
        );
        assert!(library_path(&dir.join("other/pz-voice"), None).is_err());
    }
}
