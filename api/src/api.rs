use std::{
    net::{IpAddr, SocketAddr},
    sync::Arc,
    time::Duration,
};

use axum::{
    Json, Router,
    extract::{ConnectInfo, FromRequestParts, Path, Query, State},
    http::{HeaderMap, HeaderValue, Method, StatusCode, header, request::Parts},
    response::{IntoResponse, Redirect, Response},
    routing::{delete, get, post, put},
};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{
    config::Config,
    core::{self, Core, LONG, SHORT},
    error::ApiError,
    session::{self, Limiter, Store},
};

pub struct AppState {
    pub cfg: Config,
    pub core: Core,
    pub sessions: Store,
    pub limiter: Limiter,
}

type St = State<Arc<AppState>>;
type Res<T = Json<Value>> = Result<T, ApiError>;

const COOKIE: &str = "sac_session";

pub fn router() -> Router<Arc<AppState>> {
    Router::new()
        .route("/auth/login", post(login))
        .route("/auth/logout", post(logout))
        .route("/auth/me", get(me))
        .route("/auth/password", put(change_password))
        .route("/account", get(account))
        .route("/sso", get(sso))
        .route("/sites", get(sites).post(add_site))
        .route("/sites/{domain}", get(site).delete(delete_site))
        .route("/sites/{domain}/ssl", post(site_ssl))
        .route("/databases", get(databases).post(add_database))
        .route("/databases/{name}", delete(delete_database))
        .route("/database-users", get(db_users).post(add_db_user))
        .route("/database-users/{name}", delete(delete_db_user))
        .route("/database-users/{name}/password", put(db_user_password))
        .route("/mail/domains", get(mail_domains).post(add_mail_domain))
        .route("/mail/domains/{domain}", delete(delete_mail_domain))
        .route("/mail/domains/{domain}/accounts", get(mail_users).post(add_mail_user))
        .route("/mail/domains/{domain}/accounts/{name}", delete(delete_mail_user))
        .route("/mail/domains/{domain}/accounts/{name}/password", put(mail_user_password))
        .route("/admin/users", get(users).post(add_user))
        .route("/admin/users/{user}", get(user).delete(delete_user))
        .route("/admin/users/{user}/limits", put(user_limits))
        .route("/admin/users/{user}/suspend", post(suspend_user))
        .route("/admin/users/{user}/unsuspend", post(unsuspend_user))
        .route("/admin/users/{user}/password", put(user_password))
        .route("/admin/users/{user}/login-token", post(login_token))
        .fallback(|| async { ApiError::new(StatusCode::NOT_FOUND, "no such endpoint") })
}

// --- who is asking ---

/// A signed-in panel user.
pub struct Auth {
    user: String,
    admin: bool,
    session: String,
}

/// An admin's session, or one of the configured API keys.
pub struct Admin {
    session_user: Option<String>,
}

fn cookie(headers: &HeaderMap) -> Option<&str> {
    headers
        .get_all(header::COOKIE)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|v| v.split(';'))
        .find_map(|c| c.trim().strip_prefix(COOKIE)?.strip_prefix('='))
}

/// Cookies are sent by the browser on its own, so a write must come from our own pages.
fn same_origin(parts: &Parts) -> bool {
    if matches!(parts.method, Method::GET | Method::HEAD) {
        return true;
    }
    let Some(origin) = parts.headers.get(header::ORIGIN).and_then(|v| v.to_str().ok()) else {
        return true;
    };
    let host = parts.headers.get(header::HOST).and_then(|v| v.to_str().ok()).unwrap_or("");
    origin.split_once("://").is_some_and(|(_, h)| h == host)
}

impl FromRequestParts<Arc<AppState>> for Auth {
    type Rejection = ApiError;

    async fn from_request_parts(parts: &mut Parts, st: &Arc<AppState>) -> Result<Self, ApiError> {
        let id = cookie(&parts.headers).ok_or_else(ApiError::unauthorized)?;
        let s = st.sessions.get(id).ok_or_else(ApiError::unauthorized)?;
        if !same_origin(parts) {
            return Err(ApiError::forbidden());
        }
        Ok(Auth { user: s.user, admin: s.admin, session: id.to_string() })
    }
}

