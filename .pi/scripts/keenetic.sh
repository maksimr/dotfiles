#!/usr/bin/env bash
# Keenetic interfaces, IPv4 static routes and DNS routing lists. Requires Python 3 and cryptography >= 44 for NDW4.
exec python3 - "$@" <<'PY'
import argparse
import getpass
import hashlib
import hmac
import http.cookiejar
import ipaddress
import json
import re
import secrets
import sys
import urllib.error
import urllib.request
from base64 import b64decode, b64encode
from urllib.parse import urlsplit

p = argparse.ArgumentParser(prog='keenetic.sh', description='Manage Keenetic interfaces, static IPv4 routes and DNS routing lists. Downloads go to stdout. Omit --password to prompt.')
p.add_argument('command', choices=['interfaces:list', 'routes:download', 'routes:upload', 'routes:move', 'routes:remove', 'routes:remove-all', 'dns:download', 'dns:upload'])
p.add_argument('--host', default='192.168.1.1', help='router host or HTTPS URL (bare host uses HTTP; default: %(default)s)')
p.add_argument('--user', default='admin', help='router username (default: %(default)s)')
p.add_argument('--password')
p.add_argument('--interface', help='required for routes: interface ID or exact description, e.g. PF1')
p.add_argument('--to', help='routes:move only: move all routes from --interface to this interface ID or exact description')
p.add_argument('--list', dest='list_name', help='DNS list name or ID; dns:upload creates or replaces the named list')
p.add_argument('--exclusive-route', choices=('true', 'false'), help='routes:upload only: set or clear the exclusive flag on new and matching routes')
selector = p.add_mutually_exclusive_group()
selector.add_argument('--ip', type=ipaddress.IPv4Address, help='routes:remove only: exact IPv4 host route (/32)')
selector.add_argument('--comment', help='routes:remove only: all routes with this exact comment (text after rem)')
p.add_argument('file', nargs='?', help='routes:upload: .bat file; dns:upload: one domain, IP or CIDR per line')
a = p.parse_intermixed_args()
if a.command.startswith('routes:'):
    if not a.interface:
        p.error('route commands require --interface')
elif a.interface is not None:
    p.error(f'{a.command} does not take --interface')
if a.command == 'routes:move':
    if not (a.to or '').strip():
        p.error('routes:move requires --to')
elif a.to is not None:
    p.error('--to is only valid for routes:move')
if a.command.startswith('dns:'):
    if not (a.list_name or '').strip():
        p.error('DNS commands require --list')
elif a.list_name is not None:
    p.error('--list is only valid for DNS commands')
if a.command.endswith(':upload') != (a.file is not None):
    p.error('uploads require a file; other commands do not take one')
if a.exclusive_route is not None and a.command != 'routes:upload':
    p.error('--exclusive-route is only valid for routes:upload')
if a.command == 'routes:remove':
    if a.ip is None and not (a.comment or '').strip():
        p.error('routes:remove requires --ip or a non-empty --comment')
elif a.ip is not None or a.comment is not None:
    p.error('--ip and --comment are only valid for routes:remove')
base = a.host.rstrip('/') if '://' in a.host else 'http://' + a.host
url = urlsplit(base)
if url.scheme not in ('http', 'https') or not url.hostname or url.username is not None or url.path or url.query or url.fragment:
    p.error('expected a router hostname or http(s)://host[:port]')

# Never forward a login or an admin request to a redirected host.
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None

