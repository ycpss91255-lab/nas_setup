#!/usr/bin/env python3
import concurrent.futures
import fnmatch
import ipaddress
import os
import random
import socket
import subprocess
import sys
import time

WAIT = float(os.environ.get('VPN_PROBE_WAIT', '1.1'))
ROUNDS = 3
LIMIT = 4096
SPECIAL = [ipaddress.IPv4Network(item) for item in (
    '0.0.0.0/8', '169.254.0.0/16', '192.0.0.0/24', '192.0.2.0/24', '198.18.0.0/15',
    '198.51.100.0/24', '203.0.113.0/24', '240.0.0.0/4')]


def system_language():
    value = os.environ.get('LC_ALL') or os.environ.get('LC_MESSAGES') or os.environ.get('LANG') or ''
    if value not in ('', 'C', 'POSIX') and not value.startswith('C.') and os.environ.get('LANGUAGE'):
        value = os.environ['LANGUAGE'].split(':')[0]
    return 'zh' if value.lower().startswith('zh') else 'en'


language = system_language()


def text(english, chinese):
    return chinese if language == 'zh' else english


def usage():
    return text('''Probe devices on the local network for VPN programs. No login, nothing installed.

Usage
  python3 security/vpn-probe.py --targets ADDRESS|CIDR[,...] [--config FILE] [--lang en|zh]

Options
  --targets LIST  private IPv4 addresses or networks, up to 4096 addresses; required
  --config FILE   read ALLOW lines, default ~/.config/nas_setup/vpn-check.conf
  --lang en|zh    message language, default follows the system
  -h, --help      show this help

Exit status
  0 every listed device has nothing, or only allowed items
  1 something not allowed, a device could not be judged, or no device listed
  2 bad arguments or settings''', '''從區網探測裝置上有沒有 VPN。不登入、不安裝任何東西。

用法
  python3 security/vpn-probe.py --targets 位址|網段[,...] [--config 檔案] [--lang en|zh]

選項
  --targets 清單  私有 IPv4 位址或網段，最多 4096 個位址，必填
  --config 檔案   讀取 ALLOW，預設 ~/.config/nas_setup/vpn-check.conf
  --lang en|zh    訊息語言，預設依系統語言
  -h, --help      顯示說明

結束碼
  0 列出的裝置都沒看到，或只有允許的項目
  1 有未允許的項目、有裝置無法判斷，或沒有列出任何裝置
  2 參數或設定錯誤''')


def die(english, chinese):
    print(text('Error: ', '錯誤：') + text(english, chinese), file=sys.stderr)
    sys.exit(2)


def parse(arguments):
    global language
    for index, argument in enumerate(arguments[:-1]):
        if argument == '--lang' and arguments[index + 1] in ('en', 'zh'):
            language = arguments[index + 1]
    options = {}
    rest = list(arguments)
    while rest:
        name = rest.pop(0)
        if name in ('-h', '--help'):
            print(usage())
            sys.exit(0)
        if name not in ('--targets', '--config', '--lang'):
            die(f'unknown argument {name}', f'不認得 {name}')
        if not rest or not rest[0]:
            die(f'{name} needs a value', f'{name} 缺少內容')
        options[name] = rest.pop(0)
    if options.get('--lang', 'en') not in ('en', 'zh'):
        die('--lang requires en or zh', '--lang 要接 en 或 zh')
    if '--targets' not in options:
        die('--targets is required', '要用 --targets 指定探測對象')
    return options


def targets(value):
    chosen = {}
    for item in value.split(','):
        try:
            network = ipaddress.IPv4Network(item)
        except ValueError:
            die(f'not an IPv4 address or network: {item}', f'不是 IPv4 位址或網段：{item}')
        if not network.is_private or any(network.overlaps(special) for special in SPECIAL):
            die(f'not a private address: {item}', f'不是私有位址：{item}')
        if network.num_addresses > LIMIT:
            die(f'network too large: {item}', f'網段太大：{item}')
        explicit = network.num_addresses == 1
        for address in network.hosts():
            chosen[address] = chosen.get(address, False) or explicit
        if len(chosen) > LIMIT:
            die('too many addresses', '位址太多')
    return [(str(address), chosen[address]) for address in sorted(chosen)]


