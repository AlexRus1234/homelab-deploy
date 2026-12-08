# 12 — VPN: Headscale + Caddy + VPS

> Доступ в домашнюю сеть из любой точки мира через свой DERP-релей и Split DNS для `.internal`.
> VPS: Headscale **0.29.8** (Docker, тег запинен; `127.0.0.1:8085`) за Caddy — `labhome.alexrus1234.ru`. Дом: роутер SHLZ00 (Tailscale-клиент, анонс `172.20.0.0/16`). Клиенты Tailscale **1.106.4**: VPS — apt `pkgs.tailscale.com`, SHLZ00 — Arch `extra/tailscale`.
> Версии на 2026-12-08; порядок и процедура обновления — раздел «Обновление» в конце.

## На VPS — `/etc/hosts`
```
127.0.1.1   <hostname>.serv.host <hostname>
```

---

## Этап 1. Сеть и Firewall (VPS)

`/etc/nftables.conf`:
```nft
# В chain input добавить:
tcp dport { 80, 443 } accept     # Caddy
udp dport 3478 accept            # Headscale DERP (STUN)

# Полностью заменить chain forward (для Docker NAT):
chain forward {
    type filter hook forward priority 0; policy drop;
    ct state established,related accept
    iifname "docker0" accept
    oifname "docker0" accept
    iifname "br-*" accept
    oifname "br-*" accept
}
```
```bash
sudo nft -f /etc/nftables.conf
```

---

## Этап 2. Docker (VPS)
```bash
curl -fsSL https://get.docker.com | sh
sudo usermod -aG docker $USER
newgrp docker
sudo systemctl restart docker   # критично: пересоздаёт цепочки iptables поверх nftables
```

---

## Этап 3. Headscale (VPS, порт 8085)

```bash
sudo mkdir -p /opt/headscale/{config,data}
sudo chown -R $USER:$USER /opt/headscale
cd /opt/headscale
wget -O config/config.yaml https://raw.githubusercontent.com/juanfont/headscale/v0.29.8/config-example.yaml   # пример — по тегу установленной версии
```

`config/config.yaml` (ключевое; значения — с работающего VPS):
```yaml
server_url: https://labhome.alexrus1234.ru
listen_addr: 0.0.0.0:8080
metrics_listen_addr: 127.0.0.1:9090
grpc_listen_addr: 127.0.0.1:50443       # gRPC ещё есть в 0.29, удалён в 0.30

# Новое в 0.29: чьи X-Real-IP / X-Forwarded-For / True-Client-IP учитывать. Пусто = заголовки
# игнорируются и все клиенты в логах выглядят как 127.0.0.1. Caddy ходит с loopback, но порт
# 127.0.0.1:8085:8080 публикуется через docker-proxy, и внутри контейнера пир — шлюз docker-сети
# (172.18.0.1), поэтому одного loopback мало: нужен пул docker. Проверка — remote= в строках
# path=/machine/map журнала (должны быть реальные IP клиентов).
trusted_proxies: [127.0.0.1/32, 172.16.0.0/12]

dns:
  magic_dns: true
  base_domain: stunedns.alexrus1234.ru      # должен ОТЛИЧАТЬСЯ от server_url
  override_local_dns: true
  nameservers:
    global: [ 77.88.8.8, 77.88.8.1, 2606:4700:4700::1111, 2606:4700:4700::1001 ]
    split:
      internal: [ 172.20.0.1 ]          # .internal → домашний роутер

derp:
  server:
    enabled: true
    region_id: 999
    region_code: "my-derp"
    region_name: "Headscale Embedded DERP"
    verify_clients: true
    stun_listen_addr: "0.0.0.0:3478"
    private_key_path: /var/lib/headscale/derp_server_private.key
    automatically_add_embedded_derp_region: true
    ipv4: "<ВНЕШНИЙ_IP_VPS>"            # внешний IP VPS
    ipv6: ""                             # НЕ "2001:db8::1" из примера — это TEST-NET-заглушка
  urls:
    - https://controlplane.tailscale.com/derpmap/default   # релеи Tailscale в дополнение к своему
  paths: []
  auto_update_enabled: true
  update_frequency: 3h

database:
  type: sqlite
  sqlite:
    path: /var/lib/headscale/db.sqlite
    write_ahead_log: true
    wal_autocheckpoint: 1000

policy:
  mode: file
  path: ""                               # файла политики нет; randomizeClientPort с 0.29 живёт здесь, а не в конфиге

node:
  ephemeral:
    inactivity_timeout: 30m              # с 0.29 вместо ephemeral_node_inactivity_timeout (старый ключ — только warning)
```

