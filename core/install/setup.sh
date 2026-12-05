#!/bin/bash
# Sets up a Debian 13 server as a SAC Panel host. Safe to run again.
# Usage: setup.sh FQDN [ADMIN_EMAIL]

fqdn=$1
admin_email=${2:-}

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$DIR/../.." && pwd)
source "$DIR/../lib/helpers.sh"

check_args '1' "$#" 'FQDN [ADMIN_EMAIL]'
need_root
is_domain_format_valid "$fqdn" FQDN
[ -z "$admin_email" ] || is_email_valid "$admin_email"

set -e
export DEBIAN_FRONTEND=noninteractive

echo "###  Packages  ###"
apt-get update -q
debconf-set-selections <<< "postfix postfix/mailname string $fqdn"
debconf-set-selections <<< "postfix postfix/main_mailer_type string 'Internet Site'"
apt-get install -y -q --no-install-recommends \
	curl rsyslog sudo openssl certbot quota \
	nginx \
	postfix dovecot-core dovecot-imapd dovecot-pop3d \
	php-fpm php-cli php-mbstring php-mysql php-xml php-intl php-curl php-gd php-imagick php-zip \
	mariadb-server \
	dbconfig-no-thanks phpmyadmin

php_version=$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;')

echo "###  Panel configuration  ###"
mkdir -p /etc/sac-panel/ssl "$SAC_DATA/users" "$SAC_DATA/acme" "$SAC_DATA/cache"
chmod 700 "$SAC_DATA/users"
cat > "$SAC_CONF" << CONF
FQDN=$fqdn
PHP_VERSION=$php_version
ADMIN_EMAIL=$admin_email
CONF
PHP_VERSION=$php_version

# Self-signed until a real certificate is put in its place
if [ ! -s /etc/sac-panel/ssl/panel.crt ]; then
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -subj "/CN=$fqdn" \
		-addext "subjectAltName=DNS:$fqdn" -keyout /etc/sac-panel/ssl/panel.key -out /etc/sac-panel/ssl/panel.crt 2> /dev/null
	chmod 600 /etc/sac-panel/ssl/panel.key
fi

echo "###  Mail  ###"
getent group vmail > /dev/null || groupadd -g 5000 vmail
id vmail > /dev/null 2>&1 || useradd -u 5000 -g vmail -d /home/vmail -m -s /usr/sbin/nologin vmail
chmod 750 /home/vmail
touch /etc/postfix/vmailbox /etc/postfix/vmailbox_domains /etc/dovecot/passwd
chown root:dovecot /etc/dovecot/passwd
chmod 640 /etc/dovecot/passwd
postmap /etc/postfix/vmailbox
sed "s/<FQDN>/$fqdn/g" "$SAC_TEMPLATES/postfix/main.cf" > /etc/postfix/main.cf
echo "$fqdn" > /etc/mailname
# Mail clients send through port 587 with a login
postconf -M submission/inet="submission inet n - y - - smtpd"
postconf -P submission/inet/syslog_name=postfix/submission submission/inet/smtpd_tls_security_level=encrypt \
	submission/inet/smtpd_sasl_auth_enable=yes submission/inet/smtpd_relay_restrictions=permit_sasl_authenticated,reject
cp "$SAC_TEMPLATES/dovecot/dovecot.conf" /etc/dovecot/dovecot.conf
systemctl restart dovecot postfix

echo "###  Disk quotas  ###"
# Needs /home on a filesystem mounted with usrquota (or ext4 with the quota feature)
home_fs=$(findmnt -n -o TARGET --target /home)
if findmnt -n -o OPTIONS --target /home | grep -qE '(^|,)(usr)?quota(,|$)|usrjquota'; then
	if ! tune2fs -l "$(findmnt -n -o SOURCE --target /home)" 2> /dev/null | grep -q 'features:.*quota'; then
		[ -f "$home_fs/aquota.user" ] || quotacheck -cum "$home_fs"
	fi
	quotaon -u "$home_fs" 2> /dev/null || true
fi
if quotaon -pu "$home_fs" 2> /dev/null | grep -q ' is on'; then
	echo "user quotas are on for $home_fs"
else
	echo "no user quotas on $home_fs (mount it with usrquota for hard disk limits); disk limits are checked from usage"
fi

echo "###  Web  ###"
mkdir -p /etc/nginx/sites-enabled /etc/nginx/snippets /var/log/nginx/domains
cp "$SAC_TEMPLATES/nginx/nginx.conf" "$SAC_TEMPLATES/nginx/fastcgi.conf" /etc/nginx/
cp "$SAC_TEMPLATES/nginx/fastcgi-php.conf" /etc/nginx/snippets/
cp "$SAC_TEMPLATES/nginx/nginx.default.conf" /etc/nginx/sites-enabled/default
sed "s/<FQDN>/$fqdn/g; s/<PHP_VERSION>/$php_version/g" "$SAC_TEMPLATES/nginx/panel.conf" > /etc/nginx/conf.d/sac-panel.conf
nginx -t -q
systemctl enable -q nginx "php$php_version-fpm" mariadb
systemctl restart nginx

echo "###  Panel API  ###"
id sac-panel > /dev/null 2>&1 || useradd -r -d /nonexistent -s /usr/sbin/nologin sac-panel
# The API runs unprivileged and may only run the core scripts as root
echo "sac-panel ALL=(root) NOPASSWD: $ROOT/core/bin/" > /etc/sudoers.d/sac-panel
chmod 440 /etc/sudoers.d/sac-panel
visudo -c -q
if [ ! -f /etc/sac-panel/api.toml ]; then
	cat > /etc/sac-panel/api.toml << CONF
listen = "127.0.0.1:8084"
core_bin = "$ROOT/core/bin"
web_root = "$ROOT/web"
sudo = true
secure_cookies = true
trusted_proxies = ["127.0.0.1"]
# Keys for the billing platform (Authorization: Bearer <key>)
api_keys = []
CONF
	chown root:sac-panel /etc/sac-panel/api.toml
	chmod 640 /etc/sac-panel/api.toml
fi
sed "s|<ROOT>|$ROOT|g" "$SAC_TEMPLATES/systemd/sac-panel-api.service" > /etc/systemd/system/sac-panel-api.service
systemctl daemon-reload
if [ -x "$ROOT/bin/sac-panel-api" ]; then
	systemctl enable -q sac-panel-api
	systemctl restart sac-panel-api
else
	echo "$ROOT/bin/sac-panel-api is missing; the API was not started"
fi

# The scripts for root's shell
echo "export PATH=\$PATH:$ROOT/core/bin" > /etc/profile.d/sac-panel.sh

if [ -z "$(ls "$SAC_DATA/users")" ]; then
	password=$(tr -dc A-Za-z0-9 < /dev/urandom | head -c 20)
	echo "$password" | "$ROOT/core/bin/add-user" admin - "$admin_email" admin
	echo
	echo "Panel: https://$fqdn:8083   user: admin   password: $password"
fi
echo "###  Done  ###"