def allow_rules(path):
    config = path or os.path.join(os.environ.get('XDG_CONFIG_HOME') or os.path.expanduser('~/.config'),
                                  'nas_setup', 'vpn-check.conf')
    if not path and not os.path.exists(config):
        return []
    try:
        with open(config, encoding='utf-8') as handle:
            lines = handle.read().splitlines()
    except (OSError, UnicodeError):
        die(f'cannot read {config}', f'讀不到設定檔 {config}')
    rules = []
    for line in lines:
        if line.startswith('ALLOW='):
            rule = line[len('ALLOW='):].split(',')
            if len(rule) != 3 or not all(rule):
                die('ALLOW must be device,user,name', 'ALLOW 要寫成 主機,使用者,名稱')
            rules.append(rule)
    return rules


def allowed(rules, address, name):
    return any(all(fnmatch.fnmatchcase(value, pattern) for value, pattern in zip((address, '-', name), rule))
               for rule in rules)


def port_list():
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'vpn-ports.conf')
    try:
        with open(path, encoding='utf-8') as handle:
            rows = [line.split() for line in handle if line.strip()]
        ports = [(proto, int(port), group, name) for proto, port, group, name in rows]
    except (OSError, ValueError):
        ports = []
    if not any(group == 'vpn' for _, _, group, _ in ports):
        die(f'cannot read port list {path}', f'讀不到 port 清單 {path}')
    return ports


def udp(address, port):
    started = time.monotonic()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as link:
        link.settimeout(WAIT)
        try:
            link.connect((address, port))
            link.send(b'x')
            link.recv(1)
            state = 'reply'
        except socket.timeout:
            state = 'silent'
        except ConnectionRefusedError:
            state = 'closed'
        except OSError:
            state = 'error'
    time.sleep(max(0, WAIT - (time.monotonic() - started)))
    return state


def tcp(address, port):
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as link:
        link.settimeout(WAIT)
        try:
            link.connect((address, port))
            return 'reply'
        except socket.timeout:
            return 'silent'
        except ConnectionRefusedError:
            return 'closed'
        except OSError:
            return 'error'


