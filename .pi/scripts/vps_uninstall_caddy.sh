#!/usr/bin/env bash
# Remove the Debian package installed by vps_setup_caddy_cliproxyapi.sh.
# ssh root@<ip> 'bash -s' < .pi/scripts/vps_uninstall_caddy.sh
set -euo pipefail

die() { echo "$*" >&2; exit 1; }
[[ $EUID == 0 && -f /etc/debian_version && -d /run/systemd/system ]] || die 'Run as root on Debian/Ubuntu with systemd.'
status=$(dpkg-query -W -f='${db:Status-Status}' caddy 2>/dev/null) || status=not-installed
case $status in
  not-installed|config-files)
    ! command -v caddy >/dev/null || die 'Caddy is installed outside dpkg.'
    echo 'Caddy is not installed.'
    exit 0 ;;
  installed) ;;
  *) die "Unexpected Caddy package state: $status" ;;
esac

# Match only the single-site template and its two earlier API route lists.
conf=/etc/caddy/Caddyfile
[[ -f $conf && ! -L $conf ]] || die "Missing or symlinked $conf; nothing changed."
ip=$(awk '$1 == "default_sni" {print $2}' "$conf")
[[ $ip =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "Unrecognized $conf; nothing changed."
matches_config() {
  cmp -s "$conf" - <<EOF
{
	default_sni $ip
	servers {
		protocols h1 h2
	}
}

https://$ip {
	tls {
		issuer acme https://acme-v02.api.letsencrypt.org/directory {
			profile shortlived
		}
	}

	$1 {
		reverse_proxy 127.0.0.1:8317
	}
	handle {
		respond 404
	}
}
EOF
}
matches_config $'@api path /v1/* /v1beta/* /v0/management/*\n\thandle @api' ||
  matches_config $'@api path /v1/* /v1beta/*\n\thandle @api' ||
  matches_config 'handle /v1/*' || die "Custom $conf found; nothing changed."
if systemctl is-active --quiet caddy-api.service; then die 'Caddy API service is in use; nothing changed.'; fi

systemctl disable --now caddy.service
dpkg --remove caddy </dev/null
! command -v caddy >/dev/null || die 'Another Caddy executable remains on PATH.'
echo 'Removed Caddy. Kept configuration, certificates and firewall rules for TCP 80/443.'
