#!/usr/bin/env bash
# Run as root on systemd Linux (glibc 2.17+) to install or update the dynamic-library plugin build.
# Installs and updates enable plugin loading. Only install trusted plugins.
# ssh root@<ip> 'bash -s' < vps_install_cliproxyapi.sh
# Restart cliproxyapi after editing /etc/cliproxyapi/config.yaml:
# systemctl restart cliproxyapi && systemctl is-active cliproxyapi
# To stop:
# systemctl stop cliproxyapi
# To stop it and prevent it from starting after a reboot:
# systemctl disable --now cliproxyapi
set -euo pipefail
umask 077

die() { echo "$*" >&2; exit 1; }
[[ $(uname -s) == Linux && -d /run/systemd/system && $EUID == 0 ]] || die 'Run as root on Linux with systemd.'
case $(uname -m) in
  x86_64) arch=amd64 ;;
  aarch64|arm64) arch=aarch64 ;;
  *) die "Unsupported CPU: $(uname -m)" ;;
esac
bin=/usr/local/bin/cli-proxy-api
conf=/etc/cliproxyapi/config.yaml
unit=/etc/systemd/system/cliproxyapi.service
updating=false
if [[ -f $bin && -x $bin && ! -L $bin && -f $conf && -f $unit ]]; then
  [[ ! -L $conf ]] || die "Refusing to replace symlink: $conf"
  updating=true
else
  for path in "$bin" "${conf%/*}" "$unit" /var/lib/cliproxyapi; do
    [[ ! -e $path && ! -L $path ]] || die "Incomplete or different installation: $path exists; nothing changed."
  done
  if systemctl cat cliproxyapi.service >/dev/null 2>&1; then die 'Service already exists outside this installation.'; fi
fi
for cmd in cmp curl getconf openssl sha256sum tar; do command -v "$cmd" >/dev/null || die "Missing command: $cmd"; done
libc=$(getconf GNU_LIBC_VERSION 2>/dev/null) || libc=
if [[ $libc != 'glibc '* ]] || ! printf '%s\n' 2.17 "${libc#glibc }" | sort -V -C; then
  die 'The plugin build requires glibc 2.17 or newer.'
fi

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
releases=https://github.com/router-for-me/CLIProxyAPI/releases
fetch() { curl --proto '=https' --proto-redir '=https' -fsSL --retry 2 -o "$1" "$2"; }
fetch checksums.txt "$releases/latest/download/checksums.txt"
pattern="^([[:xdigit:]]{64})[[:space:]]+(CLIProxyAPI_([0-9]+\.[0-9]+\.[0-9]+)_linux_${arch}\.tar\.gz)$"
asset=
while IFS= read -r line || [[ -n $line ]]; do
  [[ $line =~ $pattern ]] || continue
  [[ -z $asset ]] || die "Multiple $arch archives in release checksums."
  sha=${BASH_REMATCH[1]} asset=${BASH_REMATCH[2]} version=${BASH_REMATCH[3]}
done < checksums.txt
[[ -n $asset ]] || die "No matching $arch archive in latest release checksums."
download=true
if $updating; then
  # The binary prints its version banner with -h, without starting a server.
  banner=$("$bin" -h 2>&1)
  version_pattern='^CLIProxyAPI Version: v?([0-9]+\.[0-9]+\.[0-9]+),'
  [[ $banner =~ $version_pattern ]] || die 'Cannot determine installed version; nothing changed.'
  installed=${BASH_REMATCH[1]}
  if [[ $installed != "$version" ]] && printf '%s\n' "$version" "$installed" | sort -V -C; then
    download=false
  fi
fi
if $download; then
  fetch "$asset" "$releases/download/v${version}/${asset}"
  printf '%s  %s\n' "$sha" "$asset" | sha256sum -c -
  tar -xzf "$asset" cli-proxy-api
