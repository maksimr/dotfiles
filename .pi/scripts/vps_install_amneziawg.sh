#!/usr/bin/env bash
# Install or upgrade AmneziaWG 3.x on Ubuntu without migrating VPN profiles.
# ssh root@<ip> 'bash -s' < vps_install_amneziawg.sh
set -euo pipefail
export LC_ALL=C DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l

die() { echo "$*" >&2; exit 1; }
[[ $# == 0 ]] || die 'Usage: vps_install_amneziawg.sh (no arguments)'
[[ $EUID == 0 && -r /etc/os-release ]] || die 'Run as root on Ubuntu.'
. /etc/os-release
[[ $ID == ubuntu ]] || die 'This installer requires Ubuntu.'
exec 9>/run/lock/vps-install-amneziawg.lock
flock -n 9 || die 'Another AmneziaWG installation is running.'

install_awg() {
  apt-get update --error-on=any
  apt-get install -y --no-remove software-properties-common python3-launchpadlib gnupg "linux-headers-$(uname -r)"
  add-apt-repository -y --no-update ppa:amnezia/ppa
  apt-get update --error-on=any

  work=$(mktemp -d)
  trap 'rm -rf -- "$work"' EXIT
  cd "$work"
  apt-get download amneziawg amneziawg-tools amneziawg-dkms
  # The PPA labels even 3.1 builds as 1.0. Check the actual payloads before upgrading.
  dpkg-deb -x ./amneziawg-dkms_*.deb stage
  dpkg-deb -x ./amneziawg-tools_*.deb stage
  module=$(awk -F '"' '/^#define WIREGUARD_VERSION / {print $2}' stage/usr/src/amneziawg-*/version.h)
  [[ $module == 3.* ]] || die "Expected a 3.x kernel module in the PPA, found: $module"
  tools=$(stage/usr/bin/awg --version)
  [[ $tools == 'amneziawg-tools v3.'* ]] || die "Expected AmneziaWG 3.x tools, found: $tools"

  if [[ -d /etc/amnezia/amneziawg ]]; then
    backup=$(mktemp -d /var/backups/amneziawg.XXXXXXXX)
    cp -a /etc/amnezia/amneziawg "$backup/"
    echo "VPN profile backup: $backup"
  fi
  apt-get install -y --no-remove -o Dpkg::Options::=--force-confold ./*.deb
  [[ $(/usr/bin/awg --version) == "$tools" ]] || die 'Installed tools do not match the downloaded package.'
  [[ $(modinfo -F version amneziawg) == "$module" ]] || die "Module $module missing for $(uname -r). Check dkms status."
  echo "Installed $tools; kernel module $module."

  # Never unload a module that may be carrying this SSH session.
  modprobe amneziawg
  read -r active < /sys/module/amneziawg/version
  if [[ $active != "$module" ]]; then
    echo "Still running module $active. Reboot during a maintenance window to activate $module."
  else
    echo "AmneziaWG $active is loaded. VPN profiles were not changed."
  fi
}
install_awg </dev/null