impl FromRequestParts<Arc<AppState>> for Admin {
    type Rejection = ApiError;

    async fn from_request_parts(parts: &mut Parts, st: &Arc<AppState>) -> Result<Self, ApiError> {
        let bearer = parts
            .headers
            .get(header::AUTHORIZATION)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.strip_prefix("Bearer "));
        if let Some(key) = bearer {
            // every key is compared, so timing doesn't tell which one matched
            let ok = st.cfg.api_keys.iter().fold(false, |ok, k| session::same(k, key) | ok);
            return if ok { Ok(Admin { session_user: None }) } else { Err(ApiError::unauthorized()) };
        }
        let auth = Auth::from_request_parts(parts, st).await?;
        if !auth.admin {
            return Err(ApiError::forbidden());
        }
        Ok(Admin { session_user: Some(auth.user) })
    }
}

fn client_ip(st: &AppState, peer: SocketAddr, headers: &HeaderMap) -> IpAddr {
    if st.cfg.trusted_proxies.contains(&peer.ip()) {
        let fwd = headers.get("x-forwarded-for").and_then(|v| v.to_str().ok());
        if let Some(ip) = fwd.and_then(|v| v.rsplit(',').next()).and_then(|v| v.trim().parse().ok()) {
            return ip;
        }
    }
    peer.ip()
}

fn session_cookie(st: &AppState, value: &str, max_age: u64) -> HeaderValue {
    let secure = if st.cfg.secure_cookies { "; Secure" } else { "" };
    HeaderValue::from_str(&format!("{COOKIE}={value}; Path=/; HttpOnly; SameSite=Lax; Max-Age={max_age}{secure}"))
        .expect("cookie")
}

/// Whether the user is an admin; a suspended account is refused.
async fn role_of(st: &AppState, user: &str) -> Result<bool, ApiError> {
    let list = st.core.json("list-users", &[]).await?;
    let row = list.as_array().and_then(|a| a.iter().find(|u| u["user"] == user)).ok_or_else(ApiError::unauthorized)?;
    if row["suspended"] == true {
        return Err(suspended());
    }
    Ok(row["role"] == "admin")
}

fn suspended() -> ApiError {
    ApiError::new(StatusCode::FORBIDDEN, "this account is suspended")
}

fn ok() -> Json<Value> {
    Json(json!({ "ok": true }))
}

// --- sign-in ---

#[derive(Deserialize)]
struct Login {
    username: String,
    password: String,
}

async fn login(State(st): St, ConnectInfo(peer): ConnectInfo<SocketAddr>, headers: HeaderMap, Json(b): Json<Login>) -> Res<Response> {
    let ip = format!("ip:{}", client_ip(&st, peer, &headers));
    let name = format!("user:{}", b.username);
    if st.limiter.blocked(&ip) || st.limiter.blocked(&name) {
        return Err(ApiError::new(StatusCode::TOO_MANY_REQUESTS, "too many failed sign-ins, try again later"));
    }
    let wrong = || ApiError::new(StatusCode::UNAUTHORIZED, "wrong user name or password");
    if b.username.is_empty() || !b.username.bytes().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit()) {
        st.limiter.fail(&ip);
        return Err(wrong());
    }
    if let Err(f) = st.core.run("check-user-password", &[&b.username], Some(&b.password), SHORT).await {
        if f.code == core::E_SUSPENDED {
            return Err(suspended());
        }
        // an unknown user answers like a wrong password
        if f.code > 0 {
            st.limiter.fail(&ip);
            st.limiter.fail(&name);
            return Err(wrong());
        }
        return Err(f.into());
    }
    st.limiter.clear(&name);
    let admin = role_of(&st, &b.username).await?;
    let id = st.sessions.create(&b.username, admin);
    tracing::info!(user = %b.username, %ip, "signed in");
    let cookie = session_cookie(&st, &id, st.cfg.session_max_hours * 3600);
    Ok(([(header::SET_COOKIE, cookie)], Json(json!({ "user": b.username, "admin": admin }))).into_response())
}

