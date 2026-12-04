#!/bin/bash
echo "=== Начинаем синхронизацию GitOps ==="
cd /opt/appdata/git-repo

# Игнорируем бит исполнения файлов — ручной chmod на ВМ не должен делать дерево "грязным" и блокировать pull
git config core.fileMode false

OLD_HASH=$(git rev-parse HEAD)

# git pull обязан пройти успешно, иначе состояние непредсказуемо — падаем громко (webhook вернёт 500)
if ! git pull origin main; then
    echo "ОШИБКА: git pull не удался. Синхронизация прервана." >&2
    exit 1
fi

NEW_HASH=$(git rev-parse HEAD)

if git diff --quiet $OLD_HASH $NEW_HASH -- servers/yadr01/smotrilnya/; then
    # Пустой дифф бывает и тогда, когда предыдущая доставка втянула коммит, но упала на середине:
    # rsync мог не дойти, и файлы на диске остаются старыми. Догоняем раскладку идемпотентно.
    # Перезапусков здесь нет — они делаются только на реальном диффе.
    echo "Изменений не найдено — догоняю раскладку файлов (без перезапусков)."
    rsync -rlptD --delete servers/yadr01/smotrilnya/quadlets/ ~/.config/containers/systemd/ 2>/dev/null || true
    if [ -d servers/yadr01/smotrilnya/app-configs ]; then
        rsync -rlptD servers/yadr01/smotrilnya/app-configs/ /opt/appdata/config/ || true
    fi
    systemctl --user daemon-reload 2>/dev/null || true
    podman auto-update
    exit 0
fi

echo "Найдены изменения! Применяем..."

# 1. Очистка мертвых служб (ДО синхронизации и daemon-reload!)
DELETED_FILES=$(git diff --name-only --diff-filter=D $OLD_HASH $NEW_HASH -- servers/yadr01/smotrilnya/quadlets/)
for file in $DELETED_FILES; do
    if [[ "$file" == *.container ]]; then
        service_name=$(basename "$file" .container)
        echo "Останавливаем удаленную службу: $service_name"
        systemctl --user stop "$service_name" 2>/dev/null || true
    fi
done

# 2. Синхронизируем Quadlets (заменили -a на -rlptD)
rsync -rlptD --delete servers/yadr01/smotrilnya/quadlets/ ~/.config/containers/systemd/

# 3. Синхронизируем конфиги приложений (заменили -a на -rlptD)
if [ -d servers/yadr01/smotrilnya/app-configs ]; then
    rsync -rlptD servers/yadr01/smotrilnya/app-configs/ /opt/appdata/config/
else
    echo "Каталог app-configs отсутствует — пропуск шага rsync конфигов."
fi

# 3b. hooks.yaml вебхука собирается из шаблона в гите + секретов узла.
#     Зачем: до этого hooks.yaml правился руками на каждом узле, и хуки разъезжались —
#     на смотрине не оказалось хука `podman`, из-за чего Intermasq не видел контейнеры.
#     Секреты в репозиторий не кладём: они в ~/.config/webhook-loc/secrets.env (0600).
#     Если файла секретов нет — деплой не валим, но громко предупреждаем.
HOOK_TPL=/opt/appdata/config/webhook/hooks.yaml.tpl
HOOK_SECRETS=$HOME/.config/webhook-loc/secrets.env
HOOK_DST=$HOME/.config/webhook-loc/hooks.yaml
WEBHOOK_CHANGED=0
if [ -f "$HOOK_TPL" ]; then
    if [ -r "$HOOK_SECRETS" ]; then
        # shellcheck disable=SC1090
        . "$HOOK_SECRETS"
        if [ -z "${SYNC_SECRET:-}" ] || [ -z "${VM_SECRET:-}" ]; then
            echo "  ПРЕДУПРЕЖДЕНИЕ: в $HOOK_SECRETS нет SYNC_SECRET или VM_SECRET — hooks.yaml не собран" >&2
        else
            TMP_HOOKS=$(mktemp)
            sed -e "s|__SYNC_SECRET__|${SYNC_SECRET}|g" -e "s|__VM_SECRET__|${VM_SECRET}|g" \
                "$HOOK_TPL" > "$TMP_HOOKS"
            # Проверка перед подменой: без обоих хуков файл ставить нельзя, иначе деплой
            # потеряет сам себя (sync) или статус (podman).
            if ! grep -q "id: sync-smotrilnya" "$TMP_HOOKS" || ! grep -q "id: podman" "$TMP_HOOKS"; then
                echo "  ОШИБКА: в собранном hooks.yaml нет ожидаемых хуков — оставляю прежний файл" >&2
            elif cmp -s "$TMP_HOOKS" "$HOOK_DST"; then
                echo "  webhook: hooks.yaml без изменений"
            else
                [ -f "$HOOK_DST" ] && cp "$HOOK_DST" "$HOOK_DST.bak-$(date +%Y%m%d%H%M%S)"
                install -m 0600 "$TMP_HOOKS" "$HOOK_DST"
                WEBHOOK_CHANGED=1
                echo "  webhook: hooks.yaml обновлён из шаблона"
            fi
            rm -f "$TMP_HOOKS"
        fi
    else
        echo "  ПРЕДУПРЕЖДЕНИЕ: нет $HOOK_SECRETS — hooks.yaml не собран (см. README ВМ)" >&2
    fi
fi

