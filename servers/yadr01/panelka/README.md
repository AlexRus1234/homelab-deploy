# panelka — ВМ кеш-прокси и зеркал

**Адрес LAN:** `172.20.6.9/16` · **Плечо p2p:** `172.21.6.230/24` (vmbr1) · **Гипервизор:** `yadr01`
**ОС:** Arch Linux (клонируется из шаблона, спецификация — [`02_спецификация_вм.md`](../../docs/Инфраструктура/02_спецификация_вм.md))
**Роль:** NORA (pull-through кэш для npm/go/OCI), Хражевник (кеш-прокси и зеркало linux-репозиториев), RustDesk-сервер (ID/релей) + агенты наблюдаемости

## Что запущено

| Порт | Юнит | Что | Образ |
| :--- | :--- | :--- | :--- |
| `10001` | `01-nora` | NORA — артефакт-реестр/pull-through кэш (`:4000` внутри), хранилище в RustFS `nora-storage` по p2p | `build/nora:latest` |
| `10002` | `02-khrazhevnik` | Хражевник — репозитории и кеш-прокси (`:29202` внутри) | `alexrus1234/khrazhevnik:latest` |
| `10003` | `02-khrazhevnik` | Админка Хражевника (`:30202` внутри) | тот же образ |
| `10015` | `03-rustdesk-hbbs` | RustDesk ID/rendezvous (`hbbs`), NAT-тест (порт−1) | `nora.panelka.yadr01.internal/rustdesk/rustdesk-server:latest` |
| `10016` tcp+udp | `03-rustdesk-hbbs` | RustDesk: регистрация ID, hole punching (`-p 10016`) | тот же образ |
| `10017` | `04-rustdesk-hbbr` | RustDesk: релей (`hbbr -p 10017`) | тот же образ |

**Порты — из общего ряда ВМ (10000+), тройка обязана быть последовательной:** клиент выводит соседние
порты из значения в поле `ID Server` (HTTP API = порт−2, NAT-тест = порт−1), а адрес релея получает из
`hbbs -r`. Поэтому в клиенте пишется `172.20.6.9:10016` — порт в этом поле принимается. Образ —
**апстримный** (`rustdesk/rustdesk-server`), своей сборки нет: его отдаёт pull-through кеш NORA,
`AutoUpdate=registry` работает по тегу `latest`. `10018/10019` (WebSocket для веб-клиента) не публикуются.

Состояние: `/opt/appdata/db/nora`, `/opt/appdata/db/khrazhevnik/spool`, `/opt/appdata/db/rustdesk` (ключи + sqlite, диск Data, `noatime`).
Секреты — `/opt/appdata/config/{nora,khrazhevnik}/*.env` (gitignored).

**Важно:** в юните Хражевника два `PublishPort`, поэтому метка `port-10002` обязательна — Pomen
берёт контейнер по `ContainerName`, а при нескольких портах без метки выбрал бы первый попавшийся.

## Что тянет контур, а что делается руками

| Часть | Механизм | Что именно |
| :--- | :--- | :--- |
| Контейнеры (`quadlets/`) | **Pull по пушу**: Forgejo → `webhook-loc:9000/hooks/sync-panelka` → `sync-state.sh` → `rsync --delete` quadlets → `daemon-reload` → старт `*.network` → `podman auto-update` → точечный restart изменённых `.container` | nora, khrazhevnik, rustdesk-hbbs, rustdesk-hbbr |
| Конфиги приложений (`app-configs/{nora,khrazhevnik}/`) | тот же push, `rsync` **без** `--delete` в `/opt/appdata/config/` | `*.env.example` (реальные `.env` живут на ВМ) |
| Агенты наблюдаемости (`app-configs/node/`) | **руками** (root: пакеты и `/etc`), раскладка и приёмка — [`app-configs/node/README.md`](app-configs/node/README.md) | `node_exporter-loc`, `prometheus-podman-exporter-loc`, `vector-loc`, `vmagent-loc` |
| Секреты | руками, gitignored | `nora.env`, `khrazhevnik.env`; секрет хука — `~app-runner/.config/webhook-loc/hooks.yaml` |

## RustDesk: сервер ID и релей (`03-rustdesk-hbbs`, `04-rustdesk-hbbr`)

Роль: `hbbs` — регистрация ID и hole punching, `hbbr` — релей. Доступ строго из LAN и через VPN
(`labhome`): на `SHLZ00` DNAT под эти порты нет, `10018/10019` не публикуются. В веб-клиенте RustDesk
нужды нет, поэтому WebSocket-порты закрыты.

| Что | Значение |
| :--- | :--- |
| ID Server (клиент) | `172.20.6.9:10016` — raw TCP, через Caddy не ходит; зона `*.internal` для этого поля не годится (она ведёт на Caddy) |
| Relay (клиент) | пусто — адрес приходит от `hbbs -r 172.20.6.9:10017` |
| Key (клиент) | `/opt/appdata/db/rustdesk/id_ed25519.pub` (одна строка base64) |
| API Server (клиент) | пусто — это только RustDesk Server **Pro** |
| Состояние | `/opt/appdata/db/rustdesk`: `id_ed25519`, `id_ed25519.pub`, `db_v2.sqlite3` |

