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
    echo "Изменений не найдено. Завершаем работу."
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
