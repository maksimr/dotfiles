#!/usr/bin/env bash
set -euo pipefail

usage() {
    printf '%s\n' \
        "Usage: $0 [-v 2.x|3.x] [-i SSH_KEY | -f PASSWORD_FILE] [-p SSH_PORT] [-u UDP_PORT] [USER@]VPS_IP [SUBNET]" \
        "  $0 203.0.113.10 10.77.43.0/24" \
        "  $0 -v 3.x -u 42173 -i ~/.ssh/id_ed25519 ubuntu@203.0.113.10" \
        'Default protocol: 2.x. Both client apps must support the selected protocol.' \
        'Fresh Ubuntu 24.04 or 26.04, root (default) or passwordless sudo.' \
        'SSH prompts for a password if needed. For -f, install sshpass and verify the host key first.' \
        'Default subnet: random private /24. Supply a private network CIDR up to /29.' \
        'Enables UFW for SSH and the AWG UDP port (default: 51820). Clients tunnel IPv4 only.'
}

ssh_cmd=(ssh)
ssh_args=(-o ServerAliveInterval=30)
version=2.x
udp_port=51820
while getopts ':v:i:f:p:u:h' opt; do
    case $opt in
        v) version=$OPTARG ;;
        i) ssh_args+=(-i "$OPTARG" -o IdentitiesOnly=yes) ;;
        f) ssh_cmd=(sshpass -f "$OPTARG" ssh -o StrictHostKeyChecking=yes -o PreferredAuthentications=password) ;;
        p) ssh_args+=(-p "$OPTARG") ;;
        u) udp_port=$OPTARG ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))
if [[ $version != 2.x && $version != 3.x ]]; then
    echo 'Expected -v 2.x or -v 3.x.' >&2; exit 2
fi
if ! [[ $udp_port =~ ^[1-9][0-9]{0,4}$ ]] || (( udp_port > 65535 )); then
    echo 'Expected -u UDP port from 1 to 65535.' >&2; exit 2
