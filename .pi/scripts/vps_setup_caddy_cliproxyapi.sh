#!/usr/bin/env bash
# Debian/Ubuntu VPS with public IPv4. Point the optional DNS name at the VPS first.
# ssh root@<ip> 'bash -s' < ~/.dotfiles/.pi/scripts/vps_setup_caddy_cliproxyapi.sh
# ssh root@<ip> 'bash -s -- ai.example.com' < ~/.dotfiles/.pi/scripts/vps_setup_caddy_cliproxyapi.sh
# After an IP change without reboot: systemctl reload caddy. Update DNS separately.
set -euo pipefail
export LC_ALL=C

die() { echo "$*" >&2; exit 1; }
[[ $# -le 1 ]] || die 'Usage: vps_setup_caddy_cliproxyapi.sh [DNS_NAME]'
dns=${1-}
if (( $# )); then
  label='[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?'
  [[ ${#dns} -le 253 && $dns =~ ^($label[.])+$label$ && ! $dns =~ [.][0-9]+$ ]] || die 'Expected a DNS name such as ai.example.com.'
fi
[[ $EUID == 0 && -f /etc/debian_version && -d /run/systemd/system ]] || die 'Run as root on Debian/Ubuntu with systemd.'
ip=$(/usr/sbin/ip -4 route get 1.1.1.1 | awk '{for (i=1; i<NF; i++) if ($i=="src") {print $(i+1); exit}}')
python3 - "$ip" <<'PY'
import ipaddress, sys
try:
    ip = ipaddress.IPv4Address(sys.argv[1])
except ValueError:
    sys.exit('Expected a public IPv4 address.')
if not ip.is_global or ip.is_multicast or str(ip) != sys.argv[1]:
    sys.exit('Expected a public IPv4 address.')
PY
url=http://127.0.0.1:8317/v1/models
status=$(curl -q --noproxy '*' -sS --max-time 5 -o /dev/null -w '%{http_code}' "$url")
[[ $status == 401 ]] || die "Expected CLIProxyAPI to require authentication on $url; got HTTP $status."

management=/v0/management/auth-files
management_status=$(curl -q --noproxy '*' -sS --max-time 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:8317$management")
# Older installs may have management disabled (404); never publish an unprotected API.
[[ $management_status == 401 || $management_status == 404 ]] || die "Unexpected management HTTP $management_status; refusing to expose it."

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
conf=/etc/caddy/Caddyfile
wrapper=/usr/local/bin/caddy-with-ip
dropin=/etc/systemd/system/caddy.service.d/public-ip.conf
cat > "$work/caddy-with-ip" <<'EOF'
#!/bin/sh
set -eu

# Route lookup uses the kernel's source address without sending a packet.
VPS_IP=$(/usr/sbin/ip -4 route get 1.1.1.1 | awk '{for (i=1; i<NF; i++) if ($i=="src") {print $(i+1); exit}}')
: "${VPS_IP:?No IPv4 source address for Caddy}"
export VPS_IP
exec /usr/bin/caddy "$@"
EOF
cat > "$work/public-ip.conf" <<EOF
[Unit]
Wants=network-online.target

[Service]
ExecStart=
ExecStart=$wrapper run --environ --config $conf
ExecReload=
ExecReload=$wrapper reload --config $conf --force
EOF
for target in "$wrapper" "$dropin"; do
  [[ ! -L $target ]] || die "Refusing to replace symlink $target."
  if [[ -e $target ]] && ! cmp -s "$work/${target##*/}" "$target"; then
    die "Custom $target found; nothing changed."
  fi
done

cat > "$work/Caddyfile" <<'EOF'
{
	default_sni {$VPS_IP}
	servers {
		protocols h1 h2
	}
}

https://{$VPS_IP} {
	tls {
		issuer acme https://acme-v02.api.letsencrypt.org/directory {
			profile shortlived
		}
	}

	@api path /v1/* /v1beta/* /v0/management/*
	handle @api {
		reverse_proxy 127.0.0.1:8317
	}
	handle {
		respond 404
	}
}
EOF

cp "$work/Caddyfile" "$work/ip-only"
if [[ -n $dns ]]; then
  cat >> "$work/Caddyfile" <<EOF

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

# Accept the requested site, known IP-only templates or the package default.
if [[ -L $conf ]]; then die "Refusing to replace symlink $conf."; fi
if [[ -e $conf ]] && ! cmp -s "$conf" "$work/Caddyfile"; then
  stock=$(dpkg-query -W -f='${Conffiles}\n' caddy 2>/dev/null | awk -v p="$conf" '$1 == p {print $2}') || stock=
  old_ip=$(awk '$1 == "default_sni" && $2 ~ /^[0-9.]+$/ {print $2; exit}' "$conf")
  sed 's/{$VPS_IP}/'"${old_ip:-$ip}"'/g' "$work/ip-only" > "$work/static"
  sed '/^[[:space:]]*@api path /d; s|handle @api {|handle /v1/* {|' "$work/static" > "$work/previous"
  sed 's| /v0/management/\*$||' "$work/static" > "$work/previous-beta"
  cmp -s "$conf" "$work/ip-only" || cmp -s "$conf" "$work/static" ||
    cmp -s "$conf" "$work/previous-beta" || cmp -s "$conf" "$work/previous" ||
    [[ -n $stock && $(md5sum < "$conf") == "$stock  -" ]] || die "Custom $conf found; nothing changed."
fi

installed=$(dpkg-query -W -f='${Status}\t${Version}\n' caddy 2>/dev/null | awk -F'\t' '$1 == "install ok installed" {print $2}') || installed=
if [[ -z $installed ]]; then
  ! command -v caddy >/dev/null || die 'Caddy is installed outside dpkg; update it manually.'
  [[ -z $(ss -Hlt 'sport = :80 or sport = :443') ]] || die 'TCP 80 or 443 already in use; nothing changed.'
fi

releases=https://api.github.com/repos/caddyserver/caddy/releases/latest
curl -q -fsSL --retry 2 --max-time 30 "$releases" -o "$work/release.json"
python3 - "$work/release.json" "$(dpkg --print-architecture)" > "$work/asset" <<'PY'
import json, re, sys
with open(sys.argv[1]) as f:
    release = json.load(f)
tag = release['tag_name']
if not re.fullmatch(r'v\d+\.\d+\.\d+', tag):
    sys.exit('Unexpected Caddy release tag.')
name = f'caddy_{tag[1:]}_linux_{sys.argv[2]}.deb'
for asset in release['assets']:
    if asset['name'] == name and re.fullmatch(r'sha256:[0-9a-f]{64}', asset.get('digest') or ''):
        print(tag[1:], f'https://github.com/caddyserver/caddy/releases/download/{tag}/{name}', asset['digest'][7:])
        break
else:
    sys.exit('No checksummed Caddy package for this architecture.')
PY
read -r version download sha < "$work/asset"
if [[ -z $installed ]] || dpkg --compare-versions "$installed" lt "$version"; then
  curl -q --proto '=https' --proto-redir '=https' -fsSL --retry 2 --max-time 120 "$download" -o "$work/caddy.deb"
  printf '%s  %s\n' "$sha" "$work/caddy.deb" | sha256sum -c -
  DEBIAN_FRONTEND=noninteractive dpkg -i --force-confdef --force-confold "$work/caddy.deb" </dev/null
fi

VPS_IP=$ip caddy validate --config "$work/Caddyfile" --adapter caddyfile
if command -v ufw >/dev/null && [[ $(ufw status) == 'Status: active'* ]]; then
  ufw allow 80/tcp comment 'Caddy HTTP ACME'
  ufw allow 443/tcp comment 'Caddy HTTPS'
fi
if ! cmp -s "$work/Caddyfile" "$conf"; then
  install -m 0644 "$work/Caddyfile" "$conf"
fi
install -Dm 0755 "$work/caddy-with-ip" "$wrapper"
install -Dm 0644 "$work/public-ip.conf" "$dropin"
systemctl daemon-reload
systemctl enable caddy
systemctl restart caddy

# Verify each certificate locally without depending on NAT hairpin support.
verify_https() {
  local host=$1 i status beta public_management
  for ((i=0; i<30; i++)); do
    status=$(curl -q --noproxy '*' --connect-to "$host:443:127.0.0.1:443" -s --max-time 3 -o /dev/null -w '%{http_code}' "https://$host/v1/models") || status=000
    if [[ $status == 401 ]]; then
      beta=$(curl -q --noproxy '*' --connect-to "$host:443:127.0.0.1:443" -sS --max-time 3 -o /dev/null -w '%{http_code}' "https://$host/v1beta/models")
      [[ $beta == 401 ]] || die "Expected /v1beta/models to require authentication; got HTTP $beta."
      public_management=$(curl -q --noproxy '*' --connect-to "$host:443:127.0.0.1:443" -sS --max-time 3 -o /dev/null -w '%{http_code}' "https://$host$management")
      [[ $public_management == "$management_status" ]] || die "Expected $management to return $management_status; got HTTP $public_management."
      echo "$host management: HTTP $public_management without credentials (401 = protected, 404 = disabled)."
      return 0
    fi
    sleep 2
  done
  die "HTTPS check failed for $host. Check DNS, journalctl -u caddy and inbound TCP 80/443; leave port 8317 private."
}
verify_https "$ip"
if [[ -n $dns ]]; then verify_https "$dns"; fi
echo 'Verified /v1/models and /v1beta/models require an API key. Allow inbound TCP 80/443 in the provider firewall.'