Ключа `randomize_client_port` в `config.yaml` быть не должно: с 0.29 его присутствие (даже `false`) — отказ стартовать. Живой файл на VPS пока носит старый `ephemeral_node_inactivity_timeout` — переименовать при следующем рестарте.

`docker-compose.yml`:
```yaml
services:
  headscale:
    image: headscale/headscale:0.29.8      # пин: latest с выходом 0.30 станет чужим (CLI, gRPC, конфиг)
    container_name: headscale
    volumes:
      - ./config:/etc/headscale
      - ./data:/var/lib/headscale
    ports:
      - "127.0.0.1:8085:8080"
      - "3478:3478/udp"
    dns: [ 77.88.8.8, 77.88.8.1 ]
    command: serve
    restart: unless-stopped
```

Тег запинен умышленно: с `:latest` версия известна только на хосте (`docker exec headscale headscale version`), а очередной `pull` молча притащил бы 0.30.

```bash
docker compose up -d
curl -v http://127.0.0.1:8085/health    # ok
docker exec headscale headscale users create <user>
```

---

## Этап 4. Caddy (VPS)

На VPS стоит **своя сборка Caddy с плагином L4** (`bin-build`, артефакт `Build/generic/caddy/v<ВЕРСИЯ>/caddy` в Forgejo). Пакет `caddy` из репозитория ниже нужен только ради юнита и пользователя: его стоковый бинарник не понимает живой Caddyfile, поэтому пакет держится на `apt-mark hold`, а бинарник ставится поверх — установка и ловушка в разделе «Caddy на VPS: своя сборка с L4».

```bash
sudo apt install -y debian-keyring debian-archive-keyring apt-transport-https
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | sudo gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | sudo tee /etc/apt/sources.list.d/caddy-stable.list
sudo apt update && sudo apt install caddy
```

`/etc/caddy/Caddyfile` (глобальный блок `layer4 { … }` плагина L4 в начале живого файла здесь не приводится):
```caddyfile
labhome.alexrus1234.ru {
    reverse_proxy 127.0.0.1:8085 {
        header_up X-Real-IP {remote}
        header_up X-Forwarded-For {remote}
        header_up X-Forwarded-Proto {scheme}
    }
}

# Публичная страница ссылок — статика, отдаётся самим VPS.
# Файлы страницы лежат в репозитории homelab-deploy (vps/site/link/).
link.alexrus1234.ru {
    root * /srv/homelab-deploy/vps/site/link
    file_server
    encode zstd gzip
}
```

> В Caddyfile `{` и `}` всегда на отдельной строке; однострочные блоки вида `transport http { tls_insecure_skip_verify }` — ошибка парсинга.

Заголовки `X-Real-IP` / `X-Forwarded-For` Headscale учитывает только при заполненном `trusted_proxies` (Этап 3) — иначе в его логах все клиенты будут `127.0.0.1`.

Страница ссылок: Caddy раздаёт каталог `/srv/homelab-deploy/vps/site/link` (список ссылок правится в `links.json`, установка — см. README этого каталога). Путей `/admin*` и `/install*` больше не существует — файлового сервера админка не имеет.
DNS: A-запись `link.alexrus1234.ru` → внешний IP VPS (как у остальных поддоменов `alexrus1234.ru`).
```bash
sudo systemctl reload caddy
```

---

## Этап 5. Домашний роутер (Arch Linux)
```bash
echo 'net.ipv4.ip_forward = 1' | sudo tee /etc/sysctl.d/99-tailscale.conf
sudo sysctl -p /etc/sysctl.d/99-tailscale.conf

sudo pacman -S tailscale                # Arch extra; после обновления пакета — restart tailscaled («Обновление»)
sudo systemctl enable --now tailscaled

sudo tailscale up \
  --login-server https://labhome.alexrus1234.ru \
  --advertise-routes=172.20.0.0/16 \
  --accept-routes \
  --accept-dns=false
```

Регистрация (на VPS):
```bash
docker exec headscale headscale nodes register --user <user> --key mkey:КЛЮЧ_РОУТЕРА
```

---

## Этап 6. Связывание сетей (на VPS)
```bash
# Одобрить маршрут роутера
docker exec headscale headscale nodes list
docker exec headscale headscale nodes approve-routes -i ID_РОУТЕРА -r 172.20.0.0/16

# Подключить сам VPS к VPN (install.sh подключает apt-репозиторий pkgs.tailscale.com)
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up --login-server https://labhome.alexrus1234.ru --accept-routes --accept-dns=false

# Split DNS на Debian (VPS)
sudo apt install systemd-resolved -y
sudo systemctl enable --now systemd-resolved
sudo ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
sudo resolvectl dns tailscale0 172.20.0.1
sudo resolvectl domain tailscale0 internal
sudo resolvectl flush-caches

resolvectl query git.yadr00.internal   # проверка
```