fi
if (( $# < 1 || $# > 2 )); then usage >&2; exit 2; fi
host=$1
[[ $host == *@* ]] || host=root@$host
ip=${host#*@}
subnet=${2-10.$((RANDOM % 256)).$((RANDOM % 256)).0/24}
# OpenSSH passes the remote command through a shell. Only interpolate validated arguments.
if ! [[ $host =~ ^[a-zA-Z_][a-zA-Z0-9_-]*@[0-9]+(\.[0-9]+){3}$ &&
        $subnet =~ ^[0-9]+(\.[0-9]+){3}/[0-9]{1,2}$ ]]; then
    usage >&2; exit 2
fi

run=bash
[[ $host == root@* ]] || run='sudo -n bash'
# Read the actual server-side SSH port before sudo drops SSH_CONNECTION.
remote="$run -s -- $ip $subnet \"\${SSH_CONNECTION##* }\" $version $udp_port"
"${ssh_cmd[@]}" "${ssh_args[@]}" "$host" "$remote" <<'REMOTE'
set -euo pipefail
endpoint=$1 subnet=$2 ssh_port=$3 version=$4 udp_port=$5
fail() { echo "$*" >&2; exit 1; }
# shellcheck source=/dev/null
source /etc/os-release
[[ $ID == ubuntu && ( $VERSION_ID == 24.04 || $VERSION_ID == 26.04 ) ]] || fail 'Expected Ubuntu 24.04 or 26.04.'
conf=/etc/amnezia/amneziawg/awg0.conf
[[ ! -e $conf && ! -e /root/awg ]] || fail 'Existing AmneziaWG files found. Refusing to overwrite them.'
if ip link show awg0 &>/dev/null || [[ -n $(ss -Hlun "sport = :$udp_port") ]]; then
    fail "awg0 or UDP $udp_port is already in use."
fi
nic=$(ip -4 route get 1.1.1.1 | awk 'NR==1 {for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}')
[[ $nic =~ ^[a-zA-Z0-9_.-]+$ && $ssh_port =~ ^[0-9]+$ ]] || fail 'Cannot determine WAN interface or SSH port.'

command -v python3 >/dev/null || fail 'Install python3 on the VPS for subnet validation.'
addresses=$(python3 - "$endpoint" "$subnet" <<'PY'
import json, subprocess, sys
from ipaddress import IPv4Address, IPv4Network
try:
    endpoint = IPv4Address(sys.argv[1])
    net = IPv4Network(sys.argv[2])
except ValueError as e:
    sys.exit(str(e))
if net.prefixlen > 29 or not any(net.subnet_of(IPv4Network(r)) for r in ('10.0.0.0/8','172.16.0.0/12','192.168.0.0/16')):
    sys.exit('Use a private network CIDR with at least six usable addresses, e.g. 10.77.43.0/24.')
routes = json.loads(subprocess.check_output(['ip','-j','-4','route','show','table','all']))
for route in routes:
    dst = route.get('dst', 'default')
    if dst != 'default' and net.overlaps(IPv4Network(dst, strict=False)):
        sys.exit(f'{net} overlaps VPS route {dst}. Choose another subnet.')
if endpoint in net:
    sys.exit('The VPN subnet contains the SSH endpoint.')
print(net[1], net[2], net[3])
PY
)
read -r server pc1 pc2 <<< "$addresses"
echo "Installing AmneziaWG $version on $endpoint:$udp_port, subnet $subnet"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -qy --no-install-recommends ca-certificates curl gpg ufw iptables "linux-headers-$(uname -r)"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
fingerprint=75C9DD72C799870E310542E24166F2C257290828
curl -fsSL "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x$fingerprint" | gpg --dearmor > ppa.gpg
[[ $(gpg --show-keys --with-colons ppa.gpg | awk -F: '$1=="pub"{p=1} p && $1=="fpr"{print $10;p=0}') == "$fingerprint" ]] || fail 'Unexpected Amnezia signing key.'
install -Dm644 ppa.gpg /etc/apt/keyrings/amnezia-ppa.gpg
printf '%s\n' "deb [signed-by=/etc/apt/keyrings/amnezia-ppa.gpg] https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu $VERSION_CODENAME main" > /etc/apt/sources.list.d/amnezia-ppa.list
apt-get update -q
apt-get install -qy --no-install-recommends amneziawg qrencode
modprobe amneziawg

umask 077
mkdir clients
server_key=$(awg genkey)
server_pub=$(awg pubkey <<< "$server_key")
params='Jc = 3
Jmin = 20
Jmax = 60
S1 = 77
S2 = 38
S3 = 39
S4 = 20
H1 = 828867884-1200858192
H2 = 1233374702-1326923509
H3 = 1678992258-1689940433
H4 = 1763420496-1994608738
I1 = <r 93>'
if [[ $version == 3.x ]]; then
    header_key=$(awg genkey)
    params+="
HeaderProtectionKey = $header_key
ContentPaddingAddition = 32-128"
    # Older modules may silently ignore 3.x settings. Check before committing any profiles.
    (
        probe=awgtest$$
        ip link add "$probe" type amneziawg
        trap 'ip link del "$probe"' EXIT
        printf '[Interface]\n%s\n' "$params" | awg setconf "$probe" /dev/stdin 2>/dev/null || fail 'Cannot apply AmneziaWG 3.x settings.'
        live=$(awg showconf "$probe")
        [[ $live == *"HeaderProtectionKey = $header_key"* && $live == *'ContentPaddingAddition = 32-128'* ]] || fail 'The loaded module does not support AmneziaWG 3.x.'
    )
fi
cat > awg0.conf <<EOF
[Interface]
PrivateKey = $server_key
Address = $server/${subnet#*/}
ListenPort = $udp_port
MTU = 1280
PostUp = iptables -t nat -A POSTROUTING -s $subnet -o $nic -j MASQUERADE
PostDown = iptables -t nat -D POSTROUTING -s $subnet -o $nic -j MASQUERADE
$params
EOF

client() {
    local name=$1 addr=$2 key pub
    key=$(awg genkey)
    pub=$(awg pubkey <<< "$key")
    cat >> awg0.conf <<EOF

[Peer]
#_Name = $name
PublicKey = $pub
AllowedIPs = $addr/32
EOF
    cat > "clients/$name.conf" <<EOF
[Interface]
PrivateKey = $key
Address = $addr/32
DNS = 1.1.1.1
MTU = 1280
$params

[Peer]
PublicKey = $server_pub
Endpoint = $endpoint:$udp_port
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 33
EOF
    qrencode -o "clients/$name.png" < "clients/$name.conf"
}
client PC1 "$pc1"
client PC2 "$pc2"

ufw allow "$ssh_port/tcp"
ufw allow "$udp_port/udp"
ufw route deny in on awg0 to 169.254.0.0/16
ufw route allow in on awg0 out on "$nic" from "$subnet"
ufw --force enable
printf '%s\n' 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/99-amneziawg.conf
sysctl -p /etc/sysctl.d/99-amneziawg.conf
install -Dm600 awg0.conf "$conf"
mv -T clients /root/awg
systemctl enable --now awg-quick@awg0
[[ $(awg show awg0 listen-port) == "$udp_port" && $(awg show awg0 peers | wc -l) == 2 ]] || fail 'Check awg-quick@awg0.'
echo "AmneziaWG $version ready at $endpoint:$udp_port/udp. Server $server, subnet $subnet."
echo 'Private client profiles and QR codes: /root/awg/{PC1,PC2}.{conf,png}'
REMOTE
