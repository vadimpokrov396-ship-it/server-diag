#!/usr/bin/env python3
"""win_changes.py <Windows-dir> [days] [ip,ip…] — «почему пропал доступ / Windows не загружается»: частые причины на стороне системы.
Читает реестр и несколько файлов Windows с диска, смонтированного в rescue. Ничего не меняет, сторонних модулей не нужно.
  • удалённый доступ: RDP выключен, порт RDP изменён, служба RDP отключена, брандмауэр закрывает порт;
  • сеть: в Windows прописан не тот IP, появились VPN-адаптеры и сетевые фильтры;
  • загрузка: включён безопасный режим, Windows осталась в режиме установки, запланирована проверка диска (chkdsk);
  • обновления Windows: установка не завершена (доустанавливаются при загрузке) или обновлялись прямо перед сбоем;
  • что меняли перед тем, как сервер перестал работать: установленные программы, новые службы и драйверы
    (VPN, антивирус, сетевой фильтр, RDP Wrapper…) с датой и временем до последней активности системы.
Третий аргумент — IP-адреса сервера, как их видит rescue (через запятую): с ними сверяется IP, прописанный в Windows.
Prints '!! ' lines for problems (их собирает diag_windows_rescue.sh), machine lines 'CHG …', then details."""
import os, re, sys, struct, datetime, collections

try:
    from win_accounts import Hive, filetime, sys_info
except Exception:                       # запускают отдельно от win_accounts.py — проверки реестра недоступны
    Hive = None

NET_CLASS = r'Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'
# что это за программа/драйвер: (вид, как назвать, шаблон). Порядок важен — первое совпадение.
KINDS = [
    ('rdpwrap', 'RDP Wrapper (подмена службы RDP)', r'rdp ?wrap|rdpwrap|superrdp|termsrv ?patch'),
    ('vpn', 'VPN / туннель', r'openvpn|wireguard|wintun|tap-?windows|tap0901|tap-?nord|nordvpn|nordlynx|expressvpn|protonvpn|surfshark|cyberghost|windscribe|mullvad|softether|zerotier|tailscale|hamachi|outline|v2ray|xray|shadowsocks|warp|forticlient|fortinet|anyconnect|globalprotect|hotspot ?shield|psiphon|proxifier|sing-?box|nekoray|nekobox|clash|hiddify|amnezia|ikev2|l2tp|\bvpn\b|proxycap|tun2socks'),
    ('netfilter', 'сетевой фильтр / брандмауэр', r'windivert|npcap|winpcap|ndisrd|netlimiter|glasswire|simplewall|tinywall|zonealarm|comodo|netfilter|nfsdk|ipban|rdpguard|wail2ban|evlwatcher|cyberarms'),
    ('av', 'антивирус', r'kaspersky|\bkl(if|flt|hk|pd)\b|eset|\behdrv\b|avast|\basw\w+|\bavg\b|bitdefender|\b360\b|qihoo|malwarebytes|\bmbam\w*|dr\.?web|norton|symantec|mcafee|sophos|trend ?micro|panda|huorong|tencent|avira|f-secure|webroot'),
    ('virt', 'виртуализация', r'vmware|virtualbox|\bvbox\w*|docker|hyper-?v|\bwsl\b|sandboxie|bluestacks|nox|ldplayer|memu'),
    ('remote', 'удалённый доступ', r'anydesk|teamviewer|rustdesk|parsec|radmin|\bvnc\b|tightvnc|ultravnc|ammyy|splashtop|chrome remote'),
    ('crypt', 'шифрование диска', r'veracrypt|truecrypt|diskcryptor|bestcrypt'),
]
KIND_WHY = {
    'rdpwrap': 'после обновлений Windows RDP Wrapper перестаёт работать и RDP не подключается',
    'vpn': 'VPN забирает весь трафик в туннель или меняет маршруты — сервер перестаёт отвечать по своему адресу',
    'netfilter': 'сетевой фильтр или защита от перебора может закрыть RDP и заблокировать адрес самого клиента',
    'av': 'антивирус со своим брандмауэром часто закрывает входящие подключения, в том числе RDP',
    'virt': 'виртуализация добавляет виртуальные коммутаторы и может перенастроить сетевой адаптер',
    'crypt': 'шифрование системного диска требует ввода пароля до загрузки — без консоли сервер «не загружается»',
}
SUSPECT = ('rdpwrap', 'vpn', 'netfilter', 'av', 'virt', 'crypt')
VIRT_ADAPTER = re.compile(r'tap-?windows|tap0901|wintun|wireguard|openvpn|nord|vpn|zerotier|tailscale|hamachi|hyper-v virtual|vmware|virtualbox|softether|fortinet|cisco anyconnect|pangp|loopback|teredo|isatap|6to4|wan miniport', re.I)


