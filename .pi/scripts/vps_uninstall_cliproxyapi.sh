#!/usr/bin/env bash
# Remove Caddy first if it proxies this service.
# ssh root@<ip> 'bash -s' < .pi/scripts/vps_uninstall_cliproxyapi.sh
set -euo pipefail
umask 077

die() { echo "$*" >&2; exit 1; }
[[ $(uname -s) == Linux && -d /run/systemd/system && $EUID == 0 ]] || die 'Run as root on Linux with systemd.'
bin=/usr/local/bin/cli-proxy-api
unit=/etc/systemd/system/cliproxyapi.service
conf=/etc/cliproxyapi
state=/var/lib/cliproxyapi
private=/var/lib/private/cliproxyapi
if [[ ! -e $unit && ! -L $unit && ! -e $bin && ! -L $bin ]]; then
  echo 'CLIProxyAPI is not installed at the expected paths.'
  exit 0
fi
[[ -f $unit && ! -L $unit && ! -L $bin && ! -L $conf ]] &&
  grep -Fxq "ExecStart=$bin -config %d/config.yaml" "$unit" &&
  grep -Fxq 'StateDirectory=cliproxyapi' "$unit" || die 'Unrecognized CLIProxyAPI installation; nothing changed.'
# DynamicUser stores the data under /var/lib/private, not in the public symlink.
if [[ -L $state ]]; then
  [[ $(readlink -f "$state") == "$private" ]] || die "Unexpected symlink: $state"
fi
[[ ! -L $private ]] || die "Unexpected symlink: $private"

systemctl disable --now cliproxyapi.service
backup=$(mktemp -d /root/cliproxyapi.XXXXXXXX)
echo "Saving configuration and OAuth data in $backup"
if [[ -d $conf ]]; then mv "$conf" "$backup/config"; fi
if [[ -L $state ]]; then rm -- "$state"; fi
if [[ -d $private ]]; then mv "$private" "$backup/private"; fi
if [[ -d $state ]]; then mv "$state" "$backup/state"; fi
rm -f -- "$unit" "$bin"
systemctl daemon-reload
[[ ! -e $bin && ! -e $unit ]] || die 'CLIProxyAPI removal failed.'
echo 'Removed CLIProxyAPI.'