Каталог состояния создаётся **до** первого старта, владельцем `app-runner` (образ работает от root,
rootless-podman мапит его на него же):

```sh
install -d -o app-runner -g app-runner -m 0750 /opt/appdata/db/rustdesk
```

Приёмка:

```sh
systemctl --user is-active 03-rustdesk-hbbs 04-rustdesk-hbbr
ss -ltnup | grep -E ':(10015|10016|10017)'
nc -zv 172.20.6.9 10016 && nc -zuv 172.20.6.9 10016 && nc -zv 172.20.6.9 10017
```

Доступность снаружи проверяется пробами `probe-tcp` (`172.20.6.9:10016`, `:10017`) из
`servers/yadr01/smotrilnya/app-configs/vmagent/scrape.yml` — HTTP-health у сервера нет.

## Агенты наблюдаемости

| Что | Порт | Куда пушит |
| :--- | :--- | :--- |
| `node_exporter-loc` | `127.0.0.1:9100` | — (забирает `vmagent-loc`) |
| `prometheus-podman-exporter-loc` | `127.0.0.1:9882` | — (user-юнит `app-runner`) |
| `vmagent-loc` | `127.0.0.1:8429` (API) | метрики → `http://172.21.6.100:8428/api/v1/write` (**p2p**) |
| `vector-loc` | — | журнал → `http://172.21.6.101:9428/insert/elasticsearch/` (p2p) |

Метки: `{instance: "panelka", host: "panelka"}`. В отличие от `obshaga`, трафик идёт не по LAN, а
по p2p-плечу `172.21.6.230`; проверка пути — `ping -c1 172.21.6.100` (на живой ВМ 1.1 мс).

Установка пакетов — из своего репозитория (репозиторий настраивается так же, как на obshaga):

```sh
sudo pacman -S --needed node_exporter-loc vector-loc vmagent-loc prometheus-podman-exporter-loc
```

## Приёмка

```sh
systemctl is-active node_exporter-loc vector-loc vmagent-loc
systemctl --user is-active prometheus-podman-exporter-loc      # от app-runner
ss -ltn | grep -E ':(9100|9882|8429)'                          # только 127.0.0.1
ping -c1 -W2 172.21.6.100                                      # путь до склада по p2p
```

Со склада: `up{host="panelka"}` = `job=node` и `job=podman`; логи — `host:"panelka"` в VictoriaLogs.

Проверено 30.11 и 09.12: `up{node}=1`, `up{podman}=1`, `podman_container_info` — 4 контейнера
(nora, khrazhevnik, rustdesk-hbbs, rustdesk-hbbr), журнал идёт с `host="panelka"`, p2p до склада 1.1 мс.

## Журнал

**2026-12-09 — заведён RustDesk-сервер** (`03-rustdesk-hbbs`, `04-rustdesk-hbbr`, апстримный образ через
NORA). Чем доказано: `ss -ltnup` на ВМ показывает `:10015`, `:10016` tcp+udp, `:10017`; в логах
`Listening on tcp/udp :10016` и `relay-servers=["172.20.6.9:10017"]`; с соседней ВМ TCP-порты
открываются, UDP `10016` отвечает. Грабли прохода: `User=` в квадлете ломает создание базы, порты
нельзя брать «свободные по одному» — тройка обязана быть последовательной и не пересекаться с
опубликованными портами соседних сервисов.

## Грабли

- **Нет p2p — нет метрик.** Если плечо `172.21.6.230` не поднято, `vmagent` копит очередь на диске
  (`remoteWrite.maxDiskUsagePerURL=512MB`) и досылает после восстановления; на графиках будет разрыв.
- **`pacman -Ss` с несколькими именами** даёт пустой вывод (поиск по «И»).
- **`podman ps` под `alexrus1234` пуст** — контейнеры принадлежат `app-runner`.
- **`User=` в квадлете RustDesk не задавать.** Образ пишет состояние в `/root` (свой WORKDIR) и рассчитан
  на root внутри контейнера: rootless-podman мапит этот root на `app-runner`, и файлы в томе получаются
  его. При `--user <uid>` база не создаётся — `unable to open database file` (проверено на копии образа).
- **Автообновление RustDesk идёт через кеш.** `AutoUpdate=registry` увидит новую версию, только если NORA
  перепроверяет upstream-манифест при запросе; если отдаёт закешированный — обновление не приедет, пока
  кеш в NORA не сброшен.
- **Образ RustDesk апстримный** (`WORKDIR /root`, `USER` не задан): если новая версия сменит рабочий
  каталог или пользователя, том `/root` и маппинг rootless перестанут совпадать — после обновления
  проверять `podman inspect` (WorkingDir) и наличие `id_ed25519` в томе.
- **Экспортёр контейнеров** собран с libpod v6: при мажорном обновлении podman его пересобирают,
  иначе он читает хранилище кодом чужой мажорной версии.
