# smotrilnya — ВМ мониторинга (yadr01)

> **Узел:** YADR01 (Proxmox). **ОС:** openSUSE MicroOS (Tumbleweed-генерация).
> **Адрес LAN:** `172.20.6.13/16` статиком, шлюз и DNS `172.20.0.1` *(MAC зарезервирован;
> если адрес другой — правятся две джобы в `app-configs/vmagent/scrape.yml` и два адреса
> в `app-configs/node/*`)*.
> **Плечо на P2P-линк:** `172.21.6.201/24`, без шлюза (бридж `vmbr1`).
>
> Роль: сбор и проверка (V²) → хранение на SKLD00 (V²) → показ (G). Хранилище
> (VictoriaMetrics/VictoriaLogs) здесь НЕ живёт: оно LXC-инстансами на SKLD00.
>
> **Модель — чистый исполнитель.** Всё состояние, которое может жить вне ВМ, живёт вне ВМ:
> метрики и логи — на SKLD00, конфиги — в git. Локально остаётся только вынужденное:
> каталоги в `/var/lib` (sqlite Grafana, тишины Alertmanager, буфер vmagent) и образы podman.

## Диски

| Диск | Размер | Что лежит | Почему так |
| :--- | :--- | :--- | :--- |
| `scsi0` (единственный) | **24 ГиБ** | ОС (A/B-снапшоты `transactional-update`), `/opt/appdata/config` (конфиги из git), `/var/lib/{grafana,alertmanager,vmagent}`, образы podman (~1.5 ГиБ), журнал, состояние Vector (`/var/lib/vector-loc`) | ниже 20 ГиБ selfinstall-образ MicroOS не разворачивается; второго диска у ВМ нет и он не нужен: `vmagent` ограничен `-remoteWrite.maxDiskUsagePerURL=512MB`, Vector пишет в память, sqlite и тишины занимают десятки мегабайт |

Состояние по сервисам:

| Сервис | Где состояние |
| :--- | :--- |
| метрики | VictoriaMetrics на SKLD00 `172.20.50.100:8428` |
| логи | VictoriaLogs на SKLD00 `172.20.50.101:9428` |
| Grafana (пользователи, настройки UI) | локальная sqlite, `/var/lib/grafana`; дашборд и источник данных — provisioning из git |
| Alertmanager (silences, журнал уведомлений) | локально, `/var/lib/alertmanager` — внешнего хранилища у него нет |
| vmagent | локально, `/var/lib/vmagent` — это очередь отправки, а не данные |

База `grafana` на PostgreSQL SKLD00 **не используется**: её там нет, а создание — изменение
на NAS, которого эта ВМ не делает. Дашборды и источники данных ведутся в git (provisioning),
в sqlite остаются только пользователи и настройки UI — расходное.

## Что тянет контур, а что делается руками

| Часть | Механизм | Что именно |
| :--- | :--- | :--- |
| Шесть контейнеров (`quadlets/`) | **Pull по пушу**: webhook `:9000` → `sync-state.sh` → sparse-checkout этой папки → `rsync --delete` quadlets → `daemon-reload` → старт `*.network` → `podman auto-update` → точечный restart изменённых `.container` | grafana, vmagent, vmalert, blackbox, alertmanager, matrix-receiver |
| Конфиги приложений (`app-configs/{grafana,vmagent,vmalert,blackbox,alertmanager,matrix-receiver}`) | тот же push, `rsync` **без** `--delete` в `/opt/appdata/config/` | provisioning Grafana, scrape, правила, политика алертов |
| Конфиги уровня хоста (`app-configs/node/`) | **руками** | агент работает от `app-runner` и в `/etc` не пишет; раскладка и команды — `app-configs/node/README.md` |
| Heartbeat для сторожа вне дома (`app-configs/node/heartbeat/`) | **руками, user-юнит `app-runner`** | `heartbeat.sh` → `~/.local/bin`, юниты → `~/.config/systemd/user/`, конфиг → `~/.config/heartbeat/heartbeat.env` (0600). Root не нужен ни на одном шаге, нужен включённый linger; команды — `app-configs/node/README.md` |
| Агенты-пакеты (`node_exporter-loc`, `vector-loc`, `prometheus-podman-exporter-loc`, `webhook-loc`) | **руками**, `transactional-update pkg install …` + **полный** `reboot` | из своего rpm-md `zypper-tw-alexrus1234` |
| Секреты | руками, gitignored | `/opt/appdata/config/grafana/grafana.env` (SSO-креды); `~app-runner/.config/webhook-loc/secrets.env` (SYNC_SECRET и VM_SECRET) — сам `hooks.yaml` собирается из шаблона в git |

