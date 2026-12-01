# obshaga — ВМ пользовательских сервисов

**Адрес LAN:** `172.20.5.17/16`, шлюз `172.20.0.1` · **Гипервизор:** `yadr00` (VM 115)
**ОС:** Arch Linux (клонируется из шаблона, спецификация — [`02_спецификация_вм.md`](../../docs/Инфраструктура/02_спецификация_вм.md))
**Роль:** пользовательские сервисы (стартовый дашборд, Matrix-клиент, заметки) + агенты наблюдаемости

## Что запущено

| Порт | Юнит | Что | Образ |
| :--- | :--- | :--- | :--- |
| `10000` | `00-homepage` | Homepage — стартовый дашборд (`:3000` внутри), виджеты Proxmox/Forgejo/AdGuard | `build/homepage:latest` |
| `10001` | `01-element-web` | Element Web — Matrix-клиент, статика на nginx-unprivileged (`:8080` внутри) | `build/element-web:latest` |
| `10004` | `04-memos` | Memos — заметки (`:5230` внутри), состояние в `/opt/appdata/db/memos` | `build/memos:latest` |
| `10005` | `05-mortis` | Mortis — мост старого API Memos 0.21.0 для MoeMemos (`:5231` внутри) | `build/mortis:latest` |

Сеть контейнеров — `apps.network` (netavark). Секреты — в `/opt/appdata/config/{homepage,memos}/*.env`
(gitignored), в репозитории только `*.env.example`.

## Что тянет контур, а что делается руками

| Часть | Механизм | Что именно |
| :--- | :--- | :--- |
| Контейнеры (`quadlets/`) | **Pull по пушу**: Forgejo → `webhook-loc:9000/hooks/sync-obshaga` → `sync-state.sh` → `rsync --delete` quadlets → `daemon-reload` → старт `*.network` → `podman auto-update` → точечный restart изменённых `.container` | homepage, element-web, memos, mortis |
| Конфиги приложений (`app-configs/{element-web,homepage,memos}/`) | тот же push, `rsync` **без** `--delete` в `/opt/appdata/config/` | `config.json`, `services.yaml`, `bookmarks.yaml`, `widgets.yaml`, `docker.yaml`, `proxmox.yaml` |
| Агенты наблюдаемости (`app-configs/node/`) | **руками** (root: пакеты и `/etc`), раскладка и приёмка — [`app-configs/node/README.md`](app-configs/node/README.md) | `node_exporter-loc`, `prometheus-podman-exporter-loc`, `vector-loc`, `vmagent-loc` |
| Секреты | руками, gitignored | `homepage.env`, `memos.env`; секрет хука — `~app-runner/.config/webhook-loc/hooks.yaml` |

Агент работает от `app-runner` (user-юниты, `linger` включён), контейнеры rootless — поэтому
`podman ps` от другого пользователя пуст, а контейнеры видны только под `app-runner`.

## Агенты наблюдаемости

| Что | Порт | Куда пушит |
| :--- | :--- | :--- |
| `node_exporter-loc` | `127.0.0.1:9100` | — (забирает `vmagent-loc`) |
| `prometheus-podman-exporter-loc` | `127.0.0.1:9882` | — (user-юнит `app-runner`) |
| `vmagent-loc` | `127.0.0.1:8429` (API) | метрики → `http://172.20.50.100:8428/api/v1/write` (LAN) |
| `vector-loc` | — | журнал → `http://172.20.50.101:9428/insert/elasticsearch/` |

Метки: `{instance: "obshaga", host: "obshaga"}` — строчными, как в ТЗ 15.4. Инстанс имени хоста у
ВМ — `archvm`, поэтому в `vector` метка `host` ставится в конфиге явно (иначе все логи схлопнулись
бы в один хост вместе с `panelka`).

Установка пакетов — из своего репозитория `pacman-alexrus1234` (Хражевник):

```sh
# разово: ключ и секция в /etc/pacman.conf — см. app-configs/node/README.md
sudo pacman -S --needed node_exporter-loc vector-loc vmagent-loc prometheus-podman-exporter-loc
```

`prometheus-podman-exporter-loc 2.0.0` собран с libpod **v6**, поэтому на хосте нужен `podman 6.x`
(на этой ВМ — 6.2.1, база SQLite). При мажорном обновлении podman экспортёр пересобирают.

## Приёмка

```sh
systemctl is-active node_exporter-loc vector-loc vmagent-loc
systemctl --user is-active prometheus-podman-exporter-loc      # от app-runner
ss -ltn | grep -E ':(9100|9882|8429)'                          # только 127.0.0.1
curl -s 127.0.0.1:8429/targets | head -c 200
```

Со склада (с любой машины лабы): `up{host="obshaga"}` = две серии (`job=node`, `job=podman`);
`node_uname_info{host="obshaga"}` отдаёт `nodename="archvm"`. Логи — в VictoriaLogs запрос
`host:"obshaga"`.

Проверено 30.11: `up{node}=1`, `up{podman}=1`, `podman_container_info` — 5 контейнеров, журнал идёт
с `host="obshaga"`.

## Грабли

- **Правка `app-configs/<dir>` сама по себе контейнер не перезапускает** — так было до 01.12:
  `rsync` кладёт новый файл на диск, а служба живёт со старым конфигом в памяти, потому что
  перезапуск срабатывал только на изменённый `.container`. Теперь шаг 3.5 в `sync-state.sh`
  находит юнит, который монтирует изменённый каталог, и перезапускает его
  (`Конфиг 'homepage' изменился — перезапуск: 00-homepage`). Если изменённому каталогу не нашлось
  юнита — скрипт пишет предупреждение в stderr.
- **`HOME` под вебхуком может быть пустым** — тогда `~/.config/containers/systemd` разворачивается
  в `/.config/...` и циклы по юнитам молча не находят ничего. В скрипте `HOME` получает умолчание
  `/home/app-runner`, путь собран в `UNIT_DIR`.
- **`pacman -Ss a b c`** ищет по «И»: несколько имён в одной команде дают пустой вывод. Проверять по одному.
- **`podman ps -a` пуст под `alexrus1234`** — это норма, контейнеры принадлежат `app-runner`.
- **`pacman -Syu` с 5.x на 6.x** мигрирует BoltDB→SQLite на ребуте; после загрузки проверять
  `podman ps -a` целиком: если часть контейнеров пропала — `podman system migrate --migrate-db`.
- **Имя хоста `archvm`** одинаково с `panelka` — нельзя полагаться на `_HOSTNAME` в метках.
