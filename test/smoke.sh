#!/bin/bash
# End-to-end check of a panel server: core scripts through the API, as the billing platform and as a customer.
# Run as root on the server. Creates and deletes the user "smoketest"; a temporary API key is added to api.toml.

B=https://127.0.0.1:8083/api
U=smoketest
PW="Smoke-$(tr -dc A-Za-z0-9 < /dev/urandom | head -c 16)"
KEY=$(tr -dc a-f0-9 < /dev/urandom | head -c 48)
JAR=$(mktemp)
CONF=/etc/sac-panel/api.toml
fails=0

cp -p $CONF $CONF.smoke
cleanup() {
	curl -sk -o /dev/null -X DELETE -H "Authorization: Bearer $KEY" $B/admin/users/$U
	mv $CONF.smoke $CONF
	systemctl restart sac-panel-api
	rm -f "$JAR"
}
trap cleanup EXIT
sed -i "s/^api_keys = \[/api_keys = [\"$KEY\", /; s/, \]/]/" $CONF
systemctl restart sac-panel-api
sleep 1

# expect STATUS NAME curl-args...
expect() {
	local want=$1 name=$2 got
	shift 2
	got=$(curl -sk -b "$JAR" -c "$JAR" -H 'Content-Type: application/json' -o /tmp/smoke.out -w '%{http_code}' "$@")
	if [ "$got" = "$want" ]; then
		echo "ok    $name"
	else
		echo "FAIL  $name: HTTP $got, wanted $want: $(head -c 200 /tmp/smoke.out)"
		fails=$((fails + 1))
	fi
}
check() { # NAME COMMAND...
	local name=$1
	shift
	if "$@" > /dev/null 2>&1; then echo "ok    $name"; else
		echo "FAIL  $name"
		fails=$((fails + 1))
	fi
}
key=(-H "Authorization: Bearer $KEY")

expect 401 "no session" $B/sites
expect 401 "wrong api key" -H "Authorization: Bearer nope" $B/admin/users
expect 200 "platform creates the account" "${key[@]}" -X POST $B/admin/users -d "{\"username\":\"$U\",\"password\":\"$PW\",\"email\":\"smoke@example.com\"}"
expect 409 "duplicate account" "${key[@]}" -X POST $B/admin/users -d "{\"username\":\"$U\",\"password\":\"$PW\"}"
expect 401 "wrong password" -X POST $B/auth/login -d "{\"username\":\"$U\",\"password\":\"wrong\"}"
expect 200 "sign in" -X POST $B/auth/login -d "{\"username\":\"$U\",\"password\":\"$PW\"}"
expect 403 "customer can't list users" $B/admin/users
expect 403 "cross-site write refused" -X POST -H 'Origin: https://evil.example' $B/sites -d '{"domain":"x.smoke.test"}'

expect 200 "add site" -X POST $B/sites -d '{"domain":"smoke.test"}'
expect 409 "duplicate site" -X POST $B/sites -d '{"domain":"smoke.test"}'
expect 400 "bad domain" -X POST $B/sites -d '{"domain":"bad domain;id"}'
sleep 1
check "site answers over http" curl -sf -H 'Host: smoke.test' http://127.0.0.1/
echo '<?php echo get_current_user();' | runuser -u $U -- tee /home/$U/web/smoke.test/public_html/who.php > /dev/null
check "php runs as the customer" test "$(curl -s -H 'Host: smoke.test' http://127.0.0.1/who.php)" = $U
expect 200 "self-signed https" -X POST $B/sites/smoke.test/ssl -d '{"mode":"self-signed"}'
sleep 1
check "site answers over https" curl -skf --resolve smoke.test:443:127.0.0.1 https://smoke.test/
expect 200 "wordpress site" -X POST $B/sites -d '{"domain":"wp.smoke.test","template":"wordpress"}'
sleep 1
check "wordpress installer is up" sh -c "curl -s -H 'Host: wp.smoke.test' http://127.0.0.1/wp-admin/install.php | grep -q 'WordPress'"

expect 200 "add database + user" -X POST $B/databases -d "{\"name\":\"${U}_db\",\"user\":\"${U}_db\",\"password\":\"$PW\"}"
expect 400 "database outside own prefix" -X POST $B/databases -d '{"name":"other_db"}'
check "database user can log in" mariadb -u${U}_db -p"$PW" ${U}_db -e 'select 1'
check "database user sees no other databases" sh -c "! mariadb -u${U}_db -p'$PW' -e 'use mysql'"

expect 200 "add mail domain" -X POST $B/mail/domains -d '{"domain":"smoke.test"}'
expect 200 "add mailbox" -X POST $B/mail/domains/smoke.test/accounts -d "{\"name\":\"info\",\"password\":\"$PW\"}"
sleep 1
check "mailbox login (dovecot)" doveadm auth test info@smoke.test "$PW"
printf 'Subject: smoke\n\nhello\n' | sendmail -f root@localhost info@smoke.test
sleep 3
check "mail is delivered" sh -c "ls /home/vmail/smoke.test/info/Maildir/new/* "

