#!/bin/bash
# Shared helpers for the scripts in core/bin.

SAC_CONF=${SAC_CONF:-/etc/sac-panel/panel.conf}
SAC_DATA=${SAC_DATA:-/var/lib/sac-panel}
SAC_CORE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SAC_TEMPLATES=$SAC_CORE/templates
export PATH=$SAC_CORE/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

# FQDN, PHP_VERSION, ADMIN_EMAIL (written by install/setup.sh)
[ -r "$SAC_CONF" ] && . "$SAC_CONF"
PHP_VERSION=${PHP_VERSION:-8.4}

# Return codes
OK=0
E_ARGS=1
E_INVALID=2
E_NOTEXIST=3
E_EXISTS=4
E_SUSPENDED=5
E_UNSUSPENDED=6
E_INUSE=7
E_LIMIT=8
E_PASSWORD=9
E_FORBIDEN=10
E_DISABLED=11
E_PARSING=12
E_DISK=13
E_LA=14
E_CONNECT=15
E_FTP=16
E_DB=17
E_RRD=18
E_UPDATE=19
E_RESTART=20

fail() { # CODE MESSAGE
	echo "Error: $2" >&2
	exit "$1"
}

check_result() { # RC MESSAGE [CODE]
	[ "$1" -eq 0 ] || fail "${3:-$1}" "$2"
}

# Argument list checker
check_args() { # MIN COUNT USAGE
	if [ "$1" -gt "$2" ]; then
		echo "Usage: $(basename "$0") $3" >&2
		exit "$E_ARGS"
	fi
}

need_root() {
	[ "$(id -u)" -eq 0 ] || fail "$E_FORBIDEN" "must be run as root"
}

# Serialises scripts that edit the same files
lock() { # NAME
	mkdir -p /run/lock/sac-panel
	exec 9> "/run/lock/sac-panel/$1.lock"
	flock -w 60 9 || fail "$E_INUSE" "another operation is in progress"
}

# --- validation ---

is_user_format_valid() {
	[[ $1 =~ ^[a-z][a-z0-9]{2,15}$ ]] || fail "$E_INVALID" "invalid user name (3-16 chars, a-z and 0-9, starting with a letter) :: $1"
}