async fn logout(State(st): St, auth: Auth) -> Response {
    st.sessions.remove(&auth.session);
    ([(header::SET_COOKIE, session_cookie(&st, "", 0))], ok()).into_response()
}

async fn me(auth: Auth) -> Json<Value> {
    Json(json!({ "user": auth.user, "admin": auth.admin }))
}

/// Plan limits and usage (measuring disk use takes a moment, so it isn't part of /auth/me).
async fn account(State(st): St, auth: Auth) -> Res {
    Ok(Json(st.core.json("get-user", &[&auth.user]).await?))
}

#[derive(Deserialize)]
struct NewPassword {
    #[serde(default)]
    current: String,
    password: String,
}

async fn change_password(State(st): St, auth: Auth, Json(b): Json<NewPassword>) -> Res {
    if let Err(f) = st.core.run("check-user-password", &[&auth.user], Some(&b.current), SHORT).await {
        return Err(if f.code == core::E_PASSWORD { ApiError::bad("the current password is wrong") } else { f.into() });
    }
    st.core.run("change-user-password", &[&auth.user, "-"], Some(&b.password), SHORT).await?;
    st.sessions.remove_user(&auth.user, Some(&auth.session));
    Ok(ok())
}

#[derive(Deserialize)]
struct Ticket {
    token: String,
}

/// Signs the browser in with a one-time token made by /admin/users/{user}/login-token.
async fn sso(State(st): St, Query(q): Query<Ticket>) -> Res<Response> {
    let user = st.sessions.redeem(&q.token).ok_or_else(|| ApiError::new(StatusCode::UNAUTHORIZED, "this sign-in link is no longer valid"))?;
    let admin = role_of(&st, &user).await?;
    let id = st.sessions.create(&user, admin);
    let cookie = session_cookie(&st, &id, st.cfg.session_max_hours * 3600);
    Ok(([(header::SET_COOKIE, cookie)], Redirect::to("/")).into_response())
}

// --- websites ---

async fn sites(State(st): St, auth: Auth) -> Res {
    Ok(Json(st.core.json("list-sites", &[&auth.user]).await?))
}

async fn site(State(st): St, auth: Auth, Path(domain): Path<String>) -> Res {
    let list = st.core.json("list-sites", &[&auth.user]).await?;
    let found = list.as_array().and_then(|a| a.iter().find(|s| s["domain"] == domain.as_str()));
    found.cloned().map(Json).ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "website not found"))
}

#[derive(Deserialize)]
struct NewSite {
    domain: String,
    #[serde(default)]
    template: Option<String>,
}

async fn add_site(State(st): St, auth: Auth, Json(b): Json<NewSite>) -> Res {
    let domain = b.domain.trim().to_ascii_lowercase();
    let (script, limit) = match b.template.as_deref().unwrap_or("blank") {
        "blank" => ("add-site", SHORT),
        "wordpress" => ("add-wordpress", LONG),
        _ => return Err(ApiError::bad("unknown template")),
    };
    st.core.run(script, &[&auth.user, &domain], None, limit).await?;
    Ok(Json(json!({ "domain": domain })))
}

async fn delete_site(State(st): St, auth: Auth, Path(domain): Path<String>) -> Res {
    st.core.run("delete-site", &[&auth.user, &domain], None, SHORT).await?;
    Ok(ok())
}

#[derive(Deserialize, Default)]
struct Ssl {
    #[serde(default)]
    mode: Option<String>,
}

async fn site_ssl(State(st): St, auth: Auth, Path(domain): Path<String>, body: axum::body::Bytes) -> Res {
    // the body is optional
    let ssl: Ssl = if body.is_empty() { Ssl::default() } else { serde_json::from_slice(&body).map_err(|e| ApiError::bad(e.to_string()))? };
    let mode = ssl.mode.unwrap_or_else(|| "letsencrypt".into());
    st.core.run("generate-ssl", &[&auth.user, &domain, &mode], None, LONG).await?;
    Ok(ok())
}

