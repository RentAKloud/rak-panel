#!/bin/bash

# Runs SQL as the local root (unix socket); prints rows tab separated without a header
sql() {
	mariadb -N -B -e "$1" 2> /dev/null
}

# For values inside single quotes
sql_escape() {
	local s=${1//\\/\\\\}
	echo "${s//\'/\\\'}"
}

# For names in LIKE patterns
sql_like() {
	echo "${1//_/\\_}"
}

db_exists() {
	[ -n "$(sql "SELECT 1 FROM information_schema.schemata WHERE schema_name = '$1'")" ]
}

db_user_exists() {
	[ -n "$(sql "SELECT 1 FROM mysql.user WHERE user = '$1' AND host = 'localhost'")" ]
}