# Domain format validator
is_domain_format_valid() {
	local re='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])$'
	if [[ ! $1 =~ $re ]] || [ ${#1} -gt 253 ]; then
		fail "$E_INVALID" "invalid ${2-domain} format :: $1"
	fi
}

# Database and database user names carry the owner's name as prefix
is_db_name_valid() { # USER NAME [OBJECT]
	local re="^$1_[a-z0-9_]{1,40}\$"
	[[ $2 =~ $re ]] || fail "$E_INVALID" "invalid ${3-database} name (must be $1_ followed by a-z, 0-9 or _) :: $2"
}

is_mail_name_valid() {
	[[ $1 =~ ^[a-z0-9]([a-z0-9._-]{0,62}[a-z0-9])?$ ]] || fail "$E_INVALID" "invalid mailbox name :: $1"
}

is_email_valid() {
	[[ $1 =~ ^[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,253}$ ]] || fail "$E_INVALID" "invalid email address :: $1"
}

is_password_valid() {
	if [ ${#1} -lt 8 ] || [ ${#1} -gt 128 ] || [[ $1 =~ [[:cntrl:]] ]]; then
		fail "$E_PASSWORD" "invalid password (8-128 characters, no control characters)"
	fi
}

# Sets $password from the argument; "-" reads it from stdin so it stays out of the process list
get_password() {
	password=$1
	if [ "$password" = "-" ]; then
		IFS= read -r password
	fi
	is_password_valid "$password"
}

# --- users ---

user_dir() { echo "$SAC_DATA/users/$1"; }

is_user_valid() {
	is_user_format_valid "$1"
	[ -f "$(user_dir "$1")/user.conf" ] || fail "$E_NOTEXIST" "user $1 does not exist"
}

is_suspended() { [ "$(get_conf "$(user_dir "$1")/user.conf" SUSPENDED)" = yes ]; }

# For scripts that add things: a suspended account can't
is_user_active() {
	is_user_valid "$1"
	! is_suspended "$1" || fail "$E_SUSPENDED" "account $1 is suspended"
}

as_user() { # USER COMMAND...
	local u=$1
	shift
	runuser -u "$u" -- "$@"
}

# --- KEY=value files (never sourced) ---

get_conf() { # FILE KEY
	awk -F= -v k="$2" '$1 == k { print substr($0, length(k) + 2); exit }' "$1" 2> /dev/null
}

set_conf() { # FILE KEY VALUE
	local tmp
	tmp=$(mktemp "$1.XXXXXX")
	[ -f "$1" ] && awk -F= -v k="$2" '$1 != k' "$1" > "$tmp"
	echo "$2=$3" >> "$tmp"
	mv "$tmp" "$1"
}

# --- plan limits (LIMIT_* in user.conf, 0 or missing = unlimited) ---

# Prints site, database, mailbox and disk (KiB) usage as tab separated values
user_usage() { # USER
	local dir sites dbs boxes home db mail d
	dir=$(user_dir "$1")
	sites=$(find "$dir/web" -mindepth 1 -maxdepth 1 -type d | wc -l)
	dbs=$(sql "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name LIKE '$(sql_like "$1")\\_%'")
	db=$(sql "SELECT IFNULL(SUM(data_length + index_length), 0) DIV 1024 FROM information_schema.tables WHERE table_schema LIKE '$(sql_like "$1")\\_%'")
	boxes=0
	mail=0
	for d in "$dir"/mail/*/; do
		[ -d "$d" ] || continue
		d=$(basename "$d")
		boxes=$((boxes + $(awk -F: -v d="@$d" 'substr($1, length($1) - length(d) + 1) == d' /etc/dovecot/passwd | wc -l)))
		[ -d "/home/vmail/$d" ] && mail=$((mail + $(du -sk "/home/vmail/$d" | cut -f1)))
	done
	if quotas_on; then
		home=$(quota -w -u "$1" 2> /dev/null | awk 'NR > 2 { gsub(/\*/, "", $2); print $2; exit }')
	fi
	[ -n "$home" ] || home=$(du -sk "/home/$1" | cut -f1)
	printf '%s\t%s\t%s\t%s\n' "$sites" "${dbs:-0}" "$boxes" "$((home + ${db:-0} + mail))"
}

home_fs() { findmnt -n -o TARGET --target /home; }
quotas_on() { quotaon -pu "$(home_fs)" 2> /dev/null | grep -q ' is on'; }

# Fails when adding one more KIND (sites|dbs|mailboxes) would pass the plan, or the disk is full
check_limit() { # USER KIND
	local conf max usage n disk
	conf=$(user_dir "$1")/user.conf
	usage=$(user_usage "$1")
	case $2 in
		sites) n=$(cut -f1 <<< "$usage"); max=$(get_conf "$conf" LIMIT_SITES) ;;
		dbs) n=$(cut -f2 <<< "$usage"); max=$(get_conf "$conf" LIMIT_DBS) ;;
		mailboxes) n=$(cut -f3 <<< "$usage"); max=$(get_conf "$conf" LIMIT_MAILBOXES) ;;
	esac
	if [ "${max:-0}" -gt 0 ] && [ "$n" -ge "$max" ]; then
		fail "$E_LIMIT" "plan limit reached: $max ${2/dbs/databases}"
	fi
	max=$(get_conf "$conf" LIMIT_DISK_MB)
	disk=$(cut -f4 <<< "$usage")
	if [ "${max:-0}" -gt 0 ] && [ "$disk" -ge $((max * 1024)) ]; then
		fail "$E_LIMIT" "plan limit reached: disk space ($max MB) is full"
	fi
}

# --- output ---

# Prints tab separated rows from stdin as a table or as JSON.
# COLUMNS: "name name:n name:b name:a" (string, number, yes/no boolean, comma separated list)
print_rows() { # FORMAT COLUMNS
	if [ "$1" != json ]; then
		{ echo "$2" | sed 's/:[nba]//g; s/ /\t/g' | tr a-z A-Z; cat; } | column -t -s "$(printf '\t')"
		return
	fi
	awk -F'\t' -v cols="$2" '
		function str(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return "\"" s "\"" }
		BEGIN { n = split(cols, c, " "); printf "[" }
		{
			printf "%s{", (NR > 1 ? "," : "")
			for (i = 1; i <= n; i++) {
				split(c[i], p, ":")
				v = $i
				if (p[2] == "n") v = (v ~ /^[0-9]+$/) ? v : 0
				else if (p[2] == "b") v = (v == "yes") ? "true" : "false"
				else if (p[2] == "a") {
					m = split(v, a, ","); v = "["
					for (j = 1; j <= m; j++) v = v (j > 1 ? "," : "") str(a[j])
					v = v "]"
				} else v = str(v)
				printf "%s%s:%s", (i > 1 ? "," : ""), str(p[1]), v
			}
			printf "}"
		}
		END { print "]" }'
}