Отдельно про правку конфигов: `sync-state.sh` перезапускает юниты **только** при изменениях в
`quadlets/`. Конфиг, смонтированный файлом (`scrape.yml`, `blackbox.yml`), после `rsync` в
контейнере остаётся старым: новый файл — это новый inode, а контейнер держит прежний. Поэтому
правка такого конфига применяется в три шага: `git pull` → `rsync` (их делает `sync-state.sh`) →
`systemctl --user restart <юнит>`.

Для правил алертинга и маршрутов третий шаг больше не ручной: шаг 7 `sync-state.sh` сам дёргает
`GET :10002/-/reload` (vmalert) и `POST :10003/-/reload` (alertmanager), если в пуше менялись
`app-configs/vmalert/` или `app-configs/alertmanager/`. Рестарт для них — плохой инструмент:
vmalert держит состояние алертов в памяти и после перезапуска рассылает ложные «resolved».
Остальные конфиги (`scrape.yml` vmagent, `blackbox.yml`) по-прежнему требуют
`systemctl --user restart` — у них ручки перечитывания нет. Приёмник в Matrix тоже без ручки
перечитывания, но шаг 7b `sync-state.sh` перезапускает его сам, если в пуше менялся
`app-configs/matrix-receiver/`.

## Хуки вебхука из гита (hooks.yaml)

`~app-runner/.config/webhook-loc/hooks.yaml` больше не правится руками: он собирается из шаблона
`app-configs/webhook/hooks.yaml.tpl` шагом 3b `sync-state.sh`. Секреты в репозиторий не попадают —
лежат в `~app-runner/.config/webhook-loc/secrets.env` (0600):

```sh
SYNC_SECRET=<секрет хука Forgejo, тот же, что в настройках вебхука>
VM_SECRET=<секрет этой ВМ в Intermasq, заголовок X-VM-Secret>
```

Что даёт шаблон: два хука — `sync-smotrilnya` (деплой, HMAC `X-Gitea-Signature`) и `podman`
(статус контейнеров для Intermasq, заголовок `X-VM-Secret`, ответ — `podman ps --format json`).
Второго раньше не было, и Intermasq показывал «Hook not found» с пустым списком контейнеров.

Порядок разовой настройки:

```sh
sudo -u app-runner sh -c 'umask 077; cat > ~/.config/webhook-loc/secrets.env <<EOF
SYNC_SECRET=...
VM_SECRET=...
EOF'
# затем любой пуш в main (или ручной вызов хука) — шаг 3b соберёт hooks.yaml
```

Состояние на 30.11: `secrets.env` создан на ВМ (0600, app-runner), хук `podman` собирается шагом 3b.

Оговорки:
- перезапуск `webhook-loc` планируется через `systemd-run --on-active=5`: деплой выполняется
  самим вебхуком, и прямой restart убил бы собственный HTTP-ответ;
- **первый пуш после правки `sync-state.sh` прогоняйте дважды**: bash читает скрипт по ходу
  выполнения, и подмена файла на диске во время работы может оборвать прогон на середине.

## SSO Grafana через Authentik (15.4, п. 4.8)

Шаблон переменных — `app-configs/grafana/grafana.env.example`, рабочий файл `grafana.env` на ВМ
(gitignored). `AUTO_LOGIN` не включаем: локальный admin остаётся запасным входом.

Порядок:

1. **Authentik** (`https://authentic.yadr00.internal`, API/интерфейс на `172.20.5.4:9000`):
   Providers → Create → **OAuth2/OpenID Provider**; Application → Create (slug, например `grafana`);
   Redirect URI: `https://grafana.smotrilnya.yadr01.internal/login/generic_oauth`;
   Client type `confidential`; Scopes по умолчанию (`openid profile email`).
   Группа `Grafana Admins` — для тех, кто должен получить Admin.
2. **Точные эндпоинты** не угадывать, а взять из discovery (проверено 30.11 для слага `grafana`):
   authorize/token/userinfo — общие `/application/o/…`, а не `/o/<slug>/…`; слаг только в issuer
   и `end-session`.
   `curl -s https://authentic.yadr00.internal/application/o/<slug>/.well-known/openid-configuration`
   → `authorization_endpoint`, `token_endpoint`, `userinfo_endpoint`, `end_session_endpoint`.