---

## Этап 7. Клиенты (Android/PC)
1. В приложении Tailscale: Change Server → `https://labhome.alexrus1234.ru` → Log in.
2. Скопировать ключ из браузера.
3. На VPS: `docker exec headscale headscale nodes register --user <user> --key mkey:КЛЮЧ_КЛИЕНТА`.
4. Версия клиента: минимум 1.80 (Headscale 0.29.x), по безопасности — не ниже 1.104.4; клиенты 1.106+ требуют сервер 0.29.8 (CHANGELOG 0.29.8, «peers carry their own capability version»).

> `nodes register` в 0.29 помечен deprecated (замена — `headscale auth register --auth-id <id> --user <user>`); в 0.30 CLI перепроектирован без периода совместимости — перед регистрацией новых узлов свериться с `headscale nodes --help`.

---

## Caddy на VPS: своя сборка с L4

Caddy на VPS — **не пакет из cloudsmith**, а своя сборка с плагином **L4** (`caddy-l4`): пайплайн `bin-build/.forgejo/workflows/build-caddy-local.yml`, артефакт в Forgejo `Build/generic/caddy/v<ВЕРСИЯ>/caddy` (пакет публичный — качается из LAN без токена). Пакет `caddy` нужен только ради юнита и пользователя: его стоковый бинарник не понимает живой Caddyfile и падает на старте — `adapting config using caddyfile: /etc/caddy/Caddyfile:3: unrecognized global option: layer4`.

Поэтому пакет держится на **`apt-mark hold caddy`**, а бинарник ставится поверх `/usr/bin/caddy`. Установка и обновление бинарника:

```bash
# на LAN-машине
curl -OJ http://172.20.5.2:3000/api/packages/Build/generic/caddy/v<ВЕРСИЯ>/caddy && chmod +x caddy
./caddy version && ./caddy list-modules | grep -c layer4      # > 0
scp -P <SSH-порт> caddy alexrus1234@<ВНЕШНИЙ_IP_VPS>:~/caddy

# на VPS
sudo apt-mark hold caddy
sudo install -o root -g root -m 0755 ~/caddy /usr/bin/caddy
caddy list-modules | grep -c layer4                           # 0 = чужой бинарник
sudo caddy validate --config /etc/caddy/Caddyfile
sudo systemctl restart caddy && systemctl is-active caddy
curl -s http://127.0.0.1/; echo                                # ACME Listener
```

Что бывает без hold: `apt upgrade` обновляет пакет → стоковый бинарник → `caddy.service` в `failed` → лежат все `*.alexrus1234.ru` и `labhome` (координатор Tailscale). Дальше цепочка: Tailscale-клиент VPS после своего рестарта или ребута хоста логинится через `labhome` → `fetch control key … connection refused` → `NoState` (в `tailscale status` — «You are logged out»), туннель с VPS мёртв, LAN с VPS недоступен целиком, включая Forgejo. **Чинить только со стороны LAN по публичному SSH (scp), не через туннель.** После подъёма Caddy клиент и роутер логинятся сами, ручной `tailscale up` не нужен.

После любого `apt upgrade` на VPS: `systemctl is-active caddy` и `caddy list-modules | grep -c layer4`.

---

## Обновление

Правила (CHANGELOG Headscale; проверять для каждого пересекаемого диапазона):

