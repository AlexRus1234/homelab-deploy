#!/bin/bash
# Метрики состояния ZFS для node_exporter (textfile collector): результат последнего scrub/resilver
# и ошибки по устройствам. Нужны, потому что ни zfs_exporter, ни node_exporter не отдают то, что
# печатает `zpool status`: дату последней проверки, число исправленных байт и счётчики READ/WRITE/CKSUM.
#
# Запускается из update.sh (ночью) и вручную:
#   sudo /opt/appdata/git-repo/servers/skld00/node/scripts/zfs-scrub-metrics.sh
#
# Пишет атомарно (tmp + mv), чтобы node_exporter не прочитал половину файла.
# Нет zpool (контейнер, ВМ) — молча выходит: скрипт не должен ломать прогон контура.
set -uo pipefail

OUT_DIR=${TEXTFILE_DIR:-/var/lib/node_exporter/textfile_collector}
command -v zpool >/dev/null 2>&1 || exit 0
mkdir -p "$OUT_DIR" 2>/dev/null || exit 0

tmp="$OUT_DIR/.zfs_scrub.prom.$$"
: > "$tmp" || exit 0

to_bytes() { # «1.2G» → байты по основанию 1024; «0B» → 0 (numfmt дробные суффиксы не принимает)
    awk -v v="$1" 'BEGIN {
        s = v; sub(/B$/, "", s)
        last = substr(s, length(s), 1)
        mult = 1
        if (last == "K") mult = 1024
        else if (last == "M") mult = 1024 * 1024
        else if (last == "G") mult = 1024 * 1024 * 1024
        else if (last == "T") mult = 1024 * 1024 * 1024 * 1024
        else if (last == "P") mult = 1024 * 1024 * 1024 * 1024 * 1024
        if (last ~ /[KMGT P]/ && last != " ") s = substr(s, 1, length(s) - 1)
        printf "%.0f\n", s * mult + 0
    }'
}

while read -r pool; do
    [ -n "$pool" ] || continue
    st=$(zpool status -p "$pool" 2>/dev/null) || continue
    scan=$(printf '%s\n' "$st" | awk '/^[[:space:]]*scan:/{sub(/^[[:space:]]*scan:[[:space:]]*/,""); print; exit}')

    inprog=0; errs=0; repaired=0; finished=0
    case "$scan" in
        *"in progress"*)
            inprog=1 ;;
        *"scrub repaired"*|*"resilvered"*|*"scrub canceled"*|*"resilver in progress"*)
            errs=$(printf '%s' "$scan" | sed -n 's/.*with \([0-9][0-9]*\) errors.*/\1/p'); errs=${errs:-0}
            rep=$(printf '%s' "$scan" | sed -n 's/.*repaired \([0-9][0-9.]*[KMGT]\?B\?\) .*/\1/p')
            [ -n "${rep:-}" ] && repaired=$(to_bytes "$rep")
            d=$(printf '%s' "$scan" | sed -n 's/.* on \(.*\)$/\1/p')
            if [ -n "${d:-}" ]; then
                finished=$(LC_ALL=C date -d "$d" +%s 2>/dev/null || echo 0)
            fi
            ;;
    esac

    # Ошибки по листовым устройствам (sd*, nvme*, ata-*, wwn-*), а не по строкам пула и vdev:
    # иначе один и тот же счётчик сложится трижды.
    err_line=$(printf '%s\n' "$st" | awk '
        $1 ~ /^(sd[a-z]+|nvme[0-9]+|ata-|wwn-)/ { r += $3; w += $4; c += $5 }
        END { printf "%d %d %d\n", r, w, c }')
    read -r err_r err_w err_c <<< "$err_line"

    {
        printf 'zfs_scrub_in_progress{pool="%s"} %s\n' "$pool" "$inprog"
        printf 'zfs_scrub_errors{pool="%s"} %s\n' "$pool" "${errs:-0}"
        printf 'zfs_scrub_repaired_bytes{pool="%s"} %s\n' "$pool" "${repaired:-0}"
        printf 'zfs_scrub_finished_timestamp_seconds{pool="%s"} %s\n' "$pool" "${finished:-0}"
        printf 'zfs_pool_device_errors_read{pool="%s"} %s\n' "$pool" "${err_r:-0}"
        printf 'zfs_pool_device_errors_write{pool="%s"} %s\n' "$pool" "${err_w:-0}"
        printf 'zfs_pool_device_errors_cksum{pool="%s"} %s\n' "$pool" "${err_c:-0}"
    } >> "$tmp"
done < <(zpool list -H -o name 2>/dev/null)

mv -f "$tmp" "$OUT_DIR/zfs_scrub.prom"