def kind_of(*texts):
    t = ' '.join(x for x in texts if x).lower()
    for k, title, rx in KINDS:
        if re.search(rx, t): return k, title
    return '', ''


def sz(v):
    if not v: return ''
    return v[1].decode('utf-16le', 'replace').split('\0')[0].strip()


def multi(v):
    if not v: return []
    return [x.strip() for x in v[1].decode('utf-16le', 'replace').split('\0') if x.strip()]


def dw(v, default=None):
    if not v or len(v[1]) < 4: return default
    return struct.unpack('<I', v[1][:4])[0]


def fmt(t): return t.strftime('%Y-%m-%d %H:%M') if t else '?'


def ago(t, ref):
    """«за 3 ч» / «за 2 дн.» до последней активности"""
    if not t or not ref: return ''
    h = (ref - t).total_seconds() / 3600
    if h < 0: return 'после последней записи журнала'
    return 'за %d мин' % max(1, round(h * 60)) if h < 1 else 'за %d ч' % round(h) if h < 48 else 'за %d дн.' % round(h / 24)


# ---------------------------------------------------------------- удалённый доступ
def check_rdp(h, cs, out):
    ts = h.values(h.key(cs + r'\Control\Terminal Server'))
    port_k = h.key(cs + r'\Control\Terminal Server\WinStations\RDP-Tcp'); pv = h.values(port_k)
    port = dw(pv.get('PortNumber'), 3389) or 3389
    deny = dw(ts.get('fDenyTSConnections'), 0)
    svc = h.values(h.key(cs + r'\Services\TermService')); start = dw(svc.get('Start'), 3)
    out['det'].append('RDP: %s, порт %d, проверка подлинности на уровне сети (NLA) %s, служба TermService — %s' % (
        'ВЫКЛЮЧЕН' if deny else 'включён', port, 'включена' if dw(pv.get('UserAuthentication'), 0) else 'выключена',
        {2: 'автозапуск', 3: 'вручную (норма)', 4: 'ОТКЛЮЧЕНА'}.get(start, 'тип запуска %s' % start)))
    if deny: out['bad'].append(('rdp_off', 'удалённый рабочий стол (RDP) выключен в настройках Windows — подключиться по RDP нельзя, пока его не включат (fDenyTSConnections=1)'))
    if start == 4: out['bad'].append(('rdp_svc_off', 'служба удалённых рабочих столов (TermService) отключена — RDP не работает'))
    if port != 3389:
        out['warn'].append(('rdp_port', 'порт RDP изменён на %d (изменено %s UTC) — подключаться нужно к адресу IP:%d; частая причина «RDP перестал работать»: порт не открыт в брандмауэре или клиент подключается на старый порт' % (port, fmt(port_k and port_k['ts']), port)))
    return port, bool(deny)


def check_firewall(h, cs, port, out):
    base = cs + r'\Services\SharedAccess\Parameters\FirewallPolicy'
    on = {}
    for prof, name in (('DomainProfile', 'доменный'), ('StandardProfile', 'частный'), ('PublicProfile', 'общий')):
        v = h.values(h.key(base + '\\' + prof)); on[name] = dw(v.get('EnableFirewall'), 1)
        if dw(v.get('DoNotAllowExceptions'), 0): out['bad'].append(('fw_all_blocked', 'брандмауэр Windows (%s профиль) в режиме «блокировать все входящие подключения, включая разрешённые» — RDP закрыт' % name))
    rules = h.values(h.key(base + r'\FirewallRules'))
    allow = block = rdp_builtin = 0; blocks = []
    for name, v in rules.items():
        r = sz(v); f = dict(p.split('=', 1) for p in r.split('|') if '=' in p)
        if f.get('Active', '').upper() != 'TRUE' or f.get('Dir', '').lower() != 'in': continue
        ports = [p.strip() for p in f.get('LPort', '').split(',')]
        hit = str(port) in ports or any('-' in p and p.replace('-', '').isdigit() and int(p.split('-')[0]) <= port <= int(p.split('-')[1]) for p in ports)
        if name.startswith('RemoteDesktop-UserMode-In-TCP'): rdp_builtin = 1
        if not hit: continue
        if f.get('Action', '').lower() == 'block': block += 1; blocks.append(f.get('Name', name)[:60])
        elif f.get('Action', '').lower() == 'allow': allow += 1
    out['det'].append('Брандмауэр Windows: ' + ', '.join('%s профиль — %s' % (k, 'включён' if v else 'выключен') for k, v in on.items()) +
                      '; правил, разрешающих порт %d: %d, запрещающих: %d' % (port, allow, block))
    any_on = any(on.values())
    if block: out['bad'].append(('fw_block_rdp', 'в брандмауэре Windows есть включённое правило, ЗАПРЕЩАЮЩЕЕ входящие подключения на порт RDP %d («%s») — запрет сильнее разрешения, RDP закрыт' % (port, '», «'.join(blocks[:2]))))
    elif any_on and not allow and rules:
        out['warn'].append(('fw_no_rdp_rule', 'брандмауэр Windows включён, а включённого правила, разрешающего порт RDP %d, нет%s — входящие подключения по RDP закрыты' % (port, '' if port == 3389 else ' (порт RDP меняли, а в брандмауэре открыт только старый 3389)')))