| Правило | Откуда |
| :--- | :--- |
| Один минор за шаг, даунгрейд минора заблокирован, миграции БД необратимы; 0.28 не открывает БД старше 0.25 | 0.29.0 (#3083), 0.28.0 |
| Минимальная версия клиента: 0.27 → 1.64, 0.28 → 1.74, 0.29.x → 1.80, 0.30 → 1.86 | шапка каждого релиза |
| Клиенты 1.106+ требуют сервер 0.29.8 (per-peer capability version) → сервер первым, клиенты после | 0.29.8 |
| Security-релиз 0.29.7: фиксы SSH-forwarding/Serve выполняются в `tailscaled`, на сервере не применяются → клиенты ≥ 1.104.4 | 0.29.7 |
| Дельту конфига брать не по памяти: `diff` примеров `config-example.yaml` двух тегов (без комментариев) + `grep -n 'depr.fatal' hscontrol/types/config.go` целевого тега | — |
| Caddy на VPS — своя сборка с L4: после любого `apt upgrade` — `systemctl is-active caddy` и `caddy list-modules \| grep -c layer4` (0 = пакет перезаписал бинарник); пакет на `apt-mark hold` | «Caddy на VPS: своя сборка с L4» |

Что изменилось при переходе 0.28.0 → 0.29.8 на этом VPS: удалён `randomize_client_port` (в 0.29 его присутствие — отказ стартовать), добавлен `trusted_proxies` (иначе все клиенты в логах `127.0.0.1`), `derp.server.ipv6` очищен от заглушки `2001:db8::1`, тег образа запинован. Случайные суффиксы MagicDNS-имён узлов (`…-yusnf6yy`) с 0.29 заменяются числовыми — IP не меняются.

### VPS — Headscale

```bash
cd /opt/headscale
docker pull headscale/headscale:0.29.8                                   # заранее, без простоя; digest сверить с Docker Hub
docker compose stop headscale
ls -la data/                                   # после остановки db.sqlite-wal исчезает — копия консистентна
TS=$(date +%Y%m%d%H%M%S)
sudo cp -aR /opt/headscale /opt/headscale.backup-$TS                        # данные root-owned
sudo tar -C /opt -czf ~/headscale-backup-$TS.tgz headscale.backup-$TS && sudo chown $USER: ~/headscale-backup-$TS.tgz   # забрать домой; внутри ключи noise/derp
# правки: тег в docker-compose.yml + config.yaml (Этап 3)
docker run --rm -v /opt/headscale/config:/etc/headscale:ro headscale/headscale:0.29.8 configtest   # проверка конфига новой версией, БД не трогает
docker compose up -d
sleep 30; curl -s http://127.0.0.1:8085/health; echo                        # {"status":"pass"}; сразу после старта пусто — это момент старта, не сбой
docker exec headscale headscale version
docker exec headscale headscale nodes list                                  # узлы online (сразу после старта все offline — подождать)
docker exec headscale headscale nodes list-routes                           # shlz00: Approved = Available = Serving 172.20.0.0/16
docker logs headscale 2>&1 | grep -vE ' (DBG|TRC) '                         # без ERR/FTL
```

`configtest` обязателен: с `restart: unless-stopped` контейнер с ошибкой конфига уходит в цикл перезапусков.

Откат (даунгрейд минора заблокирован — только восстановление):

```bash
cd /opt/headscale && docker compose down
sudo mv /opt/headscale /opt/headscale.failed-$(date +%Y%m%d%H%M%S)
sudo cp -aR /opt/headscale.backup-$TS /opt/headscale                     # compose там ещё :latest, локальный latest = прежний образ
docker compose up -d && curl -s http://127.0.0.1:8085/health; echo
```

### VPS — Tailscale-клиент

```bash
sudo apt update                                                              # иначе кандидат останется старым
apt-cache policy tailscale | sed -n '1,4p'
sudo apt install --only-upgrade tailscale                                    # apt сам рестартит tailscaled
tailscale version | head -1; systemctl is-active tailscaled
tailscale debug prefs | grep -E '"(ControlURL|RouteAll|CorpDNS)"'            # должно остаться как было
resolvectl query git.yadr00.internal
```

### SHLZ00 — Tailscale-клиент (Arch)

Пакет официальный (`extra`), обновляется только полным `pacman -Syu`. **Arch не перезапускает `tailscaled` при обновлении пакета**: CLI новый, демон держит старый бинарник (`Warning: client version "X" != tailscaled server version "Y"`). Делать из LAN, не через туннель.

```bash
sudo pacman -Syu
sudo systemctl restart tailscaled
tailscale status --json | grep -m1 '"Version"'      # версия демона; tailscale version показывает только CLI
tailscale status | head -4                           # alexrus1234alex1 active; direct <IP_VPS>:41641
tailscale debug prefs | grep -E '"(ControlURL|RouteAll|CorpDNS)"'
```

Prefs лежат в `tailscaled.state`, регистрация и approved-маршрут — на сервере: после рестарта `headscale nodes list-routes` на VPS снова показывает `Serving`. Откатные точки — snapper pre/post-снимки транзакции и коммит etckeeper.

---

## VPS: базовая защита (ручная настройка)

Кратко (идемпотентный скрипт авто-настройки):
- **Пользователь + SSH** (порт рандомный `40000-65000`, `PasswordAuthentication no`, `PermitRootLogin no`, ключи ed25519).
- **Swap 2G**, ядро **BBR** + `rp_filter`, лимит journald `200M`.
- **Endlessh** (tarpit на 22 порт) + **nftables** (drop по умолчанию).
- **CrowdSec** + `crowdsec-firewall-bouncer-nftables` + коллекция `crowdsecurity/endlessh`.