// --- databases ---

async fn databases(State(st): St, auth: Auth) -> Res {
    Ok(Json(st.core.json("list-dbs", &[&auth.user]).await?))
}

#[derive(Deserialize)]
struct NewDatabase {
    name: String,
    /// Database user that gets access; created first when `password` is given.
    #[serde(default)]
    user: Option<String>,
    #[serde(default)]
    password: Option<String>,
}

async fn add_database(State(st): St, auth: Auth, Json(b): Json<NewDatabase>) -> Res {
    let dbuser = b.user.as_deref().filter(|u| !u.is_empty());
    let created = match (dbuser, b.password.as_deref().filter(|p| !p.is_empty())) {
        (Some(u), Some(p)) => {
            st.core.run("add-db-user", &[&auth.user, u, "-"], Some(p), SHORT).await?;
            true
        }
        _ => false,
    };
    let mut args = vec![auth.user.as_str(), b.name.as_str()];
    args.extend(dbuser);
    if let Err(f) = st.core.run("add-db", &args, None, SHORT).await {
        if created {
            let _ = st.core.run("delete-db-user", &[&auth.user, dbuser.unwrap()], None, SHORT).await;
        }
        return Err(f.into());
    }
    Ok(ok())
}

async fn delete_database(State(st): St, auth: Auth, Path(name): Path<String>) -> Res {
    st.core.run("delete-db", &[&auth.user, &name], None, SHORT).await?;
    Ok(ok())
}

async fn db_users(State(st): St, auth: Auth) -> Res {
    Ok(Json(st.core.json("list-db-users", &[&auth.user]).await?))
}

#[derive(Deserialize)]
struct NewAccount {
    name: String,
    password: String,
}

#[derive(Deserialize)]
struct Password {
    password: String,
}

async fn add_db_user(State(st): St, auth: Auth, Json(b): Json<NewAccount>) -> Res {
    st.core.run("add-db-user", &[&auth.user, &b.name, "-"], Some(&b.password), SHORT).await?;
    Ok(ok())
}

async fn db_user_password(State(st): St, auth: Auth, Path(name): Path<String>, Json(b): Json<Password>) -> Res {
    st.core.run("change-db-user-password", &[&auth.user, &name, "-"], Some(&b.password), SHORT).await?;
    Ok(ok())
}

async fn delete_db_user(State(st): St, auth: Auth, Path(name): Path<String>) -> Res {
    st.core.run("delete-db-user", &[&auth.user, &name], None, SHORT).await?;
    Ok(ok())
}

// --- mail ---

async fn mail_domains(State(st): St, auth: Auth) -> Res {
    Ok(Json(st.core.json("list-mail-domains", &[&auth.user]).await?))
}

#[derive(Deserialize)]
struct NewDomain {
    domain: String,
}

async fn add_mail_domain(State(st): St, auth: Auth, Json(b): Json<NewDomain>) -> Res {
    let domain = b.domain.trim().to_ascii_lowercase();
    st.core.run("add-mail-domain", &[&auth.user, &domain], None, SHORT).await?;
    Ok(Json(json!({ "domain": domain })))
}

async fn delete_mail_domain(State(st): St, auth: Auth, Path(domain): Path<String>) -> Res {
    st.core.run("delete-mail-domain", &[&auth.user, &domain], None, SHORT).await?;
    Ok(ok())
}

async fn mail_users(State(st): St, auth: Auth, Path(domain): Path<String>) -> Res {
    Ok(Json(st.core.json("list-mail-users", &[&auth.user, &domain]).await?))
}

async fn add_mail_user(State(st): St, auth: Auth, Path(domain): Path<String>, Json(b): Json<NewAccount>) -> Res {
    let name = b.name.trim().to_ascii_lowercase();
    st.core.run("add-mail-user", &[&auth.user, &domain, &name, "-"], Some(&b.password), SHORT).await?;
    Ok(ok())
}