# --- web ---

site_dir() { echo "$(user_dir "$1")/web/$2"; } # USER DOMAIN

# Prints the owner of a web domain, if any
site_owner() {
	local d
	for d in "$SAC_DATA"/users/*/web/"$1"; do
		[ -d "$d" ] && basename "$(dirname "$(dirname "$d")")" && return
	done
}

is_site_valid() { # USER DOMAIN
	is_domain_format_valid "$2"
	[ -f "$(site_dir "$1" "$2")/site.conf" ] || fail "$E_NOTEXIST" "website $2 does not exist"
}

# Writes the site's nginx.conf from the template and its site.conf
render_site_conf() { # USER DOMAIN
	local dir cert key tpl
	dir=$(site_dir "$1" "$2")
	cert=$(get_conf "$dir/site.conf" SSL_CERT)
	key=$(get_conf "$dir/site.conf" SSL_KEY)
	tpl=$SAC_TEMPLATES/nginx/new-site.conf
	is_suspended "$1" && tpl=$SAC_TEMPLATES/nginx/suspended-site.conf
	if [ -n "$cert" ] && [ -r "$cert" ] && [ -r "$key" ]; then
		sed -e 's/^<SSL>//' "$tpl"
	else
		sed -e '/^<SSL>/d' "$tpl"
	fi | sed -e "s|<DOMAIN>|$2|g; s|<USER>|$1|g; s|<CERT>|$cert|g; s|<KEY>|$key|g; s|<TEMPLATES>|$SAC_TEMPLATES|g" > "$dir/nginx.conf"
}

reload_nginx() {
	nginx -t -q 2> /dev/null || return 1
	systemctl reload nginx
}

reload_fpm() {
	"php-fpm$PHP_VERSION" -t 2> /dev/null || return 1
	systemctl reload "php$PHP_VERSION-fpm"
}

# --- mail ---

mail_dir() { echo "$(user_dir "$1")/mail/$2"; } # USER DOMAIN

mail_owner() {
	local d
	for d in "$SAC_DATA"/users/*/mail/"$1"; do
		[ -d "$d" ] && basename "$(dirname "$(dirname "$d")")" && return
	done
}

is_mail_domain_valid() { # USER DOMAIN
	is_domain_format_valid "$2"
	[ -d "$(mail_dir "$1" "$2")" ] || fail "$E_NOTEXIST" "mail domain $2 does not exist"
}

# Removes the lines whose first field (separated by SEP) is KEY, or ends with @KEY when KEY is a domain
drop_lines() { # FILE SEP KEY [domain]
	local tmp
	tmp=$(mktemp "$1.XXXXXX")
	awk -F"$2" -v k="$3" -v dom="$4" '{
		f = $1; sub(/[ \t].*/, "", f)
		if (dom == "" ? f == k : (f == k || substr(f, length(f) - length(k)) == "@" k)) next
		print
	}' "$1" > "$tmp"
	chown --reference="$1" "$tmp"
	chmod --reference="$1" "$tmp"
	mv "$tmp" "$1"
}

source "$SAC_CORE/lib/db.sh"

# Turns IMAP/SMTP sign-in for all of a user's mailboxes off or back on (a "!" in front of the hash)
set_mail_logins() { # USER on|off
	local domains tmp
	domains=$(find "$(user_dir "$1")/mail" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | tr '\n' ' ')
	[ -n "$domains" ] || return 0
	tmp=$(mktemp /etc/dovecot/passwd.XXXXXX)
	awk -F: -v OFS=: -v doms="$domains" -v mode="$2" '
		BEGIN { n = split(doms, d, " "); for (i = 1; i <= n; i++) own["@" d[i]] = 1 }
		{
			at = index($1, "@")
			if (at && (substr($1, at) in own)) {
				sub(/^!/, "", $2)
				if (mode == "off") $2 = "!" $2
			}
			print
		}' /etc/dovecot/passwd > "$tmp"
	chown --reference=/etc/dovecot/passwd "$tmp"
	chmod --reference=/etc/dovecot/passwd "$tmp"
	mv "$tmp" /etc/dovecot/passwd
}
