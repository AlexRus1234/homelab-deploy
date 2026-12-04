#!/bin/bash
echo "=== Начинаем синхронизацию GitOps ==="
cd /opt/appdata/git-repo

# Каталог юнитов podman. Вебхук запускает скрипт с урезанным окружением: HOME может быть
# пустым, и тогда "~" разворачивается в "/", а все циклы по юнитам молча не находят ничего.
HOME="${HOME:-/home/app-runner}"
UNIT_DIR="$HOME/.config/containers/systemd"

# Игнорируем бит исполнения файлов — ручной chmod на ВМ не должен делать дерево "грязным" и блокировать pull
git config core.fileMode false

OLD_HASH=$(git rev-parse HEAD)

# git pull обязан пройти успешно, иначе состояние непредсказуемо — падаем громко (webhook вернёт 500)
if ! git pull origin main; then
    echo "ОШИБКА: git pull не удался. Синхронизация прервана." >&2
    exit 1
fi

NEW_HASH=$(git rev-parse HEAD)

if git diff --quiet $OLD_HASH $NEW_HASH -- servers/yadr00/obshaga/; then
    # Пустой дифф бывает и тогда, когда предыдущая доставка втянула коммит, но упала на середине:
    # rsync мог не дойти, и файлы на диске остаются старыми. Догоняем раскладку идемпотентно.
    # Перезапусков здесь нет — они делаются только на реальном диффе.
    echo "Изменений не найдено — догоняю раскладку файлов (без перезапусков)."
    rsync -rlptD --delete servers/yadr00/obshaga/quadlets/ "$UNIT_DIR"/ 2>/dev/null || true
    if [ -d servers/yadr00/obshaga/app-configs ]; then
        rsync -rlptD servers/yadr00/obshaga/app-configs/ /opt/appdata/config/ || true
    fi
    systemctl --user daemon-reload 2>/dev/null || true
    podman auto-update
    exit 0
fi

echo "Найдены изменения! Применяем..."

# 1. Очистка мертвых служб (ДО синхронизации и daemon-reload!)
DELETED_FILES=$(git diff --name-only --diff-filter=D $OLD_HASH $NEW_HASH -- servers/yadr00/obshaga/quadlets/)
for file in $DELETED_FILES; do
    if [[ "$file" == *.container ]]; then
        service_name=$(basename "$file" .container)
        echo "Останавливаем удаленную службу: $service_name"
        systemctl --user stop "$service_name" 2>/dev/null || true
    fi
done

# 2. Синхронизируем Quadlets (заменили -a на -rlptD)
rsync -rlptD --delete servers/yadr00/obshaga/quadlets/ "$UNIT_DIR"/

# 3. Синхронизируем конфиги приложений (заменили -a на -rlptD)
if [ -d servers/yadr00/obshaga/app-configs ]; then
    rsync -rlptD servers/yadr00/obshaga/app-configs/ /opt/appdata/config/
else
    echo "Каталог app-configs отсутствует — пропуск шага rsync конфигов."
fi

# 3.5. Перезапуск служб, чьи файлы конфигурации изменились.
#      Quadlet перезапускается только при изменении самого .container, поэтому правка
#      app-configs/<dir> (services.yaml у homepage, config.yaml у memos и т.п.) иначе не
#      применялась: rsync кладёт новый файл на диск, а контейнер живёт со старым в памяти.
CHANGED_CFG_DIRS=$(git diff --name-only --diff-filter=AM "$OLD_HASH" "$NEW_HASH" \
    -- servers/yadr00/obshaga/app-configs/ | awk -F/ 'NF>5 {print $5}' | sort -u)
for cfg_dir in $CHANGED_CFG_DIRS; do
    matched=0
    for unit in "$UNIT_DIR"/*.container; do
        [ -f "$unit" ] || continue
        if grep -q "/opt/appdata/config/$cfg_dir" "$unit"; then
            matched=1
            cfg_service=$(basename "$unit" .container)
            echo "Конфиг '$cfg_dir' изменился — перезапуск: $cfg_service"
            systemctl --user restart "$cfg_service" 2>/dev/null || true
        fi
    done
    if [ "$matched" = "0" ]; then
        echo "ВНИМАНИЕ: каталог app-configs/$cfg_dir изменился, но ни один .container его не монтирует ($UNIT_DIR)" >&2
    fi
done

# 4. Перечитываем демоны
systemctl --user daemon-reload

# 4.5 Стартуем все Quadlet-сети: без этого новая .network служба никто не поднимет
#     (idempotентно — старт существующей сети ничего не меняет)
for network_file in "$UNIT_DIR"/*.network; do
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
    for file in "$UNIT_DIR"/*.container; do
        if [ -f "$file" ]; then
            service_name=$(basename "$file" .container)
            echo "Перезапуск: $service_name"
            systemctl --user restart "$service_name" 2>/dev/null || true
        fi
    done
else
    CHANGED_FILES=$(git diff --name-only --diff-filter=AM $OLD_HASH $NEW_HASH -- servers/yadr00/obshaga/quadlets/ | grep '\.container$' || true)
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

echo "=== Синхронизация завершена ==="