async fn mail_user_password(State(st): St, auth: Auth, Path((domain, name)): Path<(String, String)>, Json(b): Json<Password>) -> Res {
    st.core.run("change-mail-user-password", &[&auth.user, &domain, &name, "-"], Some(&b.password), SHORT).await?;
    Ok(ok())
}

async fn delete_mail_user(State(st): St, auth: Auth, Path((domain, name)): Path<(String, String)>) -> Res {
    st.core.run("delete-mail-user", &[&auth.user, &domain, &name], None, SHORT).await?;
    Ok(ok())
}

// --- admin: panel users ---

async fn users(State(st): St, _admin: Admin) -> Res {
    Ok(Json(st.core.json("list-users", &[]).await?))
}

#[derive(Deserialize)]
struct NewUser {
    username: String,
    password: String,
    #[serde(default)]
    email: String,
    #[serde(default)]
    admin: bool,
}

async fn add_user(State(st): St, _admin: Admin, Json(b): Json<NewUser>) -> Res {
    let role = if b.admin { "admin" } else { "user" };
    st.core.run("add-user", &[&b.username, "-", &b.email, role], Some(&b.password), SHORT).await?;
    Ok(Json(json!({ "user": b.username })))
}

async fn delete_user(State(st): St, admin: Admin, Path(user): Path<String>) -> Res {
    if admin.session_user.as_deref() == Some(user.as_str()) {
        return Err(ApiError::bad("you can't delete your own account"));
    }
    st.core.run("delete-user", &[&user], None, LONG).await?;
    st.sessions.remove_user(&user, None);
    Ok(ok())
}

async fn user_password(State(st): St, _admin: Admin, Path(user): Path<String>, Json(b): Json<Password>) -> Res {
    st.core.run("change-user-password", &[&user, "-"], Some(&b.password), SHORT).await?;
    st.sessions.remove_user(&user, None);
    Ok(ok())
}

async fn user(State(st): St, _admin: Admin, Path(user): Path<String>) -> Res {
    Ok(Json(st.core.json("get-user", &[&user]).await?))
}

#[derive(Deserialize)]
struct Limits {
    sites: Option<u32>,
    databases: Option<u32>,
    mailboxes: Option<u32>,
    disk_mb: Option<u32>,
}

async fn user_limits(State(st): St, _admin: Admin, Path(user): Path<String>, Json(b): Json<Limits>) -> Res {
    let args: Vec<String> = [("sites", b.sites), ("dbs", b.databases), ("mailboxes", b.mailboxes), ("disk_mb", b.disk_mb)]
        .into_iter()
        .filter_map(|(k, v)| v.map(|v| format!("{k}={v}")))
        .collect();
    if args.is_empty() {
        return Err(ApiError::bad("no limits given"));
    }
    let mut all = vec![user.as_str()];
    all.extend(args.iter().map(String::as_str));
    st.core.run("set-user-limits", &all, None, SHORT).await?;
    Ok(Json(st.core.json("get-user", &[&user]).await?))
}

async fn suspend_user(State(st): St, _admin: Admin, Path(user): Path<String>) -> Res {
    st.core.run("suspend-user", &[&user], None, SHORT).await?;
    st.sessions.remove_user(&user, None);
    Ok(ok())
}

async fn unsuspend_user(State(st): St, _admin: Admin, Path(user): Path<String>) -> Res {
    st.core.run("unsuspend-user", &[&user], None, SHORT).await?;
    Ok(ok())
}

/// A link that signs a browser in as the user, valid once and for a minute.
async fn login_token(State(st): St, _admin: Admin, Path(user): Path<String>) -> Res {
    match role_of(&st, &user).await {
        Err(e) if e.status == StatusCode::UNAUTHORIZED => return Err(ApiError::new(StatusCode::NOT_FOUND, "user not found")),
        r => r?,
    };
    let token = st.sessions.ticket(&user);
    Ok(Json(json!({ "token": token, "path": format!("/api/sso?token={token}") })))
}

pub async fn sweep(st: Arc<AppState>) {
    let mut tick = tokio::time::interval(Duration::from_secs(60));
    loop {
        tick.tick().await;
        st.sessions.sweep();
        st.limiter.sweep();
    }
}