# ---------------------------------------------------------------- сеть
def check_network(h, cs, rescue_ips, out):
    adapters = []
    for k in h.subkeys(h.key(cs + '\\' + NET_CLASS)):
        v = h.values(k); desc = sz(v.get('DriverDesc'))
        if not desc: continue
        adapters.append({'desc': desc, 'prov': sz(v.get('ProviderName')), 'guid': sz(v.get('NetCfgInstanceId')).lower(), 'ts': k['ts'], 'virt': bool(VIRT_ADAPTER.search(desc))})
    real = [a for a in adapters if not a['virt']]; virt = [a for a in adapters if a['virt'] and not re.search(r'wan miniport|teredo|isatap|6to4|loopback', a['desc'], re.I)]
    if adapters: out['det'].append('Сетевые адаптеры: ' + '; '.join('%s%s' % (a['desc'], ' [виртуальный, добавлен %s UTC]' % fmt(a['ts']) if a['virt'] else '') for a in real + virt))
    for a in virt: out['adapters'].append(a)
    ifs = h.key(cs + r'\Services\Tcpip\Parameters\Interfaces'); static = []; dhcp = 0; lines = []
    for k in h.subkeys(ifs):
        v = h.values(k); ad = next((a for a in adapters if a['guid'] == k['name'].lower()), None)
        if ad and ad['virt']: continue
        ips = [x for x in multi(v.get('IPAddress')) if x and x != '0.0.0.0']; gw = multi(v.get('DefaultGateway'))
        if dw(v.get('EnableDHCP'), 0):
            if sz(v.get('DhcpIPAddress')) not in ('', '0.0.0.0'): dhcp += 1; lines.append('%s: DHCP, последний адрес %s' % (ad['desc'] if ad else k['name'], sz(v.get('DhcpIPAddress'))))
        elif ips:
            static += ips; lines.append('%s: вручную %s, шлюз %s (изменено %s UTC)' % (ad['desc'] if ad else k['name'], ', '.join(ips), ', '.join(gw) or 'НЕ ЗАДАН', fmt(k['ts'])))
            if not gw: out['warn'].append(('net_no_gw', 'у сетевого адаптера с адресом %s в Windows не задан шлюз по умолчанию — сервер недоступен из интернета' % ips[0]))
    if lines: out['det'].append('Настройки IP в Windows: ' + '; '.join(lines))
    mine = [x for x in rescue_ips if x and not x.startswith(('127.', '169.254.', '10.', '192.168.'))]
    if static and mine and not dhcp and not set(static) & set(mine):
        out['bad'].append(('net_wrong_ip', 'в Windows вручную прописан адрес %s, а у сервера адрес %s — с такими настройками сети сервер недоступен' % (', '.join(static[:3]), ', '.join(mine[:3]))))


