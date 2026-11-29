#!/bin/bash
# Один такт heartbeat: сказать сторожу «мозг жив». Если сторож не принял — крикнуть мимо него.
#
# Зачем два канала: Gatus на VPS — единственный, кто замечает молчание дома. Если умрёт он сам,
# пуш будет уходить в никуда и никто не позвонит. Поэтому неудачный пуш эскалируется напрямую в
# ntfy: тогда «сторож умер» видно по конкретному сообщению, а не по тишине.
#
# Запускается таймером heartbeat.timer (раз в минуту) как user-юнит app-runner; параметры —
# ~app-runner/.config/heartbeat/heartbeat.env (0600):
#   GATUS_URL    полный адрес пуша: https://<домен>/api/v1/endpoints/lab_brain/external?success=true
#   GATUS_TOKEN  токен внешнего эндпоинта (из конфига Gatus)
#   NTFY_URL     база ntfy, например https://<домен>
#   NTFY_TOPIC   топик алертов
#   NTFY_TOKEN   токен публикации ntfy
# Секреты живут только в этом файле на ВМ, в git их нет.
set -uo pipefail

ENV_FILE=${ENV_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/heartbeat/heartbeat.env}
if [ ! -r "$ENV_FILE" ]; then
    echo "heartbeat: нет $ENV_FILE — нечего отправлять" >&2
    exit 1
fi
set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

log() { printf '%s heartbeat: %s\n' "$(date -Is)" "$*"; }

# --- 1. пуш сторожу -----------------------------------------------------------
code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 --retry 2 --retry-delay 2 \
        -X POST -H "Authorization: Bearer ${GATUS_TOKEN}" "$GATUS_URL" 2>/dev/null) || code=000

if [ "$code" = "200" ] || [ "$code" = "204" ]; then
    log "сторож принял heartbeat (HTTP $code)"
    exit 0
fi

log "сторож НЕ принял heartbeat (HTTP $code) — эскалирую напрямую в ntfy"

# --- 2. эскалация мимо сторожа ------------------------------------------------
body=$(printf 'Мозг (smotrilnya) не смог отчитаться сторожу: Gatus ответил HTTP %s в %s' \
       "$code" "$(date -Is)")
ntfy_code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
        -H "Authorization: Bearer ${NTFY_TOKEN}" \
        -H "Title: heartbeats: gatus down" \
        -H "Priority: high" \
        -H "Tags: rotating_light" \
        --data-binary "$body" \
        "${NTFY_URL}/${NTFY_TOPIC}" 2>/dev/null) || ntfy_code=000

if [ "$ntfy_code" = "200" ]; then
    log "эскалация доставлена в ntfy (HTTP $ntfy_code)"
    exit 0
fi

# Молчание в обе стороны — худший случай: он должен быть виден в журнале и в мониторинге.
log "ОШИБКА: эскалация тоже не прошла (ntfy HTTP $ntfy_code) — молчит и сторож, и канал"
exit 1