3. **grafana.env** на ВМ: заполнить `GF_AUTH_GENERIC_OAUTH_*` из шаблона, затем
   `systemctl --user restart 00-grafana` (quadlet) и проверка: `curl -s -o /dev/null -w '%{http_code}'
   https://grafana.smotrilnya.yadr01.internal/login` → 200.
4. **Домен** (зона владельца): `grafana.smotrilnya.yadr01.internal` → `172.20.6.2` (Caddy),
   wildcard `*.smotrilnya.yadr01.internal` в dnsmasq/Intermasq; Caddy — маршрут на `172.20.6.13:10000`
   с сертификатом Step-CA. Проверка: `resolvectl query grafana.smotrilnya.yadr01.internal`.

**Состояние на 30.11 — работает.** Домен `grafana.smotrilnya.yadr01.internal` → Caddy `172.20.6.2`,
сертификат Step-CA; SSO через Authentik включён (`/login` содержит кнопку Authentik,
`/login/generic_oauth` → 302 на `authentic.yadr00.internal/application/o/authorize/`).

Разделение конфигурации SSO:
- несекретная часть (адреса, scopes, роль) — в git, `app-configs/grafana/grafana.env.oauth`,
  монтируется вторым `EnvironmentFile` (читается после `grafana.env` и перекрывает его);
- секреты (`CLIENT_ID`, `CLIENT_SECRET`) — только в `grafana.env` на ВМ, в git не попадают.

Две ловушки, на которых спотыкались:
1. **quadlet не поддерживает `EnvironmentFile=-/path`** — дефис попадает в путь, podman ищет
   `…/systemd/-/opt/…` и падает с кодом 125. Только полный путь без префикса.
2. **У Authentik authorize/token/userinfo общие** (`/application/o/...`), слаг только в `issuer`
   и `end-session`; Redirect URI в провайдере должен совпадать посимвольно —
   `https://grafana.smotrilnya.yadr01.internal/login/generic_oauth`, и это поле Redirect URI,
   а не Logout URI.

Роль: пока один пользователь — `ROLE_ATTRIBUTE_PATH='Admin'`. Маппинг через группу Authentik
оставлен закомментированным: он работает только если провайдер отдаёт claim `groups` в userinfo.

## Отклонения от ТЗ 15.4 (решения по ходу, зафиксированы)

| Пункт ТЗ | Как в ТЗ | Как сделано | Почему |
| :--- | :--- | :--- | :--- |
| 4.4, 4.5 | Healthchecks на VPS, пинги по ping-URL, grace 3 мин | Gatus + heartbeat-таймер: успешный пуш в Gatus, при неудаче — прямая эскалация в ntfy | в цепочке нет PyPI-зеркала для Django-приложения; Gatus — Go-сборка из своего реестра. Решение владельца |
| 4.3 | мост в Matrix отдельным пакетом `-loc` | quadlet `05-matrix-receiver` + конфиг в git, токен в gitignored `matrix.env` | правило владельца: конфиг живёт в гите и ставится пушем; пакет в `/etc` GitOps-агентом не управляется |
| 4.6 | на роутере апстримные `node_exporter` и `vector`, только настроить | `node_exporter-loc` (апстримного не было вовсе) и `vector-loc` вместо AUR `vector-bin` | запрет «ставить не из своих репозиториев»; `vector-bin` держал sink в blackhole и конфиг вне git |
| 4.9 | панель логов на источнике `victorialogs` | панель добавлена, плагин ставится при старте (`GF_INSTALL_PLUGINS`), плюс текстовая панель со ссылкой на UI VictoriaLogs | плагина нет в образе, а собирать новый образ ради него — лишний шаг; ссылка остаётся резервом |
| 4.6, ICMP | адреса назначает владелец | `1.1.1.1`, `8.8.8.8` (решение владельца 30.11) | проверка «жив ли путь наружу», не привязка к конкретному сервису |

Отдельно: джоба `incus` (ТЗ 4.1) была пропущена в первом проходе и добавлена 30.11 —
метрики контейнеров идут с `https://127.0.0.1:10000/1.0/metrics`.

## Дашборды

Provisioning из git (`app-configs/grafana/provisioning/dashboards/`), правки в UI не переживают
рестарт (`allowUiUpdates=false`).

| Файл | Что |
| :--- | :--- |
| `smotrilnya-overview.json` | прежний обзор наблюдаемости (ряды этой ВМ) |
| `homelab-overview.json` | сводный: узлы (up по host/job), контейнеры, probe, load/память/корень, строка гипервизоров Proxmox, ZFS (ARC, пул, датасеты), SMART (температуры, износ, статус) |

