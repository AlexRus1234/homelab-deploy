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
# Раскладка:
#   heartbeat.sh                       → /usr/local/bin/heartbeat.sh  (0755, root)
#   heartbeat.service, heartbeat.timer → /etc/systemd/system/
#   heartbeat.env.example              → эталон; реальный файл — /etc/sysconfig/heartbeat (0600)
#
# Применение (руками, от root — контур в /etc не пишет):
#   install -m 0755 /opt/appdata/config/node/heartbeat/heartbeat.sh /usr/local/bin/heartbeat.sh
#   install -m 0644 /opt/appdata/config/node/heartbeat/heartbeat.service \
#                   /opt/appdata/config/node/heartbeat/heartbeat.timer /etc/systemd/system/
#   # /etc/sysconfig/heartbeat — по образцу heartbeat.env.example (GATUS_URL, GATUS_TOKEN,
#   # NTFY_URL, NTFY_TOPIC, NTFY_TOKEN); токены только на ВМ
#   systemctl daemon-reload && systemctl enable --now heartbeat.timer
#
# Такт: POST в external-endpoint Gatus; любой ответ кроме 200/204 — эскалация напрямую в ntfy
# (заголовок Title по-английски: HTTP-заголовки только ASCII, тело — UTF-8); если и ntfy не принял,
# exit 1 и строка «молчит и сторож, и канал» в журнале.
#
# Приёмка: `systemctl list-timers heartbeat.timer` (следующий запуск < минуты),
# `journalctl -u heartbeat.service -n 3` → «сторож принял heartbeat (HTTP 200)», в Gatus — свежий
# last push. Проверка эскалации: `docker compose stop` на VPS и один такт — в ntfy приходит
# «heartbeats: gatus down».
#
# Проверено на заглушках (29.11): 200 → выход 0 без эскалации; 401 → эскалация доставлена;
# 401 + ntfy 503 → exit 1 с явной строкой.
