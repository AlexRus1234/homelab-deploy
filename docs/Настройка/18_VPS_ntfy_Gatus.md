# 18 — VPS: ntfy и Gatus (сторож вне дома)

> **Где:** арендованный VPS (Debian), Docker + нативный Caddy (гайд 12).
> **Зачем:** всё, что мы построили в 15.3–15.4, живёт в доме. Когда дом замолкает, сказать об этом
> должен кто-то снаружи. Здесь два внешних сервиса: **ntfy** — канал в телефон, **Gatus** — детектор
> молчания дома (heartbeat: ждёт пуш от ВМ `smotrilnya` и звонит, если пуш не пришёл).
> **Что не здесь:** сам heartbeat-таймер живёт на ВМ `smotrilnya` (ТЗ 4.5), здесь только приёмник.
> **Образы — свои:** собраны в `container-build` (`build/ntfy`, `build/gatus`) и лежат в реестре
> `git.yadr00.internal`. Апстримные `docker.io/*` на VPS не используются: цепочка та же, что у лабы,
> отступлением остаётся только Docker вместо пакетов.

## 0. Что должно быть до начала

| Что | Проверка |
| :--- | :--- |
| Образы в реестре | `build/ntfy:v2.38.3`, `build/gatus:v5.38.0` (теги — `latest` + версия) |
| Docker и compose-плагин | `docker --version`, `docker compose version` |
| Маршрут в лабу (Tailscale/Headscale) | `ping -c1 172.20.5.3` — реестр в Caddy LXC на `yadr00` |
| Имена и A-записи | `ntfy.alexrus1234.ru`, `gatus.alexrus1234.ru` (живые, проверены 29.11) |

Реестр отдаёт **анонимный pull** (Forgejo выдаёт токен без кредов) — `docker login` не нужен.
Обратная сторона: кто дотянется до реестра, тот и заберёт образы; поэтому вход в лабу — только
через Tailscale, публичного маршрута к реестру нет.

## 1. DNS до реестра

`git.yadr00.internal` внутри лабы — это `172.20.5.3` (Caddy перед Forgejo). На VPS надёжнее
зафиксировать адрес, чем зависеть от split-DNS:

```sh
echo "172.20.5.3 git.yadr00.internal" | sudo tee -a /etc/hosts
```

## 2. Корень Step-CA в доверие Docker

Без него pull падает с `x509: certificate signed by unknown authority`:

```sh
R=172.20.0.1:9000
curl -k --proto-default https "$R/roots.pem" -o /tmp/step-ca.crt    # 619 байт, иначе — не сертификат
openssl x509 -in /tmp/step-ca.crt -noout -subject -fingerprint -sha256
# ожидаемо: subject=O=HomeLAN, CN=HomeLAN Root CA
#           SHA256=99:2F:46:90:CA:51:5E:51:93:0E:7E:AA:33:6C:D0:3C:9C:0E:92:3F:CB:E0:10:CF:96:BA:F5:79:79:79:45:BF
sudo install -m 0644 /tmp/step-ca.crt /usr/local/share/ca-certificates/step-ca.crt
sudo update-ca-certificates        # ожидаемо: 1 added (и никаких «skipping step-ca»)
sudo systemctl restart docker
```

`--proto-default https` вместо явной схемы — не прихоть: URL без схемы curl трактует как **http**, а
step-ca отвечает на такое `400 Client sent an HTTP request to an HTTPS server` (48 байт вместо 619),
и в доверие попадает мусор. Проверено на живом VPS 29.11; `update-ca-certificates` в этом случае
предупреждает «it does not contain exactly one certificate».

Проверка: `docker pull git.yadr00.internal/build/gatus:v5.38.0` — образ тянется без `login`.

## 3. ntfy — канал в телефон

Оба контейнера живут в одной пользовательской сети: тогда Gatus ходит в ntfy по имени, а не через
хостовый loopback (об этом — грабли в §7). Сеть создаётся один раз:

```sh
docker network create lab-vps
sudo install -d -o 10001 -g 10001 -m 0750 /opt/ntfy/data
```

`/opt/ntfy/docker-compose.yml`:

```yaml
services:
  ntfy:
    image: git.yadr00.internal/build/ntfy:v2.38.3
    container_name: ntfy
    restart: unless-stopped
    command: serve
    environment:
      NTFY_BASE_URL: https://ntfy.alexrus1234.ru          # иначе ссылки в уведомлениях врут
      NTFY_CACHE_FILE: /var/lib/ntfy/cache.db
      NTFY_AUTH_FILE: /var/lib/ntfy/auth.db        # без него не работают user add / token add
      NTFY_AUTH_DEFAULT_ACCESS: deny-all
      NTFY_BEHIND_PROXY: "true"                    # IP из X-Forwarded-For (его ставит Caddy)
      NTFY_ENABLE_LOGIN: "true"
    ports:
      - "127.0.0.1:2586:2586"                      # внутри образ слушает 2586, не 80
    volumes:
      - ./data:/var/lib/ntfy
    networks: [lab-vps]

networks:
  lab-vps:
    external: true
```

```sh
cd /opt/ntfy && docker compose up -d
docker compose exec ntfy ntfy user add --role=admin <имя-админа>
docker compose exec ntfy ntfy token add <имя-админа>      # два токена: публикация и телефон
```

## 4. Gatus — детектор молчания

```sh
sudo install -d -m 0755 /opt/gatus/config
```

`/opt/gatus/docker-compose.yml`:

```yaml
services:
  gatus:
    image: git.yadr00.internal/build/gatus:v5.38.0
    container_name: gatus
    restart: unless-stopped
    ports:
      - "127.0.0.1:18080:8080"       # PORT он игнорирует, слушает 8080; снаружи 18080 (8080 на VPS занят)
    volumes:
      - ./config:/config:ro
    networks: [lab-vps]                      # общая сеть с ntfy: адрес http://ntfy:2586

networks:
  lab-vps:
    external: true
```

`/opt/gatus/config/config.yaml` — **обязателен хотя бы один обычный эндпоинт** (иначе контейнер
падает в панику `configuration should contain at least one endpoint or suite`):

```yaml
alerting:
  ntfy:
    url: "https://ntfy.alexrus1234.ru"
    topic: "alerts"
    token: "<токен публикации из ntfy>"
    priority: 5
    default-alert:
      enabled: true
      failure-threshold: 1
      success-threshold: 1
      send-on-resolved: true
endpoints:
  - name: ntfy-health
    group: vps
    url: "http://ntfy:2586/v1/health"          # по имени в общей сети; 127.0.0.1 — loopback контейнера
    interval: 30s
    conditions:
      - "[STATUS] == 200"
external-endpoints:
  - name: brain
    group: lab
    token: "<openssl rand -hex 32>"      # им подписывается пуш с ВМ smotrilnya
    heartbeat:
      interval: 3m                       # это и есть grace: пуш раз в минуту, тревога после трёх пропусков
    alerts:
      - type: ntfy
```

`grace-period` у внешнего эндпоинта **не существует** — в Gatus 5.x окно задаётся только
`heartbeat.interval` (минимум 10s), а неизвестные ключи молча игнорируются. Симптом ошибки:
`heartbeat: no update received within 1m0s` — значит интервал остался минутным, и тревога сработает
на любом пропуске одного такта.

```sh
cd /opt/gatus && docker compose up -d
```

## 5. Caddy

```
ntfy.alexrus1234.ru {
    reverse_proxy 127.0.0.1:2586
}
gatus.alexrus1234.ru {
    reverse_proxy 127.0.0.1:18080
}
```

```sh
sudo nano /etc/caddy/Caddyfile && sudo systemctl reload caddy
```

Caddy сам выставляет `X-Forwarded-For` и `X-Forwarded-Proto` — этого достаточно и ntfy
(`behind-proxy`), и Gatus.

