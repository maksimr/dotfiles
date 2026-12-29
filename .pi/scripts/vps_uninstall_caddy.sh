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

# Match only the installer templates, including the optional DNS site.
conf=/etc/caddy/Caddyfile
[[ -f $conf && ! -L $conf ]] || die "Missing or symlinked $conf; nothing changed."
ip=$(awk '$1 == "default_sni" {print $2}' "$conf")
dns=
if [[ $ip == '{$VPS_IP}' ]]; then
  dns=$(awk '/^[[:alnum:]]/ && $1 !~ /^https:/ {print $1}' "$conf")
  if [[ -n $dns ]]; then
    label='[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?'
    [[ ${#dns} -le 253 && $dns =~ ^($label[.])+$label$ && ! $dns =~ [.][0-9]+$ ]] || die "Unrecognized DNS name in $conf."
  fi
else
  [[ $ip =~ ^[0-9]+([.][0-9]+){3}$ ]] || die "Unrecognized $conf; nothing changed."
fi
render_config() {
  cat <<EOF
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
  if [[ -n $dns ]]; then
    cat <<EOF

$dns {
	@api path /v1/* /v1beta/* /v0/management/*

	handle @api {
		reverse_proxy 127.0.0.1:8317
	}

	handle {
		respond 404
	}
}
EOF
  fi
}
matches_config() { render_config "$1" | cmp -s "$conf" -; }
matches_config $'@api path /v1/* /v1beta/* /v0/management/*\n\thandle @api' ||
  matches_config $'@api path /v1/* /v1beta/*\n\thandle @api' ||
  matches_config 'handle /v1/*' || die "Custom $conf found; nothing changed."
if systemctl is-active --quiet caddy-api.service; then die 'Caddy API service is in use; nothing changed.'; fi

systemctl disable --now caddy.service
dpkg --remove caddy </dev/null
! command -v caddy >/dev/null || die 'Another Caddy executable remains on PATH.'
echo 'Removed Caddy. Kept configuration, certificates and firewall rules for TCP 80/443.'
