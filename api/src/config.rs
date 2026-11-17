use std::{net::IpAddr, path::{Path, PathBuf}};

use serde::Deserialize;

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    #[serde(default = "d_listen")]
    pub listen: String,
    /// Directory of the core scripts (core/bin).
    pub core_bin: PathBuf,
    /// Run the scripts through `sudo -n` (the API itself is unprivileged).
    #[serde(default)]
    pub sudo: bool,
    /// Built front end; unset serves the API only.
    #[serde(default)]
    pub web_root: Option<PathBuf>,
    #[serde(default = "d_true")]
    pub secure_cookies: bool,
    /// Peers whose X-Forwarded-For is trusted (the reverse proxy).
    #[serde(default)]
    pub trusted_proxies: Vec<IpAddr>,
    /// Bearer keys with admin access (the billing platform).
    #[serde(default)]
    pub api_keys: Vec<String>,
    #[serde(default = "d_idle")]
    pub session_idle_minutes: u64,
    #[serde(default = "d_max_hours")]
    pub session_max_hours: u64,
}

fn d_listen() -> String {
    "127.0.0.1:8084".into()
}
fn d_true() -> bool {
    true
}
fn d_idle() -> u64 {
    60
}
fn d_max_hours() -> u64 {
    12
}

impl Config {
    pub fn load(path: &Path) -> Result<Self, String> {
        let text = std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
        let cfg: Config = toml::from_str(&text).map_err(|e| format!("{}: {e}", path.display()))?;
        if cfg.api_keys.iter().any(|k| k.len() < 32) {
            return Err("api_keys must be at least 32 characters long".into());
        }
        Ok(cfg)
    }
}