**Проверено на образе `68d1c7408c59` (30.11):** datasource `prometheus` в образе есть
(`/usr/share/grafana/data/plugins-bundled`: prometheus, loki, influxdb, elasticsearch, postgresql,
mysql, tempo, zipkin…). Прогон дашборда через сам Grafana (`/api/datasources/proxy/uid/victoriametrics`)
дал данные по всем 20 запросам панелей.

**Логи — ссылкой:** в дашборде строка «Логи» с текстовой панелью «Где смотреть логи» —
ссылки на UI VictoriaLogs (`http://172.20.50.101:9428/select/vmui`) и готовые запросы LogsQL по
каждому хосту (`host:SKLD00`, `host:smotrilnya`, `host:obshaga`, `host:panelka`). Проверено:
за 24 часа в складе есть все четыре хоста.

**Панель логов внутри дашборда не сделана:** плагина `victoriametrics-logs-datasource` в образе нет и в bundled-наборе его
не будет — он ставится только отдельно. Варианты: `GF_INSTALL_PLUGINS` в quadlet (тянет zip с
grafana.com при первом старте, нужен выход в интернет) либо панель не делать. Пока дашборд без логов;
данные при этом собираются, их видно в собственном UI VictoriaLogs.

## Порты (нумерация этой ВМ, от 10000)

| Порт | Юнит | Что |
| :--- | :--- | :--- |
| `10000` | `00-grafana` | Grafana UI (`:3000` внутри) |
| `10001` | `01-vmagent` | vmagent (`:8429`) — служебный UI/метрики |
| `10002` | `02-vmalert` | vmalert (`:8880`) |
| `10003` | `04-alertmanager` | Alertmanager (`:9093`) |
| `10004` | `03-blackbox` | blackbox_exporter (`:9115`) |
| `10005` | `05-matrix-receiver` | приёмник вебхуков Alertmanager (`:12345` внутри) |

Службы хоста — вне диапазона 10000+, потому что это не контейнеры:
`node_exporter-loc` → `:9100`, `prometheus-podman-exporter-loc` → `:9882` (оба слушают все
интерфейсы, см. ниже), `webhook-loc` (приём вебхуков Forgejo) → `172.20.6.13:9000/hooks/<id>`.

**Адресация «контейнер → хост».** vmagent работает в rootless-контейнере (bridge `10.89.0.0/24`),
и хост ему доступен по спец-адресу `host.containers.internal` = `169.254.1.2`, который podman
прописывает в `/etc/hosts` контейнера. Обращение к `172.20.6.13:9100` из контейнера даёт
`connection refused`: это его собственный namespace, а не хост. Поэтому экспортёры слушают `:9100`
и `:9882` (все интерфейсы), а цели скрейпа — `host.containers.internal:9100` / `:9882`.
Привязка экспортёра к LAN-адресу ВМ ломает скрейп — проверено на месте.

## Образы

| Образ | Тег | Что за версия сейчас |
| :--- | :--- | :--- |
| `git.yadr00.internal/build/grafana` | `latest` | v13.3.0 |
| `git.yadr00.internal/build/victoria-tools` (vmagent + vmalert) | `latest` | v1.155.0 |
| `git.yadr00.internal/build/blackbox_exporter` | `latest` | v0.29.1 |
| `git.yadr00.internal/build/alertmanager` | `latest` | v0.34.2 |

Политика — как во всём контуре: `:latest` + `AutoUpdate=registry`, обновление
приходит пушем (`sync-state.sh` → `podman auto-update`) и ночным таймером
03:00–04:00. Пин по digest с этой политикой несовместим: если понадобится
заморозить версию, у юнита ставится `Image=…@sha256:…` **без** `AutoUpdate`, и
тогда обновление — только правкой строки в git.

## Что не скрейпится и почему

Экспортёры SKLD00 (`node_exporter-loc`, `smartctl_exporter-loc`, `zfs_exporter-loc`)
слушают только `172.26.50.1` — адрес бриджа `observ0`, который из LAN не
маршрутизируется. Их забирает `victoriametrics1` внутри узла. Вариант «а»:
источники не выставляются в сеть, в обмен на это снаружи их не видно.

## Порядок первого запуска

