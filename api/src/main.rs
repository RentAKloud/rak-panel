mod api;
mod config;
mod core;
mod error;
mod session;

use std::{net::SocketAddr, path::PathBuf, sync::Arc, time::Duration};

use axum::{
    Router,
    extract::{DefaultBodyLimit, Request},
    http::{HeaderValue, header},
    middleware::{self, Next},
    response::Response,
};
use tower_http::services::{ServeDir, ServeFile};
use tracing_subscriber::EnvFilter;

use crate::{
    api::AppState,
    config::Config,
    core::Core,
    session::{Limiter, Store},
};

async fn headers(req: Request, next: Next) -> Response {
    let is_api = req.uri().path().starts_with("/api/");
    let mut res = next.run(req).await;
    let h = res.headers_mut();
    h.insert(header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"));
    h.insert(header::X_FRAME_OPTIONS, HeaderValue::from_static("DENY"));
    h.insert(header::REFERRER_POLICY, HeaderValue::from_static("no-referrer"));
    if is_api {
        h.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    }
    res
}

fn config_path() -> PathBuf {
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        match a.as_str() {
            "-c" | "--config" => {
                if let Some(p) = args.next() {
                    return p.into();
                }
            }
            "-h" | "--help" => {
                println!("sac-panel-api [--config FILE]   (default: $SAC_PANEL_CONFIG or ./config.toml)");
                std::process::exit(0);
            }
            "-V" | "--version" => {
                println!("sac-panel-api {}", env!("CARGO_PKG_VERSION"));
                std::process::exit(0);
            }
            _ => {}
        }
    }
    std::env::var_os("SAC_PANEL_CONFIG").map(PathBuf::from).unwrap_or_else(|| "config.toml".into())
}

async fn shutdown() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    let term = async {
        if let Ok(mut s) = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            s.recv().await;
        }
    };
    tokio::select! { _ = ctrl_c => {}, _ = term => {} }
}

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(EnvFilter::try_from_env("SAC_PANEL_LOG").unwrap_or_else(|_| EnvFilter::new("info")))
        .init();

    let cfg = Config::load(&config_path()).unwrap_or_else(|e| {
        eprintln!("config: {e}");
        std::process::exit(2);
    });
    let listen: SocketAddr = cfg.listen.parse().unwrap_or_else(|e| {
        eprintln!("listen {:?}: {e}", cfg.listen);
        std::process::exit(2);
    });

    let st = Arc::new(AppState {
        core: Core { bin: cfg.core_bin.clone(), sudo: cfg.sudo },
        sessions: Store::new(
            Duration::from_secs(cfg.session_idle_minutes * 60),
            Duration::from_secs(cfg.session_max_hours * 3600),
        ),
        limiter: Limiter::new(Duration::from_secs(15 * 60), 10),
        cfg,
    });
    tokio::spawn(api::sweep(st.clone()));

    let mut app = Router::new().nest("/api", api::router());
    if let Some(root) = &st.cfg.web_root {
        // the front end routes in the browser, so unknown paths get index.html
        app = app.fallback_service(ServeDir::new(root).fallback(ServeFile::new(root.join("index.html"))));
    }
    let app = app
        .layer(DefaultBodyLimit::max(64 * 1024))
        .layer(middleware::from_fn(headers))
        .with_state(st);

    let listener = tokio::net::TcpListener::bind(listen).await.unwrap_or_else(|e| {
        eprintln!("bind {listen}: {e}");
        std::process::exit(2);
    });
    tracing::info!("listening on {listen}");
    axum::serve(listener, app.into_make_service_with_connect_info::<SocketAddr>())
        .with_graceful_shutdown(shutdown())
        .await
        .expect("server");
}
