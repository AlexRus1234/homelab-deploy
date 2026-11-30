#!/bin/bash
# Конфиги узла SHLZ00 (роутер): node_exporter-loc, blackbox_exporter-loc (ICMP), vmagent-loc, vector-loc.
#
# Узел живёт БЕЗ агента контура (ТЗ 4.6: «SHLZ00 — вручную»), поэтому скрипт запускается
# руками. Источник правды — git: правки вносятся в этот каталог, на узле только прогон apply.sh.
# После прогона — etckeeper commit, чтобы история /etc не расходилась с репозиторием.
#
# Что НЕ делает: не ставит пакеты и не меняет enable-состояние юнитов — установка и включение
# служб на узле остаются за владельцем (те же правила, что в servers/skld00/node/apply.sh).
# Нет бинарника или юнит не активен — провал прогона с готовой командой, а не тихая работа
# за владельца.
#
# Идемпотентно: файл кладётся только при расхождении, юнит перезапускается только тогда,
# когда его конфиг менялся.
#
# Окружение подменяемо (ETC, LISTEN_ADDR, SYSTEMCTL, SS, NODE_DIR, DRY_RUN) — на этом
# гоняется самопроверка без узла.
set -uo pipefail

NODE_DIR=${NODE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}
ETC=${ETC:-/etc}
LISTEN_ADDR=${LISTEN_ADDR:-127.0.0.1}   # все экспортёры и агент — только loopback
PORTS="9100 9115 8429"                  # node_exporter, blackbox, vmagent
SYSTEMCTL=${SYSTEMCTL:-systemctl}
SS=${SS:-ss}
DRY_RUN=${DRY_RUN:-0}
FAIL=0

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }

# Юнит повторяется, если у него два файла (vmagent: ARGS + scrape.yaml).
units=(node_exporter-loc blackbox_exporter-loc vector-loc vmagent-loc vmagent-loc)
srcs=(app-configs/node/node_exporter.conf
      app-configs/node/blackbox.yml
      app-configs/node/vector.yaml
      app-configs/node/vmagent.conf
      app-configs/node/scrape.yaml)
dsts=("$ETC/conf.d/node_exporter-loc"
      "$ETC/blackbox_exporter-loc/blackbox.yml"
      "$ETC/vector-loc/vector.yaml"
      "$ETC/conf.d/vmagent-loc"
      "$ETC/vmagent-loc/scrape.yaml")

changed=()
for i in "${!srcs[@]}"; do
    src="$NODE_DIR/${srcs[$i]}"
    dst="${dsts[$i]}"
    unit="${units[$i]}"
    if [ ! -f "$src" ]; then
        log "ОШИБКА: нет исходника $src"
        FAIL=1
        continue
    fi
    if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
        log "без изменений: $dst"
        continue
    fi
    if [ "$DRY_RUN" = 1 ]; then
        log "БУДЕТ обновлён: $dst ($unit)"
        changed+=("$unit")
        continue
    fi
    if install -D -m 0644 "$src" "$dst"; then
        log "обновлён: $dst"
        changed+=("$unit")
    else
        log "ОШИБКА записи: $dst"
        FAIL=1
    fi
done

# Юниты чистки eve-логов: файлы кладём всегда (идемпотентно), включение — за владельцем.
for f in app-configs/ids/eve-cleanup.service app-configs/ids/eve-cleanup.timer; do
    src="$NODE_DIR/$f"
    dst="$ETC/systemd/system/$(basename "$f")"
    [ -f "$src" ] || { log "ОШИБКА: нет исходника $src"; FAIL=1; continue; }
    if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
        continue
    fi
    if [ "$DRY_RUN" = 1 ]; then
        log "БУДЕТ обновлён: $dst"
        continue
    fi
    install -D -m 0644 "$src" "$dst" && log "обновлён: $dst" || { log "ОШИБКА записи: $dst"; FAIL=1; }
    changed+=("ids-eve-cleanup")
done

# Перезапуск — только по изменившимся юнитам, по одному разу.
if [ "${#changed[@]}" -gt 0 ] && [ "$DRY_RUN" != 1 ]; then
    mapfile -t uniq < <(printf '%s\n' "${changed[@]}" | sort -u)
    if printf '%s\n' "${uniq[@]}" | grep -qx 'ids-eve-cleanup'; then
        $SYSTEMCTL daemon-reload 2>/dev/null || true
    fi
    for u in "${uniq[@]}"; do
        [ "$u" = "ids-eve-cleanup" ] && continue
        if $SYSTEMCTL is-enabled --quiet "$u" 2>/dev/null; then
            $SYSTEMCTL restart "$u" && log "перезапущен: $u"
            [ $? -ne 0 ] && FAIL=1
        else
            log "ВНИМАНИЕ: $u не включён — выполните: systemctl enable --now $u"
            FAIL=1
        fi
    done
fi

# Каталог состояния vector-loc создаёт tmpfiles.d пакета — но только при загрузке.
# На свежей установке это первая причина «vector-loc не стартует».
STATE_DIR=${STATE_DIR:-/var/lib/vector-loc}
if [ "$DRY_RUN" != 1 ] && [ ! -d "$STATE_DIR" ]; then
    log "ВНИМАНИЕ: нет $STATE_DIR — выполните: systemd-tmpfiles --create /usr/lib/tmpfiles.d/vector-loc.conf"
    FAIL=1
fi

# Проверки приёмки R7 по этому узлу: порты только на loopback, цели отвечают локально.
if [ "$DRY_RUN" != 1 ]; then
    for p in $PORTS; do
        if ! $SS -ltn 2>/dev/null | grep -q "$LISTEN_ADDR:$p"; then
            log "ОШИБКА: порт $p не слушается на $LISTEN_ADDR"
            FAIL=1
        fi
        if $SS -ltn 2>/dev/null | grep -q "0.0.0.0:$p\|\[::\]:$p"; then
            log "ОШИБКА: порт $p слушается не только на loopback"
            FAIL=1
        fi
    done
    curl -fsS -m 5 "http://$LISTEN_ADDR:9100/metrics" >/dev/null 2>&1 \
        && log "node_exporter отвечает" || { log "ОШИБКА: node_exporter не отвечает"; FAIL=1; }
    # ICMP-проба: blackbox отдаёт probe_success только по запросу /probe.
    if curl -fsS -m 10 "http://$LISTEN_ADDR:9115/probe?module=icmp&target=1.1.1.1" 2>/dev/null | grep -q '^probe_success 1'; then
        log "ICMP-проба проходит"
    else
        log "ОШИБКА: ICMP-проба не проходит (CAP_NET_RAW? firewall?)"
        FAIL=1
    fi
fi

if [ "$FAIL" = 0 ]; then
    log "ИТОГ: конфиги узла применены"
else
    log "ИТОГ: есть ошибки (см. выше)"
fi
exit $FAIL