fi
if $updating; then
  # Stage each file on its own filesystem for atomic replacement and rollback.
  stage=$(mktemp -d "${bin%/*}/.cliproxyapi.XXXXXXXX")
  trap 'rm -rf -- "$tmp" "$stage"' EXIT
  cfg=$(mktemp -d "${conf%/*}/.update.XXXXXXXX")
  trap 'rm -rf -- "$tmp" "$stage" "$cfg"' EXIT
  candidate=$bin
  # The portable and plugin builds share the same version banner.
  if $download && ! cmp -s "$bin" cli-proxy-api; then
    candidate=$stage/new
    install -m 0755 cli-proxy-api "$candidate"
    ln "$bin" "$stage/previous"
  fi

  # Edit only direct children of the block-style plugins mapping, not individual plugins.
  awk '
    function finish() {
      if (!indent) indent = "  "
      if (!enabled) print indent "enabled: true"
      if (!dir) print indent "dir: /var/lib/cliproxyapi/plugins"
      inside = 0
    }
    inside && /^[^[:space:]#]/ { finish() }
    /^plugins[[:space:]]*:/ {
      if (found || $0 !~ /:[[:space:]]*(#.*)?$/) exit 1
      inside = found = 1
    }
    inside && /^ +[^ #]/ {
      depth = match($0, /[^ ]/) - 1
      if (!indent) indent = substr($0, 1, depth)
      if (depth == length(indent)) {
        if (/^ +enabled[[:space:]]*:/) {
          sub(/:[[:space:]]*(false|False|FALSE)/, ": true")
          enabled = 1
        }
        if (/^ +dir[[:space:]]*:/) dir = 1
      }
    }
    { print }
    END {
      if (!found) print "plugins:"
      if (!found || inside) finish()
    }
  ' "$conf" > "$cfg/config.yaml" || die 'Expected a single block-style plugins section; nothing changed.'
  "$candidate" -check-config -config "$cfg/config.yaml" | grep -E '"plugins_enabled":[[:space:]]*true' >/dev/null ||
    die 'Cannot validate plugin-enabled config; nothing changed.'
  if ! cmp -s "$conf" "$cfg/config.yaml"; then
    ln "$conf" "$cfg/previous"
    mv -f "$cfg/config.yaml" "$conf"
  elif [[ $candidate == "$bin" ]]; then
    echo "CLIProxyAPI $installed already has plugins enabled."
    exit 0
  fi
  if { [[ $candidate == "$bin" ]] || mv -f "$candidate" "$bin"; } &&
     systemctl restart cliproxyapi.service && systemctl is-active --quiet cliproxyapi.service; then
    echo "CLIProxyAPI updated with plugins enabled."
    exit 0
  fi
  if [[ -f $cfg/previous ]]; then mv -f "$cfg/previous" "$conf"; fi
  if [[ -f $stage/previous && ! $stage/previous -ef $bin ]]; then mv -f "$stage/previous" "$bin"; fi
  systemctl restart cliproxyapi.service || die 'Restored previous installation, but restart failed. Check journalctl -u cliproxyapi.'
  die 'Update failed; restored the previous installation and restarted.'
fi
key=$(openssl rand -hex 32)
management_key=$(openssl rand -hex 32)
read -r server_id < /proc/sys/kernel/random/uuid
install -D -m 0755 cli-proxy-api "$bin"
install -d -m 0700 "${conf%/*}"
cat > "$conf" <<EOF
config-version: 8
server:
  server-id: "$server_id"
  commercial-mode: true
  host: "127.0.0.1"
  port: 8317
management:
  allow-remote: true
  secret-key: "$management_key"
  disable-auto-update-panel: true
access:
  api-keys:
    - "$key"
oauth:
  auth-dir: /var/lib/cliproxyapi/auth
plugins:
  enabled: true
  dir: /var/lib/cliproxyapi/plugins
routing:
  strategy: "round-robin"
  session-affinity: true
  session-affinity-ttl: "1h"
  retry:
    request-retry: 3
    max-retry-interval: 30
observability:
  logs:
    debug: false
    logging-to-file: false
    request-log: false
EOF
cat > "$unit" <<'EOF'
[Unit]
Description=CLIProxyAPI
After=network.target

[Service]
DynamicUser=yes
StateDirectory=cliproxyapi
StateDirectoryMode=0700
WorkingDirectory=/var/lib/cliproxyapi
LoadCredential=config.yaml:/etc/cliproxyapi/config.yaml
ExecStart=/usr/local/bin/cli-proxy-api -config %d/config.yaml
Restart=on-failure
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "$unit"
systemctl daemon-reload
systemctl enable --now cliproxyapi.service
url=http://127.0.0.1:8317/v1/models
for ((i=0; i<20; i++)); do
  status=$(curl --noproxy '*' -s --max-time 2 -o /dev/null -w '%{http_code}' "$url") || status=000
  if [[ $status == 401 ]] && printf 'Authorization: Bearer %s\n' "$key" | curl --noproxy '*' -fsS --max-time 2 -H @- "$url" -o /dev/null && systemctl is-active --quiet cliproxyapi; then
    printf 'Authorization: Bearer %s\n' "$management_key" | curl -q --noproxy '*' -fsS --max-time 3 -H @- http://127.0.0.1:8317/v0/management/auth-files -o /dev/null
    echo "CLIProxyAPI $version is ready at $url. Client and management keys: see $conf."
    exit 0
  fi
  sleep 1
done
die 'Startup check failed. Inspect: journalctl -u cliproxyapi -n 50 --no-pager'
