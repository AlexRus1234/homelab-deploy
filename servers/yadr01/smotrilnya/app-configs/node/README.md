# Конфиги УРОВНЯ ХОСТА для smotrilnya — руками, не контуром.
#
# Почему не контуром: агент на ВМ работает от пользователя `app-runner`, а эти файлы
# живут в /etc и /etc/sysconfig. Rootless-агент туда писать не может, sudo у него нет,
# и выдавать его — значит отдать агенту root на ВМ. Поэтому деплой только раскладывает
# файлы в /opt/appdata/config/node/ (rsync app-configs), а применение — шаг человека.
#
# Раскладка:
#   node_exporter-loc.conf            → /etc/sysconfig/node_exporter-loc
#   podman-exporter-args              → ~/.config/prometheus-podman-exporter-loc/args  (от app-runner)
#   vector-loc.yaml                   → /etc/vector-loc/vector.yaml
#
# Применение (руками, от root):
#   install -m 0644 /opt/appdata/config/node/node_exporter-loc.conf /etc/sysconfig/node_exporter-loc
#   systemctl enable --now node_exporter-loc
#
#   install -m 0644 /opt/appdata/config/node/vector-loc.yaml /etc/vector-loc/vector.yaml
#   systemctl enable --now vector-loc
#
# Ни один из юнитов не включается скриптлетами пакета (в них только sysusers и tmpfiles) —
# enable делается здесь.
#
# Для podman-exporter (user-юнит, от app-runner):
#   install -D -m 0644 /opt/appdata/config/node/podman-exporter-args \
#     ~app-runner/.config/prometheus-podman-exporter-loc/args
#   systemctl --user restart prometheus-podman-exporter-loc   # от имени app-runner
#
# --- heartbeat/ — «мозг жив» для сторожа вне дома (гайд 18) -------------------
#
# Живёт как USER-юнит app-runner: root не нужен ни на одном шаге (та же причина, что у остальных
# конфигов хоста: агент контура в /etc не пишет, а владельцу root не нужен).
#
# Раскладка (всё внутри домашнего каталога app-runner):
#   heartbeat.sh                       → ~app-runner/.local/bin/heartbeat.sh        (0755)
#   heartbeat.service, heartbeat.timer → ~app-runner/.config/systemd/user/
#   heartbeat.env.example              → эталон; реальный файл — ~/.config/heartbeat/heartbeat.env (0600)
#
# Применение (от имени app-runner; root нужен только если linger ещё не включён):
#   install -D -m 0755 /opt/appdata/config/node/heartbeat/heartbeat.sh ~/.local/bin/heartbeat.sh
#   install -D -m 0644 /opt/appdata/config/node/heartbeat/heartbeat.service \
#                      /opt/appdata/config/node/heartbeat/heartbeat.timer ~/.config/systemd/user/
#   install -D -m 0600 /opt/appdata/config/node/heartbeat/heartbeat.env.example \
#                      ~/.config/heartbeat/heartbeat.env      # и вписать токены
#   systemctl --user daemon-reload && systemctl --user enable --now heartbeat.timer
#
# Как попасть под app-runner без «рута насовсем»: `machinectl shell app-runner@` (root один раз,
# оболочка уже с XDG_RUNTIME_DIR) либо `sudo -iu app-runner` и
# `export XDG_RUNTIME_DIR=/run/user/$(id -u)`. Linger нужен, чтобы таймер работал без входа в
# сессию: `loginctl enable-linger app-runner` (на этой ВМ включён при установке).
#
# Такт: POST в external-endpoint Gatus; любой ответ кроме 200/204 — эскалация напрямую в ntfy
# (заголовок Title по-английски: HTTP-заголовки только ASCII, тело — UTF-8); если и ntfy не принял,
# exit 1 и строка «молчит и сторож, и канал» в журнале.
#
# Приёмка: `systemctl --user list-timers heartbeat.timer` (следующий запуск < минуты),
# `journalctl --user -u heartbeat.service -n 3` → «сторож принял heartbeat (HTTP 200)», в Gatus —
# свежий last push. Проверка эскалации: `docker compose stop` на VPS и один такт — в ntfy приходит
# «heartbeats: gatus down».
#
# Проверено на заглушках (29.11): 200 → выход 0 без эскалации; 401 → эскалация доставлена;
# 401 + ntfy 503 → exit 1 с явной строкой.
#
# Проверено на живой паре ВМ↔VPS (29.11): такт раз в минуту → «сторож принял heartbeat (HTTP 200)»;
# после `docker compose stop gatus` на VPS — «сторож НЕ принял heartbeat (HTTP 502)» (502 отдаёт
# Caddy: домен жив, бэкенда нет) → «эскалация доставлена в ntfy (HTTP 200)», пуш в телефон пришёл.

# --- грабля: путь конфига зависит от семьи пакета -----------------------------
#
# На этой ВМ (MicroOS/openSUSE) юнит пакета читает /etc/sysconfig/node_exporter-loc,
# а на узле skld00 (Arch) — /etc/conf.d/node_exporter-loc. Если положить файл «не по той»
# семье, юнит стартует с ПУСТЫМИ аргументами и падает в цикл Restart=always: в статусе
# видно SubState=auto-restart и растущий NRestarts (на живой ВМ было 4691 рестарт),
# а в журнале — обычный список коллекторов и "Listening on", без единой ошибки.
# Проверка, которая сразу отличает это: `systemctl cat node_exporter-loc | grep EnvironmentFile`.
#
# Проверено 30.11: после установки файла в /etc/sysconfig экспортёр поднялся на [::]:9100,
# up{host="smotrilnya",job="node"} стал 1, висевший TargetDown ушёл в resolved.
