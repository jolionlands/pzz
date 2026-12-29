//! Offline model selection. A catalog is a list of offers. Each saved choice
//! carries its own pins so importing new offers cannot change the decoder.
mod storage;
#[cfg(test)]
mod tests;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    env,
    fmt::Write,
    path::{Path, PathBuf},
};

type Result<T> = std::result::Result<T, String>;
const MAX_MODELS: usize = 64;
const MAX_BYTES: u64 = 128 * 1024 * 1024;
const INVALID: &str =
    "Invalid voice catalog. Check version, IDs, engines, asset roles, URLs, sizes and SHA-256 pins";
const MISSING: &str = "Model files missing or corrupt. Run install with the model ID";

pub struct Selected {
    pub id: String,
    pub engine: String,
    pub assets: BTreeMap<String, Vec<u8>>,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Asset {
    role: String,
    bytes: u64,
    sha256: String,
    url: String,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Model {
    id: String,
    kind: String,
    name: String,
    engine: String,
    assets: Vec<Asset>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Catalog {
    version: u8,
    models: Vec<Model>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Imported {
    source: String,
    catalog: Catalog,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Choice {
    source: Option<String>,
    model: Model,
}

struct Registry {
    home: PathBuf,
    bundle: PathBuf,
    seed: Catalog,
    offline: bool,
}

fn valid_id(id: &str) -> bool {
    (1..=40).contains(&id.len())
        && id
            .bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
}

impl Model {
    fn validate(&self, source: Option<&str>) -> Result<()> {
        if !valid_id(&self.id)
            || self.name.trim().is_empty()
            || self.name.len() > 80
            || self
                .name
                .chars()
                .any(|c| !(c.is_alphanumeric() || c.is_ascii_punctuation() || c == ' '))
            || source.is_some_and(|s| !storage::source(s))
        {
            return Err(INVALID.into());
        }
        let required: &[&str] = match (self.kind.as_str(), self.engine.as_str()) {
            ("stt", "miskal-en") if self.assets.len() == 3 => &["acoustic", "tokens", "lm"],
            ("stt", "miskal-en") => &["acoustic", "tokens"],
            ("tts", "chotu-v03") => &["model", "voice", "vocab", "lexicon"],
            ("tts", "system") if source.is_none() && self.id == "system" => &[],
            _ => return Err(INVALID.into()),
        };
        if self.assets.len() != required.len()
            || !required
                .iter()
                .all(|role| self.assets.iter().any(|a| a.role == *role))
            || self.assets.iter().any(|a| {
                !(1..=MAX_BYTES).contains(&a.bytes)
                    || a.sha256.len() != 64
                    || !a
                        .sha256
                        .bytes()
                        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
                    || !storage::asset_url(&a.url, source)
            })
            || self.bytes() > MAX_BYTES
        {
            return Err(INVALID.into());
        }
        Ok(())
    }

    fn bytes(&self) -> u64 {
        self.assets.iter().map(|a| a.bytes).sum()
    }

    fn same_revision(&self, other: &Self) -> bool {
        self.engine == other.engine
            && self.assets.len() == other.assets.len()
            && self.assets.iter().all(|a| {
                other
                    .assets
                    .iter()
                    .any(|b| a.role == b.role && a.sha256 == b.sha256 && a.bytes == b.bytes)
            })
    }
}

impl Catalog {
    fn validate(&self, source: Option<&str>, reserved: &[Model]) -> Result<()> {
        // Leave space for saved STT and TTS models dropped by a later refresh.
        if self.version != 1
            || self.models.is_empty()
            || self.models.len() + reserved.len() > MAX_MODELS - 2
        {
            return Err(INVALID.into());
        }
        let mut ids: BTreeSet<_> = reserved.iter().map(|m| &m.id).collect();
        for model in &self.models {
            if !ids.insert(&model.id) {
                return Err("Voice model IDs must be unique across all catalogs".into());
            }
            model.validate(source)?;
        }
        Ok(())
    }
}

fn digest(data: &[u8]) -> Result<String> {
    let mut hex = String::with_capacity(64);
    for byte in Sha256::digest(data) {
        write!(hex, "{byte:02x}").map_err(|_| "Cannot format SHA-256")?;
    }
    Ok(hex)
}

impl Choice {
    // An identical descriptor from another publisher is a different offer.
    fn fingerprint(&self) -> Result<String> {
        digest(&serde_json::to_vec(self).map_err(|_| INVALID)?)
    }
}

impl Asset {
    fn check(&self, data: &[u8]) -> Result<()> {
        if data.len() as u64 != self.bytes || digest(data)? != self.sha256 {
            return Err("Voice file size or SHA-256 mismatch".into());
        }
        Ok(())
    }

    fn download(&self, source: Option<&str>, offline: bool) -> Result<Vec<u8>> {
        let data = if self.url.starts_with("https://") {
            if offline {
                return Err("offline: voice downloads are off".into());
            }
            storage::fetch(&self.url, self.bytes)?
        } else {
            let base = Path::new(source.ok_or(INVALID)?).parent().ok_or(INVALID)?;
            storage::read(&base.join(&self.url), self.bytes)?
        };
        self.check(&data)?;
        Ok(data)
    }
}

impl Registry {
    fn open() -> Result<Self> {
        let exe = env::current_exe().map_err(|_| "Cannot locate voice helper")?;
        Self::new(
            storage::home()?,
            exe.parent().ok_or("No helper directory")?.to_owned(),
        )
    }

    fn new(home: PathBuf, bundle: PathBuf) -> Result<Self> {
        let seed: Catalog =
            serde_json::from_str(include_str!("../catalog.json")).map_err(|_| INVALID)?;
        seed.validate(None, &[])?;
        Ok(Self {
            home,
            bundle,
            seed,
            offline: false,
        })
    }

    fn path(&self, asset: &Asset) -> Result<PathBuf> {
        let cached = self.home.join(&asset.sha256);
        if storage::inspect(&cached)?.is_some() {
            return Ok(cached);
        }
        // Only the compiled Miskal pins can resolve files next to the helper.
        let bundled = self
            .seed
            .models
            .iter()
            .find(|m| m.id == "miskal-en")
            .and_then(|m| m.assets.iter().find(|a| a.sha256 == asset.sha256));
        if let Some(pin) = bundled {
            return Ok(self.bundle.join(pin.url.rsplit('/').next().ok_or(INVALID)?));
        }
        Ok(cached)
    }

    fn ready(&self, model: &Model) -> Result<bool> {
        for asset in &model.assets {
            let meta = storage::inspect(&self.path(asset)?)?;
            if !meta.is_some_and(|m| m.len() == asset.bytes) {
                return Ok(false);
            }
        }
        Ok(true)
    }

    fn load(&self, choice: &Choice, install: bool) -> Result<Selected> {
        let model = &choice.model;
        let mut assets = BTreeMap::new();
        for asset in &model.assets {
            let path = self.path(asset)?;
            let data = storage::read(&path, asset.bytes);
            let data = match data {
                Ok(bytes) if asset.check(&bytes).is_ok() => bytes,
                _ if install => {
                    let bytes = asset.download(choice.source.as_deref(), self.offline)?;
                    storage::store(&self.home.join(&asset.sha256), &bytes)?;
                    bytes
                }
                _ => return Err(MISSING.into()),
            };
            assets.insert(asset.role.clone(), data);
        }
        Ok(Selected {
            id: model.id.clone(),
            engine: model.engine.clone(),
            assets,
        })
    }

    fn active(&self, kind: &str) -> Result<Choice> {
        let default = match kind {
            "stt" => "miskal-en",
            "tts" => "system",
            _ => return Err("Expected stt or tts".into()),
        };
        if let Some(choice) = storage::load::<Choice>(&self.home.join(format!("{kind}.json")))? {
            choice.model.validate(choice.source.as_deref())?;
            if choice.model.kind != kind {
                return Err("Invalid saved voice selection. Reset this model".into());
            }
            return Ok(choice);
        }
        let model = self
            .seed
            .models
            .iter()
            .find(|m| m.id == default)
            .ok_or(INVALID)?;
        Ok(Choice {
            source: None,
            model: model.clone(),
        })
    }

    fn imported(&self) -> Result<Option<Imported>> {
        let imported = storage::load::<Imported>(&self.home.join("registry.json"))?;
        if let Some(import) = &imported {
            import
                .catalog
                .validate(Some(&import.source), &self.seed.models)?;
        }
        Ok(imported)
    }

    fn import(&self, source: Option<&str>) -> Result<String> {
        let _writer = storage::writer(&self.home)?;
        // Refresh resolves the previous source under the same lock as publication.
        let saved;
        let source = match source {
            Some(source) => source,
            None => {
                saved = self
                    .imported()?
                    .ok_or("Set a custom voice registry before refreshing")?;
                &saved.source
            }
        };
        let path = self.home.join("registry.json");
        if source == "default" {
            storage::save(&path, &())?;
            return Ok("Using the built-in catalog. Saved selections are unchanged".into());
        }
        if !storage::source(source) {
            return Err(
                "Use a public HTTPS URL without credentials or an absolute local registry path"
                    .into(),
            );
        }
        let data = if source.starts_with("https://") {
            if self.offline {
                return Err("offline: voice registry downloads are off".into());
            }
            storage::fetch(source, storage::CATALOG_LIMIT)?
        } else {
            storage::read(Path::new(source), storage::CATALOG_LIMIT)?
        };
        let catalog: Catalog = serde_json::from_slice(&data).map_err(|_| INVALID)?;
        catalog.validate(Some(source), &self.seed.models)?;
        for kind in ["stt", "tts"] {
            let active = self.active(kind)?;
            if catalog
                .models
                .iter()
                .any(|m| m.id == active.model.id && m.kind != kind)
            {
                return Err("Catalog changes the kind of a selected model".into());
            }
        }
        let count = catalog.models.len();
        storage::save(
            &path,
            &Imported {
                source: source.into(),
                catalog,
            },
        )?;
        Ok(format!(
            "Loaded {count} voice models. Saved selections are unchanged"
        ))
    }

    fn choices(&self, imported: Option<Imported>) -> Result<(Vec<Choice>, [Choice; 2])> {
        let mut choices: Vec<_> = self
            .seed
            .models
            .iter()
            .map(|m| Choice {
                source: None,
                model: m.clone(),
            })
            .collect();
        if let Some(import) = imported {
            choices.extend(import.catalog.models.into_iter().map(|model| Choice {
                source: Some(import.source.clone()),
                model,
            }));
        }
        let active = [self.active("stt")?, self.active("tts")?];
        for choice in &active {
            match choices.iter().find(|c| c.model.id == choice.model.id) {
                Some(c) if c.model.kind != choice.model.kind => {
                    return Err(
                        "Conflicting voice model kinds. Reset the affected selection".into(),
                    );
                }
                Some(_) => {}
                None => choices.push(choice.clone()),
            }
        }
        Ok((choices, active))
    }

    fn list(&self) -> Result<String> {
        self.rows(self.imported()?)
    }

    fn rows(&self, imported: Option<Imported>) -> Result<String> {
        let (choices, active) = self.choices(imported)?;
        let mut rows = String::new();
        for choice in choices {
            let model = &choice.model;
            let selected = active.iter().find(|s| s.model.id == model.id);
            let state = if selected.is_some_and(|s| !s.model.same_revision(model)) {
                "update"
            } else if !self.ready(model)? {
                "available"
            } else if selected.is_some() {
                "active"
            } else {
                "installed"
            };
            writeln!(
                rows,
                "{}\t{}\t{}\t{}\t{}\t{}\t{}",
                model.kind,
                model.id,
                state,
                model.bytes(),
                model.name.trim(),
                model.engine,
                choice.fingerprint()?
            )
            .map_err(|_| "Cannot format voice model list")?;
        }
        Ok(rows)
    }

    fn select(&self, id: &str, install: bool, expected: Option<&str>) -> Result<String> {
        let _writer = storage::writer(&self.home)?;
        let (choices, _) = self.choices(self.imported()?)?;
        let choice = choices
            .into_iter()
            .find(|c| c.model.id == id)
            .ok_or("Unknown voice model ID")?;
        if let Some(expected) = expected
            && expected != choice.fingerprint()?
        {
            return Err("Voice model changed. Open the model list and try again".into());
        }
        self.load(&choice, install)?;
        let kind = &choice.model.kind;
        storage::save(&self.home.join(format!("{kind}.json")), &choice)?;
        Ok(format!("Selected {kind} model {id}"))
    }

    fn reset(&self, kind: Option<&str>) -> Result<String> {
        if !matches!(kind, None | Some("stt" | "tts")) {
            return Err("Expected stt or tts".into());
        }
        let _writer = storage::writer(&self.home)?;
        for k in ["stt", "tts"] {
            if kind.is_none_or(|value| value == k) {
                storage::save(&self.home.join(format!("{k}.json")), &())?;
            }
        }
        Ok("Restored default voice selection".into())
    }

    fn command(&self, args: &[String]) -> Result<String> {
        match args {
            [cmd] if cmd == "list" => self.list(),
            [cmd, id, rest @ ..] if (cmd == "use" || cmd == "install") && rest.len() <= 1 => {
                self.select(id, cmd == "install", rest.first().map(String::as_str))
            }
            [cmd, source] if cmd == "registry" => self.import(Some(source)),
            [cmd] if cmd == "refresh" => self.import(None),
            [cmd] if cmd == "reset" => self.reset(None),
            [cmd, kind] if cmd == "reset" => self.reset(Some(kind)),
            _ => Err(
                "Expected list, use ID, install ID, registry SOURCE, refresh or reset [stt|tts]"
                    .into(),
            ),
        }
    }
}

pub fn command(args: &[String]) -> Result<String> {
    Registry::open()?.command(args)
}

/// Explicit local-only operations check both network entry points before
/// creating a client. Even a local JSON file may name HTTPS assets.
pub fn local(args: &[String]) -> Result<String> {
    let mut registry = Registry::open()?;
    registry.offline = true;
    registry.command(args)
}

/// The interactive picker only needs to know which controls to show.
/// Do not put a user's paths or long, private URLs in the panel.
pub fn picker() -> Result<String> {
    let registry = Registry::open()?;
    let snapshot = registry.imported()?;
    let source = snapshot.as_ref().map(|saved| saved.source.clone());
    let mut rows = registry.rows(snapshot)?;
    if let Some(source) = source {
        let label = if let Some(rest) = source.strip_prefix("https://") {
            let host = rest.split('/').next().unwrap_or_default();
            if host.len() <= 80 {
                host
            } else {
                "HTTPS catalog"
            }
        } else {
            "local file"
        };
        writeln!(rows, "registry\t{label}").map_err(|_| INVALID)?;
    }
    Ok(rows)
}

pub fn selected(kind: &str) -> Result<Selected> {
    let registry = Registry::open()?;
    registry.load(&registry.active(kind)?, false)
}
