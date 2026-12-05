# SAC Panel

Shared hosting panel: websites (nginx + PHP-FPM), MariaDB databases and mail (Postfix + Dovecot) for many
customers on one Debian 13 server.

| Part | What it is |
|---|---|
| `core/` | Bash scripts that do the work (`core/bin`), their templates and the installer. The single source of truth. |
| `api/` | `sac-panel-api` (Rust, axum): sign-in and a JSON API. Every action runs a `core/bin` script, so the API, the web UI and the command line always agree. |
| `web/` | The panel UI (vanilla JS, pages described in JSON, daisyUI). Served by the API. |
| `deploy.sh` | Builds `api` and `web` and installs everything on a server. |
| `test/smoke.sh` | End-to-end check, run as root on a panel server. |

## Install

```
./deploy.sh root@server panel.example.com admin@example.com
```

It needs Rust (with `rustup target add x86_64-unknown-linux-musl`) and pnpm on your machine; the binary is static.
The files go to `/usr/local/sac-panel`, then `core/install/setup.sh FQDN [ADMIN_EMAIL]` installs and configures
nginx, PHP-FPM, MariaDB, Postfix, Dovecot, certbot and phpMyAdmin from Debian's packages, and prints the password
of the first `admin` user. Later runs without the FQDN only update the files and restart the API.

The panel is at `https://FQDN:8083` (self-signed certificate in `/etc/sac-panel/ssl` until you replace it;
Postfix and Dovecot use the same one). Settings: `/etc/sac-panel/panel.conf` (scripts) and
`/etc/sac-panel/api.toml` (API, see `api/config.example.toml`).

## Hierarchy

The primary customer is known as user, and for each user a Linux system user is created with a home directory
and a separate PHP-FPM pool, so PHP runs as that user and is confined to its home (`open_basedir`).

- `/home/USER/web/DOMAIN/public_html` — the site's files, owned by the user.
- `/var/lib/sac-panel/users/USER/` — what the panel knows about the user: `user.conf`, `web/DOMAIN/` (site
  settings and its nginx server block, linked from `/etc/nginx/sites-enabled`), `mail/DOMAIN/`. Root only; nothing
  the panel trusts lives in the home directory.
- Databases and database users are named `USER_something`; the prefix is what makes them the user's.
- Mails are organized per domain in `/home/vmail/DOMAIN/NAME/Maildir`. Logins are in `/etc/dovecot/passwd`,
  addresses in `/etc/postfix/vmailbox`.

## Command line

The scripts are in root's `PATH`. `USER` is always the first argument; list commands take `json` as last argument;
a password given as `-` is read from stdin.

```
add-user USER PASSWORD [EMAIL] [ROLE]     delete-user USER      list-users
change-user-password USER PASSWORD        check-user-password USER   (password on stdin)
add-site USER DOMAIN                      delete-site USER DOMAIN    list-sites USER
add-wordpress USER DOMAIN                 generate-ssl USER DOMAIN [letsencrypt|self-signed]
add-db USER DBNAME [DBUSER]               delete-db USER DBNAME      list-dbs USER
add-db-user USER DBUSER PASSWORD          delete-db-user USER DBUSER list-db-users USER
change-db-user-password USER DBUSER PASSWORD
add-mail-domain USER DOMAIN               delete-mail-domain USER DOMAIN     list-mail-domains USER
add-mail-user USER DOMAIN NAME PASSWORD   delete-mail-user USER DOMAIN NAME  list-mail-users USER DOMAIN
change-mail-user-password USER DOMAIN NAME PASSWORD
get-user USER                             set-user-limits USER [sites=N] [dbs=N] [mailboxes=N] [disk_mb=N]
suspend-user USER                         unsuspend-user USER
```

### Plan limits and suspension

`set-user-limits` stores the plan in the user's `user.conf` (0 = unlimited). Adding a site, database or mailbox
past its limit, or anything while the disk limit is used up, fails with exit code 8 (HTTP 403). `get-user` shows
the limits next to the usage; disk usage counts the home directory, the user's databases and their mailboxes.

