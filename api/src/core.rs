//! Runs the scripts in core/bin. They validate their arguments and own all state,
//! so the API and the command line always agree.

use std::{path::PathBuf, process::Stdio, time::Duration};

use axum::http::StatusCode;
use serde_json::Value;
use tokio::{io::AsyncWriteExt, process::Command};

use crate::error::ApiError;

pub const SHORT: Duration = Duration::from_secs(60);
/// Downloads and certificate requests.
pub const LONG: Duration = Duration::from_secs(300);

// Exit codes of core/lib/helpers.sh
const E_INVALID: i32 = 2;
const E_NOTEXIST: i32 = 3;
const E_EXISTS: i32 = 4;
pub const E_SUSPENDED: i32 = 5;
const E_UNSUSPENDED: i32 = 6;
const E_INUSE: i32 = 7;
const E_LIMIT: i32 = 8;
pub const E_PASSWORD: i32 = 9;
const E_FORBIDDEN: i32 = 10;
const E_CONNECT: i32 = 15;

pub struct Core {
    pub bin: PathBuf,
    pub sudo: bool,
}

pub struct Failure {
    pub code: i32,
    pub message: String,
}

impl From<Failure> for ApiError {
    fn from(f: Failure) -> Self {
        let status = match f.code {
            E_INVALID | E_PASSWORD => StatusCode::BAD_REQUEST,
            E_NOTEXIST => StatusCode::NOT_FOUND,
            E_EXISTS | E_INUSE | E_UNSUSPENDED => StatusCode::CONFLICT,
            E_LIMIT | E_FORBIDDEN | E_SUSPENDED => StatusCode::FORBIDDEN,
            E_CONNECT => StatusCode::BAD_GATEWAY,
            _ => StatusCode::INTERNAL_SERVER_ERROR,
        };
        ApiError::new(status, f.message)
    }
}

impl Core {
    /// Runs a script; `stdin` carries a password so it never shows in the process list.
    pub async fn run(&self, script: &str, args: &[&str], stdin: Option<&str>, limit: Duration) -> Result<String, Failure> {
        let fail = |message: &str| Failure { code: -1, message: message.into() };
        if args.iter().chain(stdin.iter()).any(|a| a.len() > 512 || a.chars().any(char::is_control)) {
            return Err(Failure { code: E_INVALID, message: "invalid characters in a value".into() });
        }
        let path = self.bin.join(script);
        let mut cmd = if self.sudo {
            let mut c = Command::new("sudo");
            c.arg("-n").arg(&path);
            c
        } else {
            Command::new(&path)
        };
        cmd.args(args).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true);
        let mut child = cmd.spawn().map_err(|e| {
            tracing::error!(%script, "spawn: {e}");
            fail("unable to run the panel scripts")
        })?;
        if let Some(mut pipe) = child.stdin.take()
            && let Some(text) = stdin
        {
            let _ = pipe.write_all(format!("{text}\n").as_bytes()).await;
        }
        let out = match tokio::time::timeout(limit, child.wait_with_output()).await {
            Ok(Ok(out)) => out,
            Ok(Err(e)) => {
                tracing::error!(%script, "wait: {e}");
                return Err(fail("unable to run the panel scripts"));
            }
            Err(_) => {
                tracing::error!(%script, "timed out");
                return Err(fail("the operation took too long"));
            }
        };
        let code = out.status.code().unwrap_or(-1);
        if code == 0 {
            return Ok(String::from_utf8_lossy(&out.stdout).into_owned());
        }
        let stderr = String::from_utf8_lossy(&out.stderr);
        let message = stderr
            .lines()
            .find_map(|l| l.strip_prefix("Error: "))
            .unwrap_or("the operation failed")
            .to_string();
        tracing::warn!(%script, code, "{}", stderr.trim());
        Err(Failure { code, message })
    }

    /// Runs a list script with the `json` format argument.
    pub async fn json(&self, script: &str, args: &[&str]) -> Result<Value, Failure> {
        let mut all = args.to_vec();
        all.push("json");
        let out = self.run(script, &all, None, SHORT).await?;
        serde_json::from_str(&out).map_err(|e| {
            tracing::error!(%script, "bad json: {e}");
            Failure { code: -1, message: "unexpected output from the panel scripts".into() }
        })
    }
}
