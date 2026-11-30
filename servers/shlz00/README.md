# SHLZ00 — роутер: мониторинг узла (15.4, п. 4.6)

Узел живёт **без агента контура** (ТЗ 4.6: «SHLZ00 — вручную»): конфиги лежат здесь,
на узел попадают прогоном `apply.sh`, история `/etc` — в etckeeper.

## Что даёт

| Компонент | Куда | Что проверяет приёмка |
| :--- | :--- | :--- |
| `node_exporter-loc` | `127.0.0.1:9100` → vmagent | `up{host="SHLZ00",job="node"} = 1` |
| `blackbox_exporter-loc` (модуль `icmp`) | `127.0.0.1:9115` | `probe_success{job="probe-icmp"} = 1` |
| `vmagent-loc` | remote write → `172.20.50.100:8428` | серии с `host="SHLZ00"` в складе |
| `vector-loc` | IDS-логи Suricata → VictoriaLogs | `host:SHLZ00` в UI VictoriaLogs |
| `eve-cleanup.timer` | удаляет отработанные `eve-*.json` | `df -h /var/log/ids-ram` — десятки МБ |

## Что изменилось против прежнего состояния

Снято и заменено (решение владельца: «снести всё лишнее и поставить заново нормально»):

| Было | Стало | Причина |
| :--- | :--- | :--- |
| `vector-bin` 0.51.0 (AUR), конфиг `/etc/vector/vector.toml`, sink `blackhole` | `vector-loc` 0.59.0, `/etc/vector-loc/vector.yaml`, sink в VictoriaLogs | логи собирались и выбрасывались; формат отличался от obshaga/panelka; пакет — не из своего репозитория |
| Zeek (`zeek/zeek:lts`) | снят | 9 дней жил, но `/var/log/ids-ram/zeek` был пуст: второй сенсор ничего не давал, в ТЗ не заявлен |
| `node_exporter` — не установлен вовсе (паспорт узла утверждал обратное) | `node_exporter-loc` | метрик узла не было |

## Порядок применения

**Как доставить файлы на узел.** Репозиторий читается анонимно по HTTP (Forgejo `172.20.5.2:3000`,
TLS не настроен — `https://` вернёт `wrong version number`), поэтому клон не требует ни ключа,
ни токена:

```sh
sudo git clone --depth 1 http://172.20.5.2:3000/AlexRus1234/homelab-deploy.git /root/homelab-deploy
sudo git -C /root/homelab-deploy pull      # обновление в будущем
```

Альтернатива без git — `scp -r servers/shlz00 alexrus1234@SHLZ00:/tmp/`. Пуш с роутера не
работает (анонимно только чтение) — так и задумано: правки едут из репозитория.

```sh
# 1. пакеты (репозиторий pacman-alexrus1234 уже подключён)
sudo pacman -S --needed node_exporter-loc vmagent-loc vector-loc blackbox_exporter-loc

# 2. конфиги (идемпотентно, перезапускает только изменившиеся юниты)
sudo ./apply.sh

# 3. каталоги состояния: их создаёт tmpfiles.d из пакета vector-loc, но только при загрузке.
#    Без этого ExecStartPre (vector validate) падает на «data_dir does not exist».
sudo systemd-tmpfiles --create /usr/lib/tmpfiles.d/vector-loc.conf

# 4. включение служб (делает владелец: apply.sh не меняет enable-состояние)
sudo systemctl enable --now node_exporter-loc vmagent-loc vector-loc blackbox_exporter-loc
sudo systemctl enable --now eve-cleanup.timer

# 5. история /etc
sudo etckeeper commit "SHLZ00: vector-loc → VictoriaLogs, node_exporter-loc, vmagent-loc, blackbox icmp"
```

Проверка до включения служб: `DRY_RUN=1 ./apply.sh` — покажет, что будет обновлено.

## Ротация eve.json (делает Suricata, не мониторинг)

Юнит `eve-cleanup.timer` удаляет файлы, но **создавать их почасовыми должен сам Suricata** —
в его `suricata.yaml` (конфиг внутри контейнера, путь уточняется по `docker inspect suricata`):

```yaml
outputs:
  - eve-log:
      enabled: yes
      filename: eve-%Y%m%d-%H.json
      rotate-interval: hour
  - stats:
      enabled: no          # stats.log доходил до 74 МБ и никому не нужен
```

Без ротации Vector найдёт только прежний `eve.json`, который не подходит под маску
`eve-*.json` — поэтому шаг обязателен, порядок: правка конфига → `docker restart suricata` →
удаление старого `eve.json` (462 МБ) → `apply.sh`.

## Ожидаемые ошибки

| Симптом | Причина | Лечение |
| :--- | :--- | :--- |
| `pacman: неизвестный ключ CC3411…` | ключ подписи базы сменился, в связке узла старый | `pacman-key --add key.asc` + `--lsign-key <отпечаток>` с хоста репозитория |
| `probe_success{job="probe-icmp"} = 0`, в логе `operation not permitted` | нет `CAP_NET_RAW` | юнит пакета уже содержит `AmbientCapabilities=CAP_NET_RAW` — проверить `systemctl cat blackbox_exporter-loc` |
| ICMP = 0 без ошибок в логе | firewall режет исходящий ICMP | `nft list ruleset` на узле |
| в VL нет `host:SHLZ00` | Vector не видит файлы | `journalctl -u vector-loc -n 30`; маска `eve-*.json` против фактических имён |
| `vector-loc` падает на `validate` | нет `/etc/vector-loc/vector.yaml` (пакет его не поставляет, только объявляет backup) | файл кладёт `apply.sh` |

## IDS: Suricata + CrowdSec (app-configs/ids/)

До этой настройки Suricata стояла без правил (`0 signatures processed`), с `HOME_NET` вида «весь приват»
и слушала LAN-порт, а CrowdSec читал одиночный `eve.json`, который после включения ротации исчез.

| Файл | Что делает |
| :--- | :--- |
| `app-configs/ids/apply-ids.sh` | идемпотентно правит `~/uCPE/suricata/etc/suricata.yaml` (HOME_NET, types), `docker-compose.yml` (`-i enp6s0` — WAN), `/etc/crowdsec/acquis.yaml` (глоб `eve-*.json`); проверяет конфиг `suricata -T` и откатывает при ошибке |
| `app-configs/ids/suricata-update.service` + `.timer` | ежедневно 04:30 (+до 30 мин разброса) `suricata-update --no-test` внутри контейнера и `suricatasc -c reload-rules` |

Порядок:

```sh
cd /tmp/shlz00/app-configs/ids
DRY_RUN=1 sudo ./apply-ids.sh          # посмотреть, что изменится
sudo ./apply-ids.sh                    # применить (с бэкапами *.bak-ids и проверкой -T)
cd ~/uCPE/suricata && docker compose up -d   # пересоздать контейнер: сменился -i на WAN
docker exec suricata suricata-update --no-test
docker exec suricata suricatasc -c reload-rules || docker restart suricata
sudo systemctl restart crowdsec
sudo cp /tmp/shlz00/app-configs/ids/suricata-update.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now suricata-update.timer
```

Проверки: `docker logs suricata --tail 20` → `N signatures processed` вместо нуля; `cscli alerts list`;
`ls -la /var/log/ids-ram/suricata/` → растёт `eve-ГГГГММДД-ЧЧ.json`; в VictoriaLogs `host:SHLZ00`.

Что выключено осознанно: `payload` в `alert` (раздувает логи, без PCAP-разбора бесполезен),
`http-body`/`files` (объём), тип `stats` в eve (отдельный `stats.log` уже отключён).
