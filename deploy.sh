#!/bin/bash
# Builds the API and the front end and installs them with core/ on a server.
# Usage: deploy.sh SSH_TARGET [FQDN [ADMIN_EMAIL]]   (FQDN runs core/install/setup.sh, needed the first time)
#        SSH="ssh -F my_config" deploy.sh panel

target=${1:?Usage: deploy.sh SSH_TARGET [FQDN [ADMIN_EMAIL]]}
fqdn=$2
email=$3
SSH=${SSH:-ssh}
DEST=/usr/local/sac-panel
TRIPLE=x86_64-unknown-linux-musl

set -e
cd "$(dirname "$0")"

(cd api && cargo build --release --target $TRIPLE)
(cd web && pnpm install --frozen-lockfile && pnpm build)

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
chmod 755 "$stage"
mkdir -p "$stage/bin"
cp -R core "$stage/core"
cp -R web/dist "$stage/web"
cp api/target/$TRIPLE/release/sac-panel-api "$stage/bin/"

COPYFILE_DISABLE=1 tar -C "$stage" --exclude .DS_Store -czf - . |
	$SSH "$target" "mkdir -p $DEST && rm -rf $DEST/web && tar -xzf - -C $DEST --no-same-owner"
if [ -n "$fqdn" ]; then
	$SSH "$target" "$DEST/core/install/setup.sh $fqdn $email"
else
	$SSH "$target" "systemctl reset-failed sac-panel-api; systemctl restart sac-panel-api"
fi