1. ВМ установлена, сеть готова (статик на LAN + плечо на `vmbr1`).
2. **В образе `16.0.0-SelfInstall` нет podman, git и rsync** — ставятся пакетами:
   `transactional-update pkg install podman git rsync`, затем **полный** `reboot`
   (`transactional-update reboot` может выбрать soft-reboot и не переключить снапшот:
   проверка — `rpm -q podman` и `snapper list`, активный снапшот помечен `*`).
3. Пользователь контейнеров: `useradd -m -s /bin/bash app-runner`, `loginctl enable-linger app-runner`,
   от `app-runner`: `systemctl --user enable --now podman.socket` (сокет обязателен user-юниту
   podman-exporter — в пакете стоит `Requires=podman.socket`).
4. Каталоги состояния — **до** первого старта контейнеров, иначе podman создаст их от root
   и uid 472/10001 внутрь не запишут:
   `install -d -o app-runner -g app-runner -m 0750 /var/lib/grafana /var/lib/alertmanager /var/lib/vmagent`.
5. Агенты: `transactional-update pkg install node_exporter-loc vector-loc prometheus-podman-exporter-loc webhook-loc`,
   полный `reboot`, затем конфиги хоста по `app-configs/node/README.md`, `systemctl enable --now node_exporter-loc vector-loc`
   и user-юниты от `app-runner`: `prometheus-podman-exporter-loc`, `webhook-loc`
   (ни один из них не включается скриптлетами пакета — только руками).
6. В `/opt/appdata/config/grafana/grafana.env` — пароль администратора Grafana (файл gitignored).
7. Хук: `~app-runner/.config/webhook-loc/opts` с `-ip 0.0.0.0 -port 9000 -urlprefix hooks`
   (дефолт юнита — `127.0.0.1:9001`, из LAN он недостижим), `~app-runner/.config/webhook-loc/hooks.yaml`
   с хуком `sync-smotrilnya` (HMAC по заголовку `X-Gitea-Signature`), вебхук в Forgejo на
   `http://172.20.6.13:9000/hooks/sync-smotrilnya`.
8. Первый прогон — **руками**: контур применяет только разницу коммитов, а в свежем чек-ауте разницы нет
   (`sync-state.sh` выходит на «Изменений не найдено» до `rsync`). От `app-runner`:
   `mkdir -p ~/.config/containers/systemd /opt/appdata/config` (rsync не создаёт промежуточные каталоги) →
   `rsync -rlptD --delete servers/yadr01/smotrilnya/quadlets/ ~/.config/containers/systemd/` →
   `rsync -rlptD servers/yadr01/smotrilnya/app-configs/ /opt/appdata/config/` →
   `systemctl --user daemon-reload` → `systemctl --user start apps-network.service` →
   `systemctl --user start 00-grafana 01-vmagent 02-vmalert 03-blackbox 04-alertmanager`.
   Quadlet-юниты **не включаются**: `systemctl enable` отвечает «transient or generated», автозапуск
   обеспечивает генератор через `default.target.wants` — проверка `ls /run/user/<uid>/systemd/generator/default.target.wants/`.
9. Дальше — авто: любой push в эту папку запускает `sync-state.sh` через вебхук. Приёмка: `systemctl --user status`
   по пяти юнитам, `curl` на `:10000/api/health`, таргеты `up` в vmagent (`:10001/targets`).
   Grafana не поднимется без `/opt/appdata/config/grafana/grafana.env` (`EnvironmentFile=` без минуса —
   файл обязателен), vmalert не поднимется, если `-rule` указывает на каталог, а не на маску `*.yml`.
   Дашборд `smotrilnya-overview` появляется в папке HomeLab сам: провайдер опрашивает каталог раз в 30 с.
   Если менялся файл источника данных (`provisioning/datasources/`), нужен один `systemctl --user restart 00-grafana` —
   datasource-провижнинг читается при старте, в отличие от дашбордов.
   Если при этом меняется `uid` источника на уже работающей Grafana, провижнинг ищет его по новому uid,
   не находит и **валит весь сервис**: `Datasource provisioning error: data source not found`, юнит в `failed`.
   Лечение — удалить `/var/lib/grafana/grafana.db` (там только пользователи и настройки UI) и запустить заново;
   на свежей ВМ этой ситуации не бывает, потому что источник создаётся сразу с нужным uid.

## Что проверено, а что на месте

- Проверено по собранным артефактам: имена пакетов и юнитов, uid/gid образов
  (`victoria-tools`/`alertmanager`/`blackbox` — 10001, `grafana` — 472:0), пути
  конфигов в образах, дефолтные порты, теги и дайджесты всех четырёх образов в своём реестре.