client = urllib.request.build_opener(NoRedirect(), urllib.request.ProxyHandler({}),
                                     urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
def request(path, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(base + path, data=data, headers={'Content-Type': 'application/json'})
    with client.open(req, timeout=60) as response:
        return response.read()

def login():
    try:
        from cryptography.hazmat.primitives.kdf.argon2 import Argon2id
    except ImportError:
        raise ValueError('NDW4 requires Python package cryptography >= 44')

    try:
        request('/auth')
        return
    except urllib.error.HTTPError as e:
        if e.code != 401:
            raise
        offers = e.headers.get_all('WWW-Authenticate', [])
        if not any(re.search(r'(?:^|,\s*)x-ndw4-interactive\b', offer, re.I) for offer in offers):
            raise ValueError('router does not offer NDW4 authentication')

    # Both intermediate NDW4 replies carry their data in a 401 response.
    def challenge(**fields):
        try:
            request('/auth', {'login': a.user, **fields})
        except urllib.error.HTTPError as e:
            if e.code != 401:
                raise
            data = e.headers.get('X-NDM-Data', '')
            if data and len(data) <= 4096:
                reply = json.loads(b64decode(data, validate=True))
                if isinstance(reply, dict) and reply:
                    return reply
        raise ValueError('NDW4 login rejected')

    pw = a.password if a.password is not None else getpass.getpass('Router password: ')
    nonce = b64encode(secrets.token_bytes(16)).decode('ascii')
    params = challenge(nonce=nonce)
    salt = b64decode(params['salt'], validate=True)
    server = params['nonce']
    rounds, memory = params['iter'], params['memcost']
    if (len(salt) != 16 or type(rounds) is not int or not 1 <= rounds <= 10
            or type(memory) is not int or not 8 <= memory <= 65536
            or not re.fullmatch(r'[!-~]{1,256}', server) or ',' in server or ';' in server):
        raise ValueError('invalid NDW4 challenge')

    key = Argon2id(salt=salt, length=64, iterations=rounds, lanes=1, memory_cost=memory).derive(pw.encode())
    message = (f'login1={a.user},nonce1={nonce};iter2={rounds},memcost2={memory},'
               f'nonce2={server},salt2={params["salt"]};login3={a.user},nonce3={server}')

    def mac(key, text):
        return hmac.digest(key, text.encode(), 'sha3_512')

    client_key = mac(key, 'NDW4 Interactive Client Key')
    stored_key = hashlib.sha3_512(client_key).digest()
    server_key = mac(key, 'NDW4 Interactive Server Key')

    def proof(text):
        masked = bytes(x ^ y for x, y in zip(client_key, mac(stored_key, text)))
        return b64encode(masked).decode('ascii')

    signature = challenge(nonce=server, proof=proof(message))['signature']
    if not hmac.compare_digest(b64decode(signature, validate=True), mac(server_key, message)):
        raise ValueError('invalid NDW4 router signature')
    final = proof(message + ';signature4=' + signature)
    request('/auth', {'login': a.user, 'nonce': server, 'signature-proof': final})

def batch(commands):
    replies = json.loads(request('/rci/', commands))
    if not isinstance(replies, list) or len(replies) != len(commands):
        raise ValueError('unexpected RCI batch response')
    for cmd, reply in zip(commands, replies):
        command = cmd.get('parse')
        while isinstance(cmd, dict) and len(cmd) == 1 and 'status' not in reply:
            k, cmd = next(iter(cmd.items()))
            reply = reply[k]
        statuses = reply['status']
        if not isinstance(statuses, list) or not statuses:
            raise ValueError('missing RCI command status')
        for s in statuses:
            if s.get('status') != 'message':
                message = s.get('message') or str(s)
                raise ValueError(f'{command}: {message}' if command else message)

pattern = re.compile(r'route\s+add\s+([\d.]+)\s+mask\s+([\d.]+)\s+([\d.]+)(?:\s+::\s*rem(?:\s+(.*))?)?', re.I)
def parse_file():
    routes = {}
    with open(a.file, encoding='utf-8-sig') as f:
        for i, line in enumerate(f, 1):
            line = line.strip()
            if not line or re.match(r'^(?:rem\b|::|@echo\s+off$)', line, re.I):
                continue
            m = pattern.fullmatch(line)
            if not m:
                raise ValueError(f'{a.file}:{i}: expected route add ADDRESS mask MASK GATEWAY [:: rem COMMENT]')
            addr, mask, gw, comment = m.groups()
            try:
                net = ipaddress.IPv4Network((addr, mask)); gateway = str(ipaddress.IPv4Address(gw))
                if mask != str(net.netmask):
                    raise ValueError('expected dotted netmask')
            except ValueError as e:
                raise ValueError(f'{a.file}:{i}: {e}') from e
            value = (gateway, comment or '')
            if net in routes and routes[net] != value:
                raise ValueError(f'{a.file}:{i}: conflicting entries for {net}')
            routes[net] = value
    return routes

def remove_command(route):
    if not (route.get('host') or route.get('network')):
        raise ValueError('cannot remove a route without a destination')
    key = {k: route[k] for k in ('host', 'network', 'mask', 'gateway', 'interface', 'metric') if k in route}
    return {'ip': {'route': dict(key, no=True)}}

BATCH_SIZE = 100
DNS_LIST_LIMIT = 300

def apply_batches(batches, operation, verify=None):
    if not batches:
        return
    try:
        for commands in batches:
            batch(commands)
        if verify:
            verify()
        batch([{'system': {'configuration': {'save': {}}}}])
    except Exception:
        print(f'{operation} incomplete: some routes may have changed. Check running routes and save status.', file=sys.stderr)
        raise

def dns_file():
    entries = {}
    with open(a.file, encoding='utf-8-sig') as f:
        for i, line in enumerate(f, 1):
            value = line.strip().lower()
            if not value:
                continue
            try:
                if '/' in value or ':' in value or re.fullmatch(r'[0-9.]+', value):
                    value = str(ipaddress.ip_network(value) if '/' in value else ipaddress.ip_address(value))
                else:
                    value = value.encode('idna').decode('ascii')
                    if len(value) > 253 or not all(re.fullmatch(r'[a-z0-9](?:[a-z0-9-]*[a-z0-9])?', label)
                                                   for label in value.split('.')):
                        raise ValueError('invalid domain')
            except ValueError as e:
                raise ValueError(f'{a.file}:{i}: {e}') from e
            entries[value] = None
    if not entries:
        raise ValueError('refusing to upload an empty DNS list')
    if len(entries) > DNS_LIST_LIMIT:
        raise ValueError(f'{len(entries)} entries exceed the {DNS_LIST_LIMIT}-entry DNS list limit; split the file into separate lists. Nothing uploaded.')
    return entries

def dns_groups():
    groups = json.loads(request('/rci/show/rc/object-group/fqdn'))
    if not isinstance(groups, dict) or not all(isinstance(g, dict) for g in groups.values()):
        raise ValueError('expected configured DNS lists')
    return groups

def dns_list():
    wanted = dns_file() if a.file else None
    login()
    groups = dns_groups()
    matches = [key for key, g in groups.items() if a.list_name in (key, g.get('description'))]
    if len(matches) > 1:
        raise ValueError(f'ambiguous DNS list: {a.list_name}')
    if matches:
        key = matches[0]
    else:
        if wanted is None:
            raise ValueError(f'unknown DNS list: {a.list_name}')
        if not re.fullmatch(r'[\w .()-]+', a.list_name):
            raise ValueError('invalid new DNS list name')
        ids = (f'domain-list{i}' for i in range(len(groups) + 1))
        key = next(k for k in ids if k not in groups)
    group = groups.get(key, {})
    if group.get('exclude'):
        raise ValueError('plain DNS lists cannot represent exclusions')
    current = [item['address'] for item in group.get('include', [])]
    if wanted is None:
        for entry in current:
            print(entry)
        return

    # Keep the group ID so existing DNS routing rules stay attached.
    if not re.fullmatch(r'[\w.-]+', key) or not all(re.fullmatch(r'[\w.:/-]+', v) for v in [*current, *wanted]):
        raise ValueError('invalid DNS list ID or address')
    prefix = f'object-group fqdn {key}'
    batches = []
    if not matches:
        batches.append([{'parse': prefix}])
        batches.append([{'parse': f'{prefix} description "{a.list_name}"'}])
    existing = set(current)
    additions = [{'parse': f'{prefix} include {v}'} for v in wanted if v not in existing]
    removals = [{'parse': f'no {prefix} include {v}'} for v in current if v not in wanted]
    # Free only the slots needed before adding new entries to a full list.
    free = max(0, len(existing) + len(additions) - DNS_LIST_LIMIT)
    for cmds in (removals[:free], additions, removals[free:]):
        batches.extend(cmds[i:i+BATCH_SIZE] for i in range(0, len(cmds), BATCH_SIZE))

    def verify():
        running = dns_groups()[key]
        if not matches and running.get('description') != a.list_name:
            raise ValueError('router did not create the requested DNS list')
        if {v['address'] for v in running.get('include', [])} != wanted.keys():
            raise ValueError('router DNS list differs from upload; configuration not saved')

    apply_batches(batches, 'DNS upload', verify)
    print(f'{a.list_name}: {len(wanted)} entries.', file=sys.stderr)

def interface_id(interfaces, name):
    matches = {i['id'] for i in interfaces.values() if name in (i['id'], i.get('description'))}
    if len(matches) != 1:
        raise ValueError(f'unknown or ambiguous interface: {name}')
    iface = matches.pop()
    if not isinstance(iface, str) or not iface:
        raise ValueError('invalid interface ID')
    return iface

def route_network(route):
    addr = route.get('host') or route.get('network')
    return ipaddress.IPv4Network((addr, route.get('mask', '255.255.255.255')))

def move_routes(src, dst):
    if src == dst:
        raise ValueError('source and destination interfaces must differ')

    def snapshot():
        config = json.loads(request('/rci/show/rc/ip/route'))
        if not isinstance(config, list):
            raise ValueError('expected running IPv4 route list')
        source, target = [], {}
        for route in config:
            route.pop('index', None)
            if route.get('interface') == src:
                source.append(route)
            elif route.get('interface') == dst:
                target.setdefault(route_network(route), []).append(route)
        return source, target

    source, target = snapshot()
    wanted = {}
    for route in source:
        net = route_network(route)
        copy = dict(route, interface=dst)
        if net in wanted or (net in target and target[net] != [copy]):
            raise ValueError(f'{net}: conflicting routes on {src} or {dst}; nothing moved')
        wanted[net] = copy
    additions = [{'ip': {'route': r}} for net, r in wanted.items() if net not in target]
    removals = [remove_command(r) for r in source]

    def check_target(current):
        for net, route in wanted.items():
            if current.get(net) != [route]:
                raise ValueError(f'{net}: expected route not found on {dst}; configuration not saved')

    def batches():
        if additions:
            for i in range(0, len(additions), BATCH_SIZE):
                yield additions[i:i+BATCH_SIZE]
            # Never remove the originals until every copy is present in the running config.
            check_target(snapshot()[1])
        for i in range(0, len(removals), BATCH_SIZE):
            yield removals[i:i+BATCH_SIZE]

    def verify():
        remaining, current = snapshot()
        check_target(current)
        if remaining:
            raise ValueError(f'routes remain on {src}; configuration not saved')

    if source:
        apply_batches(batches(), 'Move', verify)
    print(f'{src} -> {dst}: moved {len(source)} routes.', file=sys.stderr)

def main():
    if a.command.startswith('dns:'):
        return dns_list()
    wanted = parse_file() if a.file else {}
    login()
    interfaces = json.loads(request('/rci/show/interface'))
    if a.command == 'interfaces:list':
        for i in interfaces.values():
            if i.get('global'):
                print(i.get('description') or i['id'])
        return
    iface = interface_id(interfaces, a.interface)
    if a.command == 'routes:move':
        return move_routes(iface, interface_id(interfaces, a.to))
    config = json.loads(request('/rci/show/sc/ip/route'))
    if not isinstance(config, list):
        raise ValueError('expected configured IPv4 route list')
    if a.command in ('routes:remove', 'routes:remove-all'):
        routes = [r for r in config if r.get('interface') == iface]
        if a.ip is not None:
            routes = [r for r in routes if (r.get('host') or r.get('network')) == str(a.ip)
                      and r.get('mask', '255.255.255.255') == '255.255.255.255']
        elif a.comment is not None:
            routes = [r for r in routes if r.get('comment') == a.comment]
        commands = [remove_command(r) for r in routes]
        batches = [commands[i:i+BATCH_SIZE] for i in range(0, len(commands), BATCH_SIZE)]
        apply_batches(batches, 'Removal')
        print(f'{iface}: removed {len(commands)} routes.', file=sys.stderr)
        return
    existing = {}
    lines = []
    for r in config:
        addr = r.get('host') or r.get('network')
        if not addr:
            continue
        net = route_network(r)
        gw = r.get('gateway') or '0.0.0.0'
        existing.setdefault(net, []).append(r)
        if not a.file and r.get('interface') == iface:
            if r.get('reject') or r.get('metric') or not r.get('auto'):
                raise ValueError(f'{net}: .bat cannot preserve this route\'s flags')
            comment = ' '.join(r.get('comment', '').splitlines())
            lines.append(f'route add {net.network_address} mask {net.netmask} {gw}' + (f' :: rem {comment}' if comment else ''))
    if not a.file:
        for line in lines:
            print(line)
        return
    batches = []
    added = updated = 0
    reject = a.exclusive_route == 'true'
    for net, (gw, comment) in wanted.items():
        dest = str(net.network_address)
        route = {'host': dest} if net.prefixlen == 32 else {'network': dest, 'mask': str(net.netmask)}
        route.update(interface=iface, auto=True)
        if gw != '0.0.0.0':
            route['gateway'] = gw
        if comment:
            route['comment'] = comment
        changes = []
        if net in existing:
            matches = [r for r in existing[net] if r.get('interface') == iface and (r.get('gateway') or '0.0.0.0') == gw]
            if any(bool(r.get('reject')) == reject for r in matches):
                continue
            if a.exclusive_route is None or not matches or len(existing[net]) != 1:
                raise ValueError(f'{net} already has a different route; nothing uploaded')
            route = dict(matches[0])  # Keep the router's comment, metric and auto setting.
            route.pop('index', None)
            changes.append(remove_command(route))
            updated += 1
        else:
            added += 1
        if a.exclusive_route is not None:
            route['reject'] = reject
        changes.append({'ip': {'route': route}})
        # Do not split a delete/add pair across requests.
        if not batches or len(batches[-1]) + len(changes) > BATCH_SIZE:
            batches.append([])
        batches[-1].extend(changes)
    apply_batches(batches, 'Upload')
    print(f'{iface}: added {added}, updated {updated}, skipped {len(wanted) - added - updated} existing.', file=sys.stderr)

try:
    main()
except (OSError, ValueError, KeyError, TypeError) as e:
    sys.exit(f'keenetic.sh: {e}')
PY
