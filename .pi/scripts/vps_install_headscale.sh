#!/usr/bin/env bash
# Install or update the official Headscale package without configuring it.
# ssh root@<ip> 'bash -s' < vps_install_headscale.sh
set -euo pipefail
export LC_ALL=C

die() { echo "$*" >&2; exit 1; }
[[ $# == 0 ]] || die 'Usage: vps_install_headscale.sh (no arguments)'
[[ $EUID == 0 && -f /etc/debian_version && -d /run/systemd/system ]] || die 'Run as root on Debian/Ubuntu with systemd.'
exec 9>/run/lock/vps-install-headscale.lock
flock -n 9 || die 'Another Headscale installation is running.'
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
installed=$(dpkg-query -W -f='${Status} ${Version}' headscale 2>/dev/null | awk '$1 == "install" && $3 == "installed" {print $4}') || installed=
if [[ -z $installed ]]; then
  for path in /etc/headscale /var/lib/headscale; do [[ ! -e $path && ! -L $path ]] || die "Existing $path without an installed package; inspect it first."; done
  ! command -v headscale >/dev/null && ! systemctl cat headscale.service >/dev/null 2>&1 || die 'Found a non-package Headscale installation.'
  [[ -z $(ss -Hlt 'sport = :8080 or sport = :9090 or sport = :50443') ]] || die 'Headscale needs free local TCP ports 8080, 9090 and 50443.'
fi

# GitHub's latest endpoint excludes prereleases. Fetch history only when an upgrade spans minor releases.
python3 - "$installed" "$(dpkg --print-architecture)" > "$work/plan" <<'PY'
import json, re, sys, urllib.request
installed, arch = sys.argv[1:]
api = 'https://api.github.com/repos/juanfont/headscale/releases'
def get(path):
    with urllib.request.urlopen(api + path, timeout=30) as r:
        return json.load(r)
def version(s):
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', s):
        sys.exit('Unexpected version: ' + s)
    return tuple(map(int, s.split('.')))
latest = get('/latest')
target = version(latest['tag_name'].removeprefix('v'))
old = version(installed) if installed else None
releases = [latest] if not old or old < target else []
if old and old < target and old[0] != target[0]:
    sys.exit('Major release change: read the Headscale migration guide before upgrading.')
if old and target[1] > old[1] + 1:
    needed = set(range(old[1]+1, target[1]))
    best = {}
    page = 1
    while True:
        batch = get(f'?per_page=100&page={page}')
        for r in batch:
            if r['draft'] or r['prerelease'] or not re.fullmatch(r'v\d+\.\d+\.\d+', r['tag_name']):
                continue
            v = version(r['tag_name'][1:])
            if v[0] == old[0] and v[1] in needed and (v[1] not in best or v > best[v[1]][0]):
                best[v[1]] = (v, r)
        if len(batch) < 100:
            break
        page += 1
    if best.keys() != needed:
        sys.exit('Missing an intermediate stable release; refusing to skip a database migration.')
    releases = [best[m][1] for m in sorted(best)] + releases
for r in releases:
    tag = r['tag_name']; name = f'headscale_{tag[1:]}_linux_{arch}.deb'
    asset = next((a for a in r['assets'] if a['name'] == name), {})
    digest = asset.get('digest') or ''
    if not re.fullmatch(r'sha256:[a-f0-9]{64}', digest):
        sys.exit(f'No checksummed {name} in release {tag}.')
    print(tag[1:], f'https://github.com/juanfont/headscale/releases/download/{tag}/{name}', digest[7:])
PY
if [[ ! -s $work/plan ]]; then
  echo "Headscale $installed is installed; no update needed."
  exit 0
fi
if [[ -n $installed ]]; then
  python3 -c 'import yaml' 2>/dev/null || die 'Install python3-yaml first (apt install python3-yaml).'
  # Only upgrade a database included in the backup below.
  python3 - <<'PY'
import sys, yaml
with open('/etc/headscale/config.yaml') as f:
    db = yaml.safe_load(f)['database']
if db['type'] != 'sqlite' or db['sqlite']['path'] != '/var/lib/headscale/db.sqlite':
    sys.exit('Nonstandard database: back it up and upgrade manually.')
PY
fi
while read -r version url digest; do
  curl -q --proto '=https' --proto-redir '=https' -fsSL --retry 2 --max-time 180 "$url" -o "$work/headscale.deb"
  printf '%s  %s\n' "$digest" "$work/headscale.deb" | sha256sum -c -
  if [[ -n $installed ]]; then
    backup=$(mktemp -d "/var/backups/headscale-${installed}.XXXXXXXX")
    systemctl stop headscale
    if ! cp -a /etc/headscale /var/lib/headscale "$backup/"; then
      systemctl start headscale; die "Backup failed: $backup. Upgrade cancelled."
    fi
    echo "Backup before $installed -> $version: $backup"
  fi
  DEBIAN_FRONTEND=noninteractive dpkg --force-confold -i "$work/headscale.deb" </dev/null
  systemctl restart headscale
  systemctl is-active --quiet headscale || die 'Headscale failed to start; check journalctl -u headscale.'
  installed=$version
done < "$work/plan"
echo "Installed Headscale $installed. Configuration: /etc/headscale/config.yaml"