# 3c. Перезапуск webhook отложенный: мы сейчас ВЫПОЛНЯЕМСЯ им, прямой restart убьёт
#     собственный HTTP-ответ. Транзиентный таймер через systemd-run переживает текущий процесс.
if [ "$WEBHOOK_CHANGED" = "1" ]; then
    if systemd-run --user --collect --on-active=5 --unit="webhook-reload-$$" \
            systemctl --user restart webhook-loc >/dev/null 2>&1; then
        echo "  webhook: перезапуск запланирован через 5 секунд (новые хуки вступят в силу)"
    else
        echo "  ПРЕДУПРЕЖДЕНИЕ: не удалось запланировать перезапуск webhook-loc — выполните: systemctl --user restart webhook-loc" >&2
    fi
fi

# 4. Перечитываем демоны
systemctl --user daemon-reload

# 4.5 Стартуем все Quadlet-сети: без этого новая .network служба никто не поднимет
#     (idempotентно — старт существующей сети ничего не меняет)
for network_file in ~/.config/containers/systemd/*.network; do
    if [ -f "$network_file" ]; then
        network_service="$(basename "$network_file" .network)-network.service"
        systemctl --user start "$network_service" 2>/dev/null || true
    fi
done

# 5. Подтягиваем новые образы
podman auto-update

# 6. Перезапуск служб: точечно по изменённым Quadlets, либо всех при FORCE_FULL_RESTART=1
if [ "${FORCE_FULL_RESTART:-0}" = "1" ]; then
    echo "FORCE_FULL_RESTART=1 — перезапускаем ВСЕ .container службы..."
    for file in ~/.config/containers/systemd/*.container; do
        if [ -f "$file" ]; then
            service_name=$(basename "$file" .container)
            echo "Перезапуск: $service_name"
            systemctl --user restart "$service_name" 2>/dev/null || true
        fi
    done
else
    CHANGED_FILES=$(git diff --name-only --diff-filter=AM $OLD_HASH $NEW_HASH -- servers/yadr01/smotrilnya/quadlets/ | grep '\.container$' || true)
    if [ -z "$CHANGED_FILES" ]; then
        echo "Изменённых Quadlet-служб нет — перезапуск не требуется."
    else
        for file in $CHANGED_FILES; do
            service_name=$(basename "$file" .container)
            echo "Точечный перезапуск: $service_name"
            systemctl --user restart "$service_name" 2>/dev/null || true
        done
    fi
fi

# 7. Перечитываем правила и конфиг нотификаций без перезапуска (ТЗ 4.7).
#    vmalert держит состояние алертов в памяти: цикл «изменил правило → пуш → restart»
#    стирал бы это состояние и слал ложные «resolved». Поэтому меняем через /-/reload.
#    vmalert принимает GET, alertmanager — только POST.
#    Условие работоспособности: конфиг смонтирован КАТАЛОГОМ. При файловом bind-mount rsync
#    создаёт новый inode, контейнер продолжает видеть старый файл, и reload перечитывает именно
#    старую версию — поэтому alertmanager переведён на монтаж каталогом (quadlet 04).
#    Падение reload деплой не валит: остальное применилось, а несвежие правила должны быть
#    видны в выводе (контур пишет его в журнал и в Matrix), а не молча.
reload_config() {   # $1 каталог в git, $2 метод, $3 адрес reload, $4 имя для вывода
    local dir="$1" method="$2" url="$3" name="$4" code
    if git diff --quiet "$OLD_HASH" "$NEW_HASH" -- "$dir"; then
        echo "  $name: конфиг не менялся — reload не нужен"
        return 0
    fi
    code=$(curl -s -o /dev/null -w '%{http_code}' -X "$method" --max-time 10 "$url" 2>/dev/null) || code=000
    if [ "$code" = "200" ]; then
        echo "  $name: конфиг перечитан (HTTP 200)"
    else
        echo "  ПРЕДУПРЕЖДЕНИЕ: $name не перечитал конфиг (HTTP $code): $url" >&2
    fi
}

reload_config servers/yadr01/smotrilnya/app-configs/vmalert      GET  http://127.0.0.1:10002/-/reload vmalert
reload_config servers/yadr01/smotrilnya/app-configs/alertmanager POST http://127.0.0.1:10003/-/reload alertmanager

# 7b. Приёмник в Matrix перечитывать конфиг не умеет вообще (только старт), поэтому правка
#     его конфига = рестарт юнита. Без этого шага конфиг в гите менялся бы, а сервис продолжал
#     работать со старым — молча.
#     Имя юнита — по имени файла quadlet: 05-matrix-receiver.container → 05-matrix-receiver.service.
#     Контейнер зовётся иначе (ContainerName=matrix-receiver) — не путать: systemctl работает по
#     имени юнита, podman — по имени контейнера.
if git diff --quiet "$OLD_HASH" "$NEW_HASH" -- servers/yadr01/smotrilnya/app-configs/matrix-receiver; then
    echo "  05-matrix-receiver: конфиг не менялся"
else
    if systemctl --user restart 05-matrix-receiver 2>/dev/null; then
        echo "  05-matrix-receiver: перезапущен после правки конфига"
    else
        echo "  ПРЕДУПРЕЖДЕНИЕ: 05-matrix-receiver не перезапустился — правка конфига не применена" >&2
    fi
fi

echo "=== Синхронизация завершена ==="