When `/home` is mounted with `usrquota` (`setup.sh` turns quotas on if it is), the disk limit is also a kernel
quota on the home directory, so uploads and PHP stop at the limit. Databases (owned by `mysql`) and mail (owned by
`vmail`) are only counted, not stopped by the quota. Without quotas the limit is only checked when adding things.

`suspend-user` keeps everything but stops it from being used: the websites answer 503 with a notice page, the
PHP pool is switched off, mailbox passwords are disabled (mail is still received) and panel sign-in is refused.
`unsuspend-user` undoes all of it. Admin accounts can't be suspended.

Errors go to stderr as `Error: ...` with the exit codes of `core/lib/helpers.sh` (2 invalid, 3 doesn't exist,
4 exists, ...). The API turns those into HTTP statuses.

## API

`sac-panel-api` runs as the unprivileged user `sac-panel`; sudo lets it run the scripts in `core/bin` and nothing
else. Sessions are a cookie (`POST /api/auth/login`); they are kept in memory, so a restart signs everyone out.

| | |
|---|---|
| `POST /api/auth/login`, `POST /api/auth/logout`, `GET /api/auth/me`, `PUT /api/auth/password` | sign-in |
| `GET/POST /api/sites`, `GET/DELETE /api/sites/{domain}`, `POST /api/sites/{domain}/ssl` | websites (`template`: `blank` or `wordpress`) |
| `GET/POST /api/databases`, `DELETE /api/databases/{name}` | databases |
| `GET/POST /api/database-users`, `DELETE /api/database-users/{name}`, `PUT .../password` | database users |
| `GET/POST /api/mail/domains`, `DELETE /api/mail/domains/{domain}` | mail domains |
| `GET/POST /api/mail/domains/{domain}/accounts`, `DELETE .../{name}`, `PUT .../{name}/password` | mailboxes |
| `GET /api/account` | the signed-in user's plan limits and usage |
| `GET/POST /api/admin/users`, `GET/DELETE /api/admin/users/{user}`, `PUT .../password` | panel users (admins) |
| `PUT /api/admin/users/{user}/limits`, `POST .../suspend`, `POST .../unsuspend` | plan limits (`sites`, `databases`, `mailboxes`, `disk_mb`) and suspension |
| `POST /api/admin/users/{user}/login-token` → `GET /api/sso?token=` | one-time link (60 s) that signs a browser in as the user |

`/api/admin` also accepts `Authorization: Bearer <key>` with a key from `api_keys` in `api.toml`. That is the
door for the billing platform: create the account when a plan is bought, send the customer to the panel with a
login token, set its limits from the plan, suspend it while unpaid and delete it when the plan ends.

## Development

```
cd api && cargo run -- --config config.toml      # copy config.example.toml; sudo = false when run as root
cd web && pnpm dev                               # proxies /api to $SAC_API (default http://127.0.0.1:8084)
```

A page is a JSON file in `web/public/pages` built from the HTML in `web/src/components`. A list is
`{ "loop": true, "fetch": "/sites", "content": "raw:components/..." }`; a form or button with
`data-api="POST /sites"` sends its fields to the API (`web/src/lib.js`).

## Transferring a WordPress site

1. Copy all WordPress files to public_html of your domain.
2. Create a database user and a database. Set the info in wp-config.php
3. To export source database, use `mysqldump DATABASE_NAME > out.sql`
4. To import the dump,

```
mysql -u <username> -p
```

Enter you password, then

```
use <database-name>;
source out.sql;
```

## Useful Commands

```
openssl s_client -connect localhost:25 -servername <DOMAIN> -starttls smtp
```

## Troubleshooting

### mysqli::real_connect(): (HY000/2054): Server sent charset (0) unknown to the client. Please, report to the developers

This error occurs in some versions of mariadb. To fix, comment out the following line in `/etc/mysql/mariadb.conf.d/50-server.cnf`

```
character-set-collations = utf8mb4=uca1400_ai_ci
```