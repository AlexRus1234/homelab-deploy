# panelka — ВМ кеш-прокси и зеркал

**Адрес LAN:** `172.20.6.9/16` · **Плечо p2p:** `172.21.6.230/24` (vmbr1) · **Гипервизор:** `yadr01`
**ОС:** Arch Linux (клонируется из шаблона, спецификация — [`02_спецификация_вм.md`](../../docs/Инфраструктура/02_спецификация_вм.md))
**Роль:** NORA (pull-through кэш для npm/go/OCI) и Хражевник (кеш-прокси и зеркало linux-репозиториев) + агенты наблюдаемости

## Что запущено

| Порт | Юнит | Что | Образ |
| :--- | :--- | :--- | :--- |
| `10001` | `01-nora` | NORA — артефакт-реестр/pull-through кэш (`:4000` внутри), хранилище в RustFS `nora-storage` по p2p | `build/nora:latest` |
| `10002` | `02-khrazhevnik` | Хражевник — репозитории и кеш-прокси (`:29202` внутри) | `alexrus1234/khrazhevnik:latest` |
| `10003` | `02-khrazhevnik` | Админка Хражевника (`:30202` внутри) | тот же образ |

Состояние: `/opt/appdata/db/nora`, `/opt/appdata/db/khrazhevnik/spool` (диск Data, `noatime`).
Секреты — `/opt/appdata/config/{nora,khrazhevnik}/*.env` (gitignored).

**Важно:** в юните Хражевника два `PublishPort`, поэтому метка `port-10002` обязательна — Pomen
берёт контейнер по `ContainerName`, а при нескольких портах без метки выбрал бы первый попавшийся.

## Что тянет контур, а что делается руками

| Часть | Механизм | Что именно |
| :--- | :--- | :--- |
| Контейнеры (`quadlets/`) | **Pull по пушу**: Forgejo → `webhook-loc:9000/hooks/sync-panelka` → `sync-state.sh` → `rsync --delete` quadlets → `daemon-reload` → старт `*.network` → `podman auto-update` → точечный restart изменённых `.container` | nora, khrazhevnik |
| Конфиги приложений (`app-configs/{nora,khrazhevnik}/`) | тот же push, `rsync` **без** `--delete` в `/opt/appdata/config/` | `*.env.example` (реальные `.env` живут на ВМ) |
| Агенты наблюдаемости (`app-configs/node/`) | **руками** (root: пакеты и `/etc`), раскладка и приёмка — [`app-configs/node/README.md`](app-configs/node/README.md) | `node_exporter-loc`, `prometheus-podman-exporter-loc`, `vector-loc`, `vmagent-loc` |
| Секреты | руками, gitignored | `nora.env`, `khrazhevnik.env`; секрет хука — `~app-runner/.config/webhook-loc/hooks.yaml` |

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

Проверено 30.11: `up{node}=1`, `up{podman}=1`, `podman_container_info` — 2 контейнера (nora,
khrazhevnik), журнал идёт с `host="panelka"`, p2p до склада 1.1 мс.

## Грабли

- **Нет p2p — нет метрик.** Если плечо `172.21.6.230` не поднято, `vmagent` копит очередь на диске
  (`remoteWrite.maxDiskUsagePerURL=512MB`) и досылает после восстановления; на графиках будет разрыв.
- **`pacman -Ss` с несколькими именами** даёт пустой вывод (поиск по «И»).
- **`podman ps` под `alexrus1234` пуст** — контейнеры принадлежат `app-runner`.
- **Экспортёр контейнеров** собран с libpod v6: при мажорном обновлении podman его пересобирают,
  иначе он читает хранилище кодом чужой мажорной версии.
