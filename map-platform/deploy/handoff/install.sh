#!/bin/bash
# Install from a reviewed copy on the Docker host. Configure Coolify separately.
set -euo pipefail
cd "$(dirname "$0")"
channel=$1
project=$2
case "$channel" in production|development) ;; *) exit 2;; esac
[[ $project =~ ^[a-z0-9]{24}$ ]]
test "$(id -u)" = 0
test "$(docker volume inspect --format '{{.Mountpoint}}' "${project}_map-platform-data")" = "/var/lib/docker/volumes/${project}_map-platform-data/_data"
/usr/bin/python3 -I -c 'import yaml'
unit=bicino-handoff@$channel
! systemctl is-active --quiet "$unit.service" || exit 1
target=/opt/bicino-map-handoff/$channel
install -d -m 700 /opt/bicino-map-handoff "$target" /etc/bicino-handoff
install -m 700 handoff.py "$target/"
install -m 600 pre-deploy.sh "$target/"
install -m 644 bicino-handoff@.service /etc/systemd/system/
printf 'PROJECT=%s\n' "$project" > "/etc/bicino-handoff/$channel"
cat >"/etc/systemd/system/$unit.path" <<UNIT
[Unit]
Description=Watch for the Bicino $channel pre-deploy request
After=docker.service

[Path]
PathExists=/var/lib/docker/volumes/${project}_map-platform-data/_data/.bicino-handoff-request
Unit=$unit.service

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemd-analyze verify "$unit.path" "$unit.service"
systemctl enable --now "$unit.path"
systemctl is-active "$unit.path"