# ---------------------------------------------------------------- загрузка
def check_boot(h, cs, out):
    sb = h.key(cs + r'\Control\SafeBoot\Option')
    if sb and h.values(sb).get('OptionValue'):
        ov = dw(h.values(sb).get('OptionValue'), 0)
        out['bad'].append(('safeboot', 'Windows настроена загружаться в БЕЗОПАСНОМ режиме (%s) — в нём сеть и RDP обычно не работают; так бывает после msconfig' % {1: 'минимальный, без сети', 2: 'с сетью', 3: 'восстановление служб каталогов'}.get(ov, 'значение %s' % ov)))
    be = multi(h.values(h.key(cs + r'\Control\Session Manager')).get('BootExecute'))
    extra = [x for x in be if x.lower().replace(' ', '') != 'autocheckautochk*']
    chk = [x for x in be if re.search(r'autochk|chkdsk|autocheck', x, re.I) and x.lower().replace(' ', '') != 'autocheckautochk*']
    if chk: out['warn'].append(('chkdsk_planned', 'при следующей загрузке запланирована проверка диска (chkdsk: %s) — на больших дисках она идёт часами, всё это время сервер не отвечает по сети и выглядит как «не загружается». Прерывать её нельзя' % '; '.join(chk)[:120]))
    other = [x for x in extra if x not in chk]
    if other: out['info'].append('при загрузке запускается программа: %s' % '; '.join(other)[:160])
    st = h.values(h.key('Setup'))
    if dw(st.get('SystemSetupInProgress'), 0) or dw(st.get('OOBEInProgress'), 0) or dw(st.get('SetupType'), 0):
        out['warn'].append(('setup_mode', 'Windows осталась в режиме установки/первичной настройки (Setup: SystemSetupInProgress=%s, OOBEInProgress=%s, SetupType=%s) — установка или sysprep не завершены, до входа система не дойдёт без консоли' % (dw(st.get('SystemSetupInProgress'), 0), dw(st.get('OOBEInProgress'), 0), dw(st.get('SetupType'), 0))))
    cc = h.values(h.key(cs + r'\Control\CrashControl'))
    if dw(cc.get('AutoReboot'), 1) == 0: out['info'].append('автоперезагрузка после синего экрана выключена — после сбоя сервер стоит на синем экране, пока его не перезагрузят')


# ---------------------------------------------------------------- обновления Windows
def check_updates(win, since, last, out):
    try: sw = Hive(os.path.join(win, 'System32', 'config', 'SOFTWARE'))
    except Exception: return
    cbs = r'Microsoft\Windows\CurrentVersion\Component Based Servicing'
    pending = [n for n, k in (('RebootPending', sw.key(cbs + r'\RebootPending')), ('PackagesPending', sw.key(cbs + r'\PackagesPending')), ('RebootInProgress', sw.key(cbs + r'\RebootInProgress')),
                              ('WindowsUpdate RebootRequired', sw.key(r'Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'))) if k]
    pxml = os.path.exists(os.path.join(win, 'WinSxS', 'pending.xml'))
    kbs = {}
    for k in sw.subkeys(sw.key(cbs + r'\Packages')):
        m = re.search(r'KB\d{6,8}', k['name'], re.I); kb = m.group(0).upper() if m else ''
        if kb and k['ts'] and k['ts'] >= since and (kb not in kbs or k['ts'] > kbs[kb]): kbs[kb] = k['ts']
    recent = sorted(kbs.items(), key=lambda x: x[1], reverse=True)
    if recent: out['det'].append('Обновления Windows за период: ' + ', '.join('%s (%s UTC)' % (kb, fmt(t)) for kb, t in recent[:8]))
    newest = recent[0] if recent else None
    hb = (last - newest[1]).total_seconds() / 3600 if newest and last else None
    if pending or pxml:
        out['warn'].append(('update_pending', 'установка обновлений Windows НЕ ЗАВЕРШЕНА (%s)%s — при загрузке Windows доустанавливает обновления («Working on updates / Работа с обновлениями»): это занимает от 10 минут до нескольких часов, сервер в это время не отвечает. Не перезагружайте его повторно — прерванная установка может сломать систему' % (
            ', '.join(pending + (['pending.xml'] if pxml else [])), '; последнее обновление %s — %s UTC, %s до последней активности' % (newest[0], fmt(newest[1]), ago(newest[1], last)) if newest else '')))
    elif hb is not None and 0 <= hb <= 48:
        out['warn'].append(('update_recent', 'обновления Windows устанавливались %s до последней активности системы (%s, %s UTC) — если сервер перестал отвечать сразу после этого, причина в обновлении: оно могло не встать или сменить драйвер' % (ago(newest[1], last), ', '.join(kb for kb, _ in recent[:4]), fmt(newest[1]))))


