#!/usr/bin/env bash
set -euo pipefail

usage() {
    printf '%s\n' \
        "Usage: $0 [-v 2.x|3.x] [-i SSH_KEY | -f PASSWORD_FILE] [-p SSH_PORT] [-u UDP_PORT] [USER@]VPS_IP [SUBNET]" \
        "  $0 203.0.113.10 10.77.43.0/24" \
        "  $0 -v 2.x -u 42173 -i ~/.ssh/id_ed25519 ubuntu@203.0.113.10" \
        'Default protocol: 3.x. Both client apps must support the selected protocol.' \
        'Fresh Ubuntu 24.04 or 26.04, root (default) or passwordless sudo.' \
        'SSH prompts for a password if needed. For -f, install sshpass and verify the host key first.' \
        'Default subnet: random private /24. Supply a private network CIDR up to /29.' \
        'Enables UFW for SSH and the AWG UDP port (default: random free port in 10000-59999). Clients tunnel IPv4 only.'
}

ssh_cmd=(ssh)
ssh_args=(-o ServerAliveInterval=30)
version=3.x
udp_port=auto
while getopts ':v:i:f:p:u:h' opt; do
    case $opt in
        v) version=$OPTARG ;;
        i) ssh_args+=(-i "$OPTARG" -o IdentitiesOnly=yes) ;;
        f) ssh_cmd=(sshpass -f "$OPTARG" ssh -o StrictHostKeyChecking=yes -o PreferredAuthentications=password) ;;
        p) ssh_args+=(-p "$OPTARG") ;;
        u)
            udp_port=$OPTARG
            if ! [[ $udp_port =~ ^[1-9][0-9]{0,4}$ ]] || (( udp_port > 65535 )); then
                echo 'Expected -u UDP port from 1 to 65535.' >&2; exit 2
            fi
            ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))
if [[ $version != 2.x && $version != 3.x ]]; then
    echo 'Expected -v 2.x or -v 3.x.' >&2; exit 2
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
if ip link show awg0 &>/dev/null; then fail 'awg0 is already in use.'; fi
candidates=$udp_port
if [[ $udp_port == auto ]]; then
    candidates=$(shuf -i 10000-59999 -n 32 | grep -vxE '51820|51821')
fi
for udp_port in $candidates; do
    busy=$(ss -Huan "sport = :$udp_port")
    [[ -z $busy ]] && break
done
[[ -z $busy ]] || fail "No free AWG UDP port (last tried $udp_port)."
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
params=$(python3 - "$version" <<'PY'
import sys
from random import SystemRandom
from struct import pack

rng = SystemRandom()
v3 = sys.argv[1] == '3.x'
jmin = rng.randint(40, 89)
print(f'Jc = {rng.randint(3, 6)}')
print(f'Jmin = {jmin}')
print(f'Jmax = {jmin + rng.randint(50, 250)}')

# Keep handshake lengths distinct. Header protection needs at least 12 padding bytes.
lengths = set()
handshakes = [(148, 15, 150), (92, 15, 150), (64, 12 if v3 else 8, 55)]
for i, (base, low, high) in enumerate(handshakes, 1):
    pad = rng.choice([n for n in range(low, high + 1) if base + n not in lengths])
    lengths.add(base + pad)
    print(f'S{i} = {pad}')
# Transport lengths are 32 + S4 + 16*k before optional content padding.
reserved = {0} | {size % 16 for size in lengths}
s4 = rng.choice([n for n in range(12 if v3 else 4, 28) if n % 16 not in reserved])
print(f'S4 = {s4}')

if v3:
    headers = range(1, 5)  # HeaderProtectionKey encrypts the message types.
else:
    # Use disjoint ranges within the signed 32-bit limit of Windows clients.
    while True:
        bounds = sorted(rng.sample(range(5, 2**31), 8))
        pairs = list(zip(bounds[::2], bounds[1::2]))
        if all(hi - lo >= 1000 for lo, hi in pairs):
            break
    headers = [f'{lo}-{hi}' for lo, hi in pairs]
for i, header in enumerate(headers, 1):
    print(f'H{i} = {header}')

# Random-only I1 stalled after the handshake. Use bivlked's DNS reply shape,
# with a fresh transaction ID and name label on each transmission.
label = rng.randint(20, 62)
answers = rng.randint(1, 2)
head = pack('!5HB', 0x8580, 1, answers, 0, 0, label)
tail = b'\x04cdns\x06icloud\x03com\x00' + pack('!HH', 1, 1)
ttl = rng.choice((60, 300, 900, 3600))
for _ in range(answers):
    first = rng.choice([n for n in range(1, 224) if n not in (10, 127)])
    tail += pack('!HHHIH4B', 0xc00c, 1, 1, ttl, 4, first,
                 rng.randrange(256), rng.randrange(256), rng.randint(1, 254))
assert len(head) == 11 and len(tail) == 21 + 16 * answers
print(f'I1 = <r 2><b 0x{head.hex()}><rc {label}><b 0x{tail.hex()}>')
PY
)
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
