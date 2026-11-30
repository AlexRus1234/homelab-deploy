#!/bin/bash
# IDS на роутере SHLZ00: Suricata в контейнере + CrowdSec.
#
# Что делает (идемпотентно, с резервными копиями *.bak-ids):
#   1. HOME_NET — сети лабы вместо дефолтного «весь приват» (192.168/16, 10/8, 172.16/12).
#      Широкий HOME_NET ломает смысл правил: атакой «снаружи» считается любой приватный адрес.
#   2. eve-log types — явный набор alert/anomaly/flow/dns/http/tls вместо дефолтного,
#      без payload (payload раздувает логи и не нужен без PCAP-разбора).
#   3. Интерфейс захвата — WAN. До правки стоял LAN-порт, и IDS не видел входящие из интернета.
#   4. CrowdSec — читает ротированные eve-*.json; одиночного eve.json больше не существует
#      (ротация включена: filename eve-%Y%m%d-%H.json, rotate-interval hour).
#
# Проверяет конфиг через suricata -T ДО перезапуска; при ошибке возвращает .bak-ids
# и выходит с кодом 1 — контейнер остаётся на прежнем (рабочем) конфиге.
#
# Дальше руками: обновить правила (suricata-update) и включить таймер их обновления.
set -uo pipefail

# Под sudo $HOME=/root, поэтому домашний каталог берём у того, кто вызвал sudo.
BASE_HOME=${BASE_HOME:-$(getent passwd "${SUDO_USER:-$USER}" | cut -d: -f6)}
UCPE=${UCPE:-$BASE_HOME/uCPE/suricata}
CONF="$UCPE/etc/suricata.yaml"
COMPOSE="$UCPE/docker-compose.yml"
ACQUIS=${ACQUIS:-/etc/crowdsec/acquis.yaml}
NETS='[172.20.0.0/16,172.22.0.0/16,192.168.99.0/24]'
IFACE=${IFACE:-enp6s0}
DRY_RUN=${DRY_RUN:-0}
FAIL=0

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }

[ -f "$CONF" ] || { log "ОШИБКА: нет $CONF"; exit 1; }
[ -f "$COMPOSE" ] || { log "ОШИБКА: нет $COMPOSE"; exit 1; }

# --- 1-2. suricata.yaml: HOME_NET и types -------------------------------------
python3 - "$CONF" "$NETS" "$DRY_RUN" <<'PY' || FAIL=1
import re, shutil, sys, pathlib
conf, nets, dry = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3] == "1"
s = conf.read_text()
orig = s
report = []

# 1) HOME_NET
m = re.search(r'^(\s*HOME_NET:\s*)".*"$', s, re.M)
if not m:
    print("ОШИБКА: не найдена строка HOME_NET"); sys.exit(1)
cur = m.group(0).split('"')[1].strip("[]")
if cur == nets.strip("[]"):
    report.append("HOME_NET: без изменений")
else:
    s = s[:m.start()] + f'{m.group(1)}"{nets}"' + s[m.end():]
    report.append(f"HOME_NET: [{cur}] → {nets}")

# 2) types внутри eve-log (отступ 6, элементы с отступом 8)
lines = s.splitlines(keepends=True)
start = next((i for i, ln in enumerate(lines) if ln.rstrip("\n") == "      types:"), None)
if start is None:
    print("ОШИБКА: не найден блок 'types:' в eve-log"); sys.exit(1)
end = len(lines)
for j in range(start + 1, len(lines)):
    t = lines[j].rstrip("\n")
    if not t.strip():
        continue
    if len(t) - len(t.lstrip(" ")) <= 6:
        end = j
        break
new = """      types:
        - alert:
            tagged-packets: yes
        - anomaly:
            enabled: yes
        - flow
        - dns
        - http:
            extended: yes
        - tls:
            extended: yes
""".splitlines(keepends=True)
old_body = "".join(lines[start:end])
if old_body == "".join(new):
    report.append("types: без изменений")
else:
    lines[start:end] = new
    s = "".join(lines)
    report.append(f"types: заменён блок из {end - start} строк на явный набор alert/anomaly/flow/dns/http/tls")

if s != orig:
    if dry:
        report.append("DRY_RUN: файл не изменён")
    else:
        shutil.copy(conf, str(conf) + ".bak-ids")
        conf.write_text(s)
        report.append(f"записано: {conf} (копия {conf}.bak-ids)")
print("\n".join("  " + r for r in report))
PY

# --- 3. интерфейс захвата: WAN ------------------------------------------------
if grep -q -- "-i $IFACE" "$COMPOSE"; then
    log "compose: уже слушает $IFACE"
else
    old=$(grep -oE -- "-i [a-z0-9]+" "$COMPOSE" | head -1)
    if [ -z "$old" ]; then
        log "ОШИБКА: в compose нет аргумента '-i <интерфейс>'"
        FAIL=1
    elif [ "$DRY_RUN" = 1 ]; then
        log "compose: БУДЕТ $old → -i $IFACE"
    else
        cp "$COMPOSE" "$COMPOSE.bak-ids"
        sed -i "s/-i ${old#-i }/-i $IFACE/" "$COMPOSE"
        log "compose: $old → -i $IFACE (копия $COMPOSE.bak-ids)"
    fi
fi

# --- 4. CrowdSec: глоб вместо одиночного eve.json -----------------------------
if [ -f "$ACQUIS" ]; then
    if grep -q "eve-\*\.json" "$ACQUIS"; then
        log "crowdsec acquis: глоб уже прописан"
    elif [ "$DRY_RUN" = 1 ]; then
        log "crowdsec acquis: БУДЕТ eve.json → eve-*.json"
    else
        cp "$ACQUIS" "$ACQUIS.bak-ids"
        sed -i 's#/var/log/ids-ram/suricata/eve\.json#/var/log/ids-ram/suricata/eve-*.json#' "$ACQUIS"
        log "crowdsec acquis: eve.json → eve-*.json (копия $ACQUIS.bak-ids)"
        log "  применить: systemctl restart crowdsec"
    fi
else
    log "ВНИМАНИЕ: нет $ACQUIS — пропускаю шаг CrowdSec"
fi

# --- проверка конфига до перезапуска ------------------------------------------
if [ "$DRY_RUN" != 1 ]; then
    if docker exec suricata suricata -T -c /etc/suricata/suricata.yaml >/tmp/suri-test.log 2>&1; then
        log "suricata -T: конфиг принят"
    elif grep -q "No rule files match" /tmp/suri-test.log && ! grep -qE "^[A-Z]?: .*\b(error|invalid|cannot|failed)\b" /tmp/suri-test.log; then
        # Правил ещё нет (suricata-update не запускался): сам конфиг при этом корректен.
        # Suricata отдаёт ненулевой код и на это — отличаем от настоящей ошибки синтаксиса.
        log "suricata -T: правил пока нет (No rule files match) — конфиг корректен, продолжаю"
    else
        log "ОШИБКА: suricata -T не принял конфиг:"
        tail -5 /tmp/suri-test.log | sed 's/^/    /'
        log "возвращаю $CONF.bak-ids"
        [ -f "$CONF.bak-ids" ] && cp "$CONF.bak-ids" "$CONF"
        FAIL=1
    fi
fi

[ "$FAIL" = 0 ] && log "ИТОГ: правки IDS применены" || log "ИТОГ: есть ошибки"
exit $FAIL