# ---------------------------------------------------------------- что меняли
def changes_services(h, cs, since, out):
    rows = []
    for k in h.subkeys(h.key(cs + r'\Services')):
        if not k['ts'] or k['ts'] < since: continue
        v = h.values(k); typ = dw(v.get('Type'), 0) or 0; start = dw(v.get('Start'), 3)
        img = sz(v.get('ImagePath')); disp = sz(v.get('DisplayName'))
        if disp.startswith('@'): disp = ''
        rows.append({'t': k['ts'], 'name': k['name'], 'title': disp, 'img': img, 'drv': bool(typ & 0xB), 'start': start, 'src': 'служба' if not typ & 0xB else 'драйвер'})
    # обновление Windows трогает десятки служб в одну минуту — это не «клиент что-то поставил»
    buckets = collections.Counter(r['t'].strftime('%Y-%m-%d %H') for r in rows)
    mass = {b for b, n in buckets.items() if n >= 15}
    for b in sorted(mass): out['info'].append('%s:00 UTC — разом изменено служб и драйверов: %d (похоже на установку обновлений Windows или крупного пакета)' % (b, buckets[b]))
    return [r for r in rows if r['t'].strftime('%Y-%m-%d %H') not in mass or kind_of(r['name'], r['title'], r['img'])[0]]


def changes_programs(win, since, out):
    rows = []
    try: sw = Hive(os.path.join(win, 'System32', 'config', 'SOFTWARE'))
    except Exception as e:
        out['info'].append('список установленных программ не прочитан: %s' % e); return rows
    for base in (r'Microsoft\Windows\CurrentVersion\Uninstall', r'WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'):
        for k in sw.subkeys(sw.key(base)):
            v = sw.values(k); name = sz(v.get('DisplayName'))
            if not name or dw(v.get('SystemComponent'), 0) or re.match(r'KB\d+|Security Update|Update for', name): continue
            t = k['ts']; d = sz(v.get('InstallDate'))
            if re.match(r'^\d{8}$', d):
                try:
                    dt = datetime.datetime.strptime(d, '%Y%m%d')
                    if not t or abs((t - dt).days) > 2: t = dt     # ключ могли тронуть позже (обновление программы) — верим дате установки
                except ValueError: pass
            if t and t >= since: rows.append({'t': t, 'name': name, 'title': sz(v.get('Publisher')), 'img': '', 'src': 'программа'})
    return rows


def changes_drivers(win, since):
    """недавние установки драйверов из INF\\setupapi.dev.log: '>>>  [Device Install … - ID]' + '>>>  Section start 2026/11/20 10:11:12.123'"""
    rows = []; p = os.path.join(win, 'INF', 'setupapi.dev.log')
    try:
        with open(p, 'rb') as f:
            f.seek(max(0, os.path.getsize(p) - 3_000_000)); txt = f.read().decode('utf-8', 'replace')
    except OSError: return rows
    for m in re.finditer(r'>>>\s+\[([^\]\r\n]+)\]\s*\r?\n>>>\s+Section start (\d{4})/(\d\d)/(\d\d) (\d\d):(\d\d)', txt):
        t = datetime.datetime(*map(int, m.groups()[1:]))
        what = m.group(1)
        if t >= since - datetime.timedelta(hours=14) and re.search(r'Install|Setup Import|Driver', what, re.I):   # время в файле местное — берём с запасом
            rows.append({'t': t, 'name': what[:110], 'title': '', 'img': '', 'src': 'драйвер (setupapi, местное время)', 'local': True})
    return rows


def last_activity(win, info):
    c = []
    for f in ('System.evtx', 'Security.evtx'):
        try: c.append(datetime.datetime.utcfromtimestamp(os.path.getmtime(os.path.join(win, 'System32', 'winevt', 'Logs', f))))
        except OSError: pass
    if info and info.get('shutdown'): c.append(info['shutdown'])
    return max(c) if c else None