## 5.5 Доставка на телефон: почему «одно пришло, дальше тишина»

Свой сервер ntfy без ключа Firebase не умеет **мгновенную** доставку в мобильное приложение. Это
не поломка сборки, а поведение upstream (docs/config.md, «iOS instant notifications»,
`firebase-key-file`):

- **Android.** Приложение держит WebSocket; как только система усыпляет приложение (doze, экономия
  батареи), пушей нет — первое сообщение приходит, пока приложение активно, дальше тишина.
  Мгновенная доставка требует `firebase-key-file` **и собственного `.apk`**, собранного с этим
  проектом Firebase: стоковое приложение из магазина ходит в Firebase-проект ntfy.sh.
  Альтернатива без Firebase — UnifiedPush: нужен distributor на телефоне и анонимная запись в
  топики `up*` (`ntfy access '*' 'up*' write-only`).
- **iOS.** Фоновая доставка без центрального сервера невозможна: сервер должен пересылать
  `poll_request` в ntfy.sh — `upstream-base-url: "https://ntfy.sh"` в `server.yml`.
- **Веб-интерфейс в браузере — не канал.** Он требует разрешения на уведомления и живёт только при
  открытой вкладке; «Notifications are disabled» на странице топика — про браузер, а не про сервер.

Минимум на своём сервере: приложение вне оптимизации батареи (Android), проверка доставки при
открытом приложении. Для настоящих алертов («дом молчит») — Firebase или UnifiedPush на Android и
upstream на ntfy.sh для iOS; иначе пуш придёт с задержкой до следующего пробуждения приложения.

## 6. Приёмка

| Что | Как | Ожидаемо |
| :--- | :--- | :--- |
| ntfy жив | `curl -s 127.0.0.1:2586/v1/health` | `{"healthy":true,"role":"active"}` |
| авторизация включена | публикация без токена / с токеном | `403` / `200` |
| телефон видит топик | `ntfy subscribe` в приложении + публикация с токеном | уведомление на телефоне |
| Gatus жив | `curl -s 127.0.0.1:18080/health` | `200` |
| Gatus видит ntfy изнутри | `cd /opt/gatus && docker compose exec gatus wget -qO- http://ntfy:2586/v1/health` | `{"healthy":true,"role":"active"}` (таймаут → нет общей сети, см. §7) |
| пуш принят | `curl -X POST -H "Authorization: Bearer <token>" '127.0.0.1:18080/api/v1/endpoints/lab_brain/external?success=true'` | `200` (неверный токен → `401`, GET → `405`) |
| молчание ловится | остановить heartbeat на ВМ и подождать 3 мин | push в телефон; после возобновления — «resolved» |
| внешний вход | `curl -s https://ntfy.alexrus1234.ru/v1/health` | `200` через Caddy |

## 7. Грабли (все проверены на собранных образах)

- **Владелец каталога.** Оба образа работают от `uid/gid 10001` (`nonroot`). Rootful Docker не
  меняет владельца bind-mount'а: без `install -d -o 10001` ntfy не создаст `auth.db` и молча
  останется без авторизации. Для Gatus при `storage: memory` том не нужен вовсе.
- **Порты внутри образов не те, что «по привычке».** ntfy слушает **2586** (не 80), Gatus — **8080**
  и переменную `PORT` игнорирует. Маппинг `2586:80` (как в старых примерах ntfy) даст мёртвый сервис.
- **8080 на VPS занят** — публикация падает с `failed to bind host port 127.0.0.1:8080/tcp: address
  already in use`. Наружу отдаём **18080** (`127.0.0.1:18080:8080`), внутри контейнера Gatus
  по-прежнему слушает 8080; Caddy проксирует на 18080. Перед запуском: `ss -ltn | grep 18080`.
