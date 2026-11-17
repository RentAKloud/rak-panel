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

T=$(curl -sk "${key[@]}" -X POST $B/admin/users/$U/login-token | sed 's/.*"path":"\([^"]*\)".*/\1/')
check "platform sign-in link works once" sh -c "[ \$(curl -sk -o /dev/null -w '%{http_code}' 'https://127.0.0.1:8083$T') = 303 ] && [ \$(curl -sk -o /dev/null -w '%{http_code}' 'https://127.0.0.1:8083$T') = 401 ]"

expect 200 "platform deletes the account" "${key[@]}" -X DELETE $B/admin/users/$U
expect 401 "session ended with the account" $B/sites
check "nothing left behind" sh -c "! id $U && [ ! -e /home/$U ] && [ ! -e /etc/nginx/sites-enabled/smoke.test.conf ] && [ ! -e /home/vmail/smoke.test ] && [ -z \"\$(mariadb -N -e \"show databases like '${U}%'\")\" ]"

echo
[ $fails -eq 0 ] && echo "all passed" || echo "$fails failed"
exit $fails