def main():
    win = sys.argv[1]; days = int(sys.argv[2]) if len(sys.argv) > 2 else 30
    rescue_ips = [x for x in (sys.argv[3] if len(sys.argv) > 3 else '').split(',') if x]
    out = {'bad': [], 'warn': [], 'info': [], 'det': [], 'adapters': []}
    if Hive is None: print('проверки реестра недоступны: рядом нет win_accounts.py'); return
    try:
        h = Hive(os.path.join(win, 'System32', 'config', 'SYSTEM')); info = sys_info(win)
    except Exception as e:
        print('!! 🟡 реестр Windows (SYSTEM) не прочитан: %s — настройки RDP, сети и загрузки не проверены' % e); return
    sel = h.values(h.key('Select')).get('Current'); cs = 'ControlSet%03d' % (dw(sel, 1) or 1)
    last = last_activity(win, info)
    since = (last or datetime.datetime.utcnow()) - datetime.timedelta(days=days)
    for fn, args in ((check_rdp, None), (check_network, (rescue_ips,)), (check_boot, ())):
        try:
            if fn is check_rdp:
                port, _ = check_rdp(h, cs, out); check_firewall(h, cs, port, out)
            else: fn(h, cs, *args, out)
        except Exception as e: out['info'].append('%s: проверка не выполнена (%s)' % (fn.__name__, e))
    try: check_updates(win, since, last, out)
    except Exception as e: out['info'].append('обновления Windows: проверка не выполнена (%s)' % e)
    rows = []
    for fn, args in ((changes_services, (h, cs, since, out)), (changes_programs, (win, since, out)), (changes_drivers, (win, since))):
        try: rows += fn(*args)
        except Exception as e: out['info'].append('%s: не выполнено (%s)' % (fn.__name__, e))
    for a in out['adapters']:
        if a['ts'] and a['ts'] >= since: rows.append({'t': a['ts'], 'name': a['desc'], 'title': a['prov'], 'img': '', 'src': 'сетевой адаптер'})
    for r in rows: r['kind'], r['ktitle'] = kind_of(r['name'], r['title'], r['img'])
    rows.sort(key=lambda r: r['t'], reverse=True)
    # подозреваемые: то, что умеет ломать доступ или загрузку, и появилось незадолго до последней активности системы
    seen = set(); sus = []
    for r in rows:
        if r['kind'] not in SUSPECT or (r['kind'], r['name'].lower()[:14]) in seen: continue
        seen.add((r['kind'], r['name'].lower()[:14]))
        h_before = (last - r['t']).total_seconds() / 3600 if last else None
        if h_before is not None and h_before > 24 * 14: continue
        sus.append((r, h_before))
    by_kind = collections.OrderedDict()
    for r, hb in sus: by_kind.setdefault(r['kind'], []).append((r, hb))

    print('Последняя активность системы (журнал событий / штатное выключение): %s UTC' % fmt(last))
    for code, t in out['bad']: print('!! 🔴 ' + t)
    for code, t in out['warn']: print('!! 🟡 ' + t)
    for kind, items in by_kind.items():
        r, hb = items[0]; names = '; '.join('%s%s — %s UTC, %s' % (x['title'] + ' ' if x['title'] and x['title'].lower() not in x['name'].lower() else '', x['name'], fmt(x['t']), ago(x['t'], last)) for x, _ in items[:3])
        soon = hb is not None and hb <= 72
        print('!! %s %s появил%s на сервере %s до последней активности системы: %s. %s%s' % (
            '🟡', r['ktitle'], 'ся' if len(items) == 1 else 'ось несколько', ago(r['t'], last), names.rstrip('.'), KIND_WHY.get(kind, '')[:1].upper() + KIND_WHY.get(kind, '')[1:],
            ' — по времени это первый подозреваемый.' if soon else '.'))
    for code, t in out['bad'] + out['warn']: print('CHG kind=%s sev=%s' % (code, 'bad' if (code, t) in out['bad'] else 'warn'))
    for kind, items in by_kind.items():
        for r, hb in items[:3]: print('CHG kind=%s sev=warn when="%s" h_before=%s src="%s" name="%s"' % (kind, fmt(r['t']), '' if hb is None else int(hb), r['src'], (r['title'] + ' ' + r['name']).strip().replace('"', "'")[:90]))
    if not out['bad'] and not out['warn'] and not by_kind:
        print('Настройки RDP, брандмауэра, сети и загрузки в порядке; программ, которые обычно ломают доступ (VPN, антивирус, сетевой фильтр), за %d дн. не устанавливали.' % min(days, 14))
    for t in out['info']: print('· ' + t)
    for t in out['det']: print(t)
    shown = [r for r in rows if not r.get('local') or r['kind']][:40]
    if shown:
        print('Что устанавливали и меняли за %d дн. до последней активности (новые сверху, время UTC):' % days)
        for r in shown:
            print('  %s  %-9s %s%s%s%s' % (fmt(r['t']), r['src'].split(' ')[0], (r['title'] + ' — ') if r['title'] and r['title'] != r['name'] else '', r['name'],
                                         ' [%s]' % r['ktitle'] if r['ktitle'] else '', (' · ' + r['img'][:70]) if r['img'] else ''))
    else: print('За %d дн. до последней активности новых программ, служб и драйверов не найдено.' % days)


if __name__ == '__main__':
    main()