- **`127.0.0.1` в конфиге Gatus — это loopback контейнера, а не хоста.** Проверка здоровья ntfy по
  `http://127.0.0.1:2586/v1/health` из контейнера красная всегда. `extra_hosts: host-gateway`
  **не помогает**: он даёт адрес docker-моста (`172.17.0.1`), а ntfy опубликован только на
  `127.0.0.1:2586`, куда мост не попадает — получается не `refused`, а таймаут
  (`context deadline exceeded`). Лечение — общая сеть: `docker network create lab-vps`, обоим
  сервисам `networks: [lab-vps]`, эндпоинт `http://ntfy:2586/v1/health`. Локальные прогоны с
  `--network=host` эту мину скрывают — на VPS так не запустить: 8080 занят.
- **Gatus без обычного эндпоинта не стартует** — паника на валидации конфига. Один эндпоинт
  (`ntfy-health`) закрывает и это требование, и даёт самоконтроль VPS-стороны.
- **Heartbeat — только `POST`.** `GET` на эндпоинт отдаёт `405`, неверный токен — `401`.
- **`:Z`/`:z` не нужны.** На Debian нет SELinux; опции из podman-примеров здесь лишние.
- **Реестр анонимный.** Pull без логина; это удобно, но означает, что образы читает любой, кто
  дотянулся до `172.20.5.3` — вход в лабу держится на Tailscale, не на реестре.

## 8. Что осталось за кадром (решения владельца)

- **Кто сторожит сторожа.** Если умрёт сам Gatus, пуш с ВМ будет уходить в никуда. Лечение живёт на
  стороне ВМ: `heartbeat.sh` (`servers/yadr01/smotrilnya/app-configs/node/heartbeat/`) при ответе
  Gatus не 200/204 публикует тревогу **напрямую в ntfy** мимо Gatus, а если и ntfy не принял —
  пишет `exit 1` и строку «молчит и сторож, и канал». Юнит — user-юнит `app-runner`, root не нужен.
  Если умрёт **весь VPS**, не поможет ничего из этой пары: нужен третий домен (хостинговый ntfy.sh,
  чужой сервер или проверка с телефона).
- **Ежедневное «жив».** Раз в сутки VPS может сам писать в ntfy «сторож на посту» — тогда смерть
  сторожа видна по отсутствию сообщения, а не по тревоге. Пока не включено.
- **Хранение в Gatus.** Сейчас `memory` — после перезапуска Gatus пропуск не вспомнит. Если нужно,
  чтобы помнил (`storage: sqlite` + том `/data` от uid 10001), это отдельная правка: проверить на
  репетиции, что после `docker restart` он сразу ругается на пропущенный heartbeat.
- **Сроки хранения в ntfy** (cache) и ограничения по размеру вложений не настраивались.

## 9. Журнал прогона на живом VPS (29.11.2026)

- **Корень Step-CA.** Первый заход дал 48 байт: `400 Client sent an HTTP request to an HTTPS
  server` — URL был без схемы, curl пошёл по http. После `--proto-default https` — 619 байт,
  отпечаток `99:2F:46:90:…:45:BF`, `update-ca-certificates` → `1 added`; `Verify return code: 0 (ok)`.
- **Образы.** `docker pull` обоих — анонимно, без `login`. Digest Gatus
  `sha256:e5ec4b530e7d37cbca621f2bea129518a33f5bf2d1040b909d8e6e59b7802318` совпал с тем, что
  тестировался локально до отправки на VPS.
- **Порт.** `127.0.0.1:8080` занят на хосте → публикация `failed to bind host port … address already
  in use`. Gatus переехал на `127.0.0.1:18080` (внутри контейнера по-прежнему 8080), `/health` → 200.
- **Сеть.** `extra_hosts: host.docker.internal` проверку здоровья ntfy не спас: таймаут, потому что
  ntfy опубликован только на `127.0.0.1:2586`. После `docker network create lab-vps` и
  `networks: [lab-vps]` у обоих сервисов: `status 200, hostname ntfy, success true`.