def ip_output(*arguments):
    try:
        shown = subprocess.run(['ip', '-4', *arguments], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return shown.stdout if shown.returncode == 0 else None


def absent(address):
    route = ip_output('route', 'get', address)
    if route is None or ' via ' in f' {route} ':
        return False
    neighbour = ip_output('neigh', 'show', address)
    return neighbour is not None and 'lladdr' not in neighbour


def probe(address, ports, controls):
    udp_ports = list(dict.fromkeys(port for proto, port, _, _ in ports if proto == 'udp'))
    seen = {port: [] for port in udp_ports}
    checks = []
    pending = udp_ports
    for _ in range(ROUNDS):
        checks.append(udp(address, controls[0]))
        for port in pending:
            seen[port].append(udp(address, port))
        checks.append(udp(address, controls[1]))
        pending = [port for port in pending if set(seen[port]) == {'silent'}]
        if not pending:
            break
    connected = {port: tcp(address, port) for proto, port, _, _ in ports if proto == 'tcp'}
    clean = set(checks) == {'closed'}
    partly = 'closed' in checks or any('closed' in states for states in seen.values())
    found, suspicious, desktops = [], [], []
    unknown = False
    desktop_unknown = False
    for proto, port, group, name in ports:
        if group == 'desktop':
            if connected[port] == 'reply':
                desktops.append(name)
            elif connected[port] != 'closed':
                desktop_unknown = True
        elif proto == 'tcp':
            if connected[port] == 'reply':
                found.append(name)
            elif connected[port] != 'closed':
                unknown = True
        elif 'reply' in seen[port]:
            found.append(name)
        elif 'closed' not in seen[port]:
            if set(seen[port]) == {'silent'} and clean:
                found.append(name)
            elif set(seen[port]) == {'silent'} and partly:
                suspicious.append(name)
            else:
                unknown = True
    answered = partly or 'reply' in checks or any('reply' in states for states in seen.values()) \
        or any(state in ('reply', 'closed') for state in connected.values())
    return {'found': list(dict.fromkeys(found)), 'suspicious': list(dict.fromkeys(suspicious)),
            'desktops': desktops, 'desktop_unknown': desktop_unknown, 'unknown': unknown, 'answered': answered}


def main(arguments):
    options = parse(arguments)
    chosen = targets(options['--targets'])
    rules = allow_rules(options.get('--config'))
    ports = port_list()
    controls = os.environ.get('VPN_PROBE_CONTROL')
    if controls:
        controls = [int(port) for port in controls.split(',')]
    else:
        used = {port for _, port, _, _ in ports}
        controls = random.sample([port for port in range(20000, 32000) if port not in used], 2)
    print(text(f'Probing {len(chosen)} addresses', f'探測 {len(chosen)} 個位址'), file=sys.stderr, flush=True)

    def visit(target):
        address, explicit = target
        result = probe(address, ports, controls)
        if explicit or result['answered'] or not absent(address):
            return address, result
        return None

    with concurrent.futures.ThreadPoolExecutor(max_workers=32) as pool:
        results = [item for item in pool.map(visit, chosen) if item]
    omitted = len(chosen) - len(results)

    rows, permitted = [], []
    count = {'found': 0, 'suspicious': 0, 'none': 0, 'unknown': 0}
    exceptions = 0
    for address, result in results:
        seen = result['found'] + result['suspicious']
        accepted = [name for name in seen if allowed(rules, address, name)]
        permitted += [f'{address}  {name}' for name in accepted]
        found = [name for name in result['found'] if name not in accepted]
        suspicious = [name for name in result['suspicious'] if name not in accepted]
        exceptions += bool(found or suspicious or result['unknown'])
        note = ''
        if seen and not found and not suspicious:
            found, suspicious = result['found'], result['suspicious']
            note = text('some probes got no answer', '部分探測沒有回應') if result['unknown'] \
                else text('allowed', '已允許')
        if found:
            key, status, kinds = 'found', text('found', '有'), found
        elif suspicious:
            key, status, kinds = 'suspicious', text('suspicious', '可疑'), suspicious
        else:
            key, status, kinds = 'none', text('not seen', '沒看到'), []
            if result['unknown']:
                count['unknown'] += 1
                note = text('undetermined: some probes got no answer (blocked by a firewall, or offline)',
                            '無法判斷：部分探測沒有回應（被防火牆擋住或離線）')
            else:
                note = text('probed ports are closed', '探測的 port 都關閉')
        count[key] += 1
        desktop = ','.join(result['desktops']) or ('?' if result['desktop_unknown'] else '-')
        row = [address, status, ','.join(kinds) or '-', desktop]
        rows.append('  '.join(row + [note] if note else row))

    print('\n## ' + text('Results', '結果'))
    if rows:
        print(text('device  result  program  remote desktop', '裝置  結果  程式種類  遠端桌面'))
    print('\n'.join(rows) or text('none', '無'))
    print('\n## ' + text('Allowed', '已允許'))
    print('\n'.join(permitted) or text('none', '無'))
    if omitted:
        print('\n' + text(f'{omitted} addresses had no answer and no neighbour entry, not listed',
                          f'{omitted} 個位址沒有回應也沒有鄰居紀錄，未列出'))
    total, found, suspicious, none, unknown = (len(rows), count['found'], count['suspicious'],
                                               count['none'], count['unknown'])
    print('\n' + text(
        f'{total} devices: {found} found, {suspicious} suspicious, {none} not seen ({unknown} undetermined)',
        f'總共 {total} 台，有 {found} 台，可疑 {suspicious} 台，沒看到 {none} 台（其中無法判斷 {unknown} 台）'))
    return 0 if total and not exceptions else 1


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        os._exit(130)