- Проверено на самой ВМ (`rpm -q`): образ `16.0.0-SelfInstall` **не содержит** podman, git, rsync,
  crun, nano и qemu-guest-agent; `containers-common` тоже нет — дефолты лежат в `/usr/share/containers`,
  `registries.conf` в `/etc` отсутствует и не нужен при полных именах образов.
- **Проверить на месте:** эндпоинты здоровья `/health` у vmagent/vmalert (в образе
  `HEALTHCHECK` на них уже стоит), поведение `UserNS=keep-id` для uid 472 у Grafana,
  и что `prometheus-podman-exporter-loc` в user-режиме видит контейнеры `app-runner`.

## Приёмник алертов в Matrix (`05-matrix-receiver`)

Мост «Alertmanager → Matrix» — обычный quadlet этой ВМ, а не пакет: конфиг живёт в гите
(`app-configs/matrix-receiver/config.yaml`), образ — из своего реестра
(`git.yadr00.internal/build/matrix-alertmanager-receiver`, своя сборка зеркала
`Archive/metio-matrix-alertmanager-receiver`), порт `10005` → `12345` в контейнере.

Что делает: принимает вебхук Alertmanager `POST /alerts/<room>`, рендерит сообщение шаблоном и
отправляет в комнату Matrix. Ручки: `/alerts/<room>` (на `GET` — `405`) и `/metrics`; ручки
`/health` нет, поэтому healthcheck в юните — TCP (`nc -z`), а не HTTP.

### Единственный ручной шаг — токен

Конфиг читает токен из окружения (`access-token: ${MATRIX_ACCESS_TOKEN}`), а сам токен лежит
только на ВМ — в gitignored файле рядом с конфигом:

```sh
install -D -m 0600 /dev/stdin /opt/appdata/config/matrix-receiver/matrix.env <<'EOF'
MATRIX_ACCESS_TOKEN=syt_…
EOF
```

Файл переживает `rsync` (каталог конфигов синхронизируется без `--delete`). Без него контейнер не
стартует — и это правильно: с пустым токеном сервис всё равно вышел бы с ошибкой
`Could not fetch Matrix rooms … M_UNKNOWN_TOKEN`.

### Комната и маршрут

- Комната «мониторинг»: `!B1ZLgGqlmCs1F61fWkIKcDYAGNvmljWWR2PnBe_osns`, бот `@alerts`.
- В конфиге она названа коротко (`room-mapping.monitoring`), поэтому URL вебхука читаемый:
  `http://172.20.6.13:10005/alerts/monitoring`.
- В `alertmanager.yml`: получатель один — `matrix`, туда идут все алерты; ветка `severity="critical"`
  только ускоряет доставку (`group_wait` 10s вместо 30s, повтор раз в час).

### Приёмка

```sh
systemctl --user is-active 05-matrix-receiver                   # active
ss -ltn | grep 10005                                            # слушает
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:10005/metrics   # 200
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:10005/alerts/monitoring   # 405
curl -s -X POST -H 'Content-Type: application/json' \
  -d '[{"labels":{"alertname":"TestAlert","severity":"critical","instance":"test"},
       "annotations":{"summary":"проверка доставки"}}]' \
  http://127.0.0.1:10003/api/v2/alerts                          # сообщение в комнате через ~10 с
```

Проверено локально на образе (не только на ВМ): firing и resolved доходят, `templating_failure_total`
равен нулю, неверный токен даёт `M_UNKNOWN_TOKEN` и выход.

### Грабля: `Exec=` в quadlet заменяет команду целиком

У образа Alertmanager нет `ENTRYPOINT`, только `CMD` (`/usr/local/bin/alertmanager --config.file=…
--storage.path=…`). Поэтому `Exec=` с одними флагами контейнер убивает:

```
exec: "--config.file=/etc/alertmanager/alertmanager.yml": no such file or directory
```

Бинарь надо указывать явно (`Exec=/usr/local/bin/alertmanager …`). Проверено локально на том же
образе: без пути — падение, с путём — `/-/healthy` отвечает 200.

Внешний адрес для ссылок в уведомлениях (`--web.external-url=http://172.20.6.13:10003`) — тоже
через `Exec=`: в конфиге Alertmanager ключа `external_url` нет, схема отвергает его и в `global`,
и на верхнем уровне. Без флага ссылка «Silence» в сообщениях Matrix ведёт на имя контейнера
(`http://b4be79f2fd63:9093`), то есть в никуда.