# plan limits, set to what the account uses now
usage=$(/usr/local/sac-panel/core/bin/get-user $U json)
n() { sed "s/.*\"$1\":\([0-9]*\).*/\1/" <<< "$usage"; }
lim=$(($(n disk_mb) + 30))
expect 200 "platform sets plan limits" "${key[@]}" -X PUT $B/admin/users/$U/limits -d "{\"sites\":$(n sites),\"databases\":$(n dbs),\"mailboxes\":$(n mailboxes),\"disk_mb\":$lim}"
expect 200 "customer sees plan usage" $B/account
check "usage reports the limits" grep -q "\"limit_sites\":$(n sites),.*\"sites\":$(n sites)," /tmp/smoke.out
expect 403 "site limit" -X POST $B/sites -d '{"domain":"three.smoke.test"}'
expect 403 "database limit" -X POST $B/databases -d "{\"name\":\"${U}_three\"}"
expect 403 "mailbox limit" -X POST $B/mail/domains/smoke.test/accounts -d "{\"name\":\"two\",\"password\":\"$PW\"}"
if quotaon -pu "$(findmnt -n -o TARGET --target /home)" 2> /dev/null | grep -q ' is on'; then
	check "disk quota is set" sh -c "quota -w -u $U | awk 'NR > 2 { exit \$4 != $((lim * 1024)) }'"
	check "disk quota stops writes" sh -c "! runuser -u $U -- dd if=/dev/zero of=/home/$U/big bs=1M count=$((lim + 10)) status=none"
	rm -f /home/$U/big
else
	echo "skip  disk quota (no user quotas on /home)"
fi

# suspension
expect 200 "platform suspends the account" "${key[@]}" -X POST $B/admin/users/$U/suspend
expect 401 "suspension ends sessions" $B/sites
sleep 1
check "suspended site shows the notice" sh -c "curl -s -o /tmp/smoke.page -w '%{http_code}' -H 'Host: smoke.test' http://127.0.0.1/who.php | grep -q 503 && grep -q 'temporarily unavailable' /tmp/smoke.page"
expect 403 "suspended account can't sign in" -X POST $B/auth/login -d "{\"username\":\"$U\",\"password\":\"$PW\"}"
expect 403 "no sign-in link while suspended" "${key[@]}" -X POST $B/admin/users/$U/login-token
check "suspended mailbox can't log in" sh -c "! doveadm auth test info@smoke.test '$PW'"
printf 'Subject: smoke\n\nhello\n' > /tmp/smoke.mail
check "suspended mailbox can't send" sh -c "! curl -sk --max-time 20 smtp://127.0.0.1:587 --ssl-reqd -u 'info@smoke.test:$PW' --mail-from info@smoke.test --mail-rcpt info@smoke.test -T /tmp/smoke.mail"
check "suspended account can't add sites (cli)" sh -c "! /usr/local/sac-panel/core/bin/add-site $U four.smoke.test"
expect 200 "platform unsuspends the account" "${key[@]}" -X POST $B/admin/users/$U/unsuspend
sleep 1
check "php runs again" test "$(curl -s -H 'Host: smoke.test' http://127.0.0.1/who.php)" = $U
check "mailbox login again" doveadm auth test info@smoke.test "$PW"
check "mailbox can send again" curl -sk --max-time 20 smtp://127.0.0.1:587 --ssl-reqd -u "info@smoke.test:$PW" --mail-from info@smoke.test --mail-rcpt info@smoke.test -T /tmp/smoke.mail
expect 200 "sign in again" -X POST $B/auth/login -d "{\"username\":\"$U\",\"password\":\"$PW\"}"

T=$(curl -sk "${key[@]}" -X POST $B/admin/users/$U/login-token | sed 's/.*"path":"\([^"]*\)".*/\1/')
check "platform sign-in link works once" sh -c "[ \$(curl -sk -o /dev/null -w '%{http_code}' 'https://127.0.0.1:8083$T') = 303 ] && [ \$(curl -sk -o /dev/null -w '%{http_code}' 'https://127.0.0.1:8083$T') = 401 ]"

expect 200 "platform deletes the account" "${key[@]}" -X DELETE $B/admin/users/$U
expect 401 "session ended with the account" $B/sites
check "nothing left behind" sh -c "! id $U && [ ! -e /home/$U ] && [ ! -e /etc/nginx/sites-enabled/smoke.test.conf ] && [ ! -e /home/vmail/smoke.test ] && [ -z \"\$(mariadb -N -e \"show databases like '${U}%'\")\" ]"

echo
[ $fails -eq 0 ] && echo "all passed" || echo "$fails failed"
exit $fails
