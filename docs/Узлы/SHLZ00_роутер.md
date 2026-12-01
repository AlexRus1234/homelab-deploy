# SHLZ00 — Роутер (Sovereign Edge Gateway)

> **Узел:** `SHLZ00`
> **Роль:** Центральный маршрутизатор, шлюз в интернет, DNS-сервер, CA (центр сертификации), IPS/IDS, QoS-шейпер.
> **ОС:** Arch Linux
> **Сеть:** LAN `172.20.0.1/16`, IoT `172.22.0.1/16`, Rescue `192.168.99.1/24`
> **WAN:** DHCP от провайдера (MAC клонирован со старого роутера)

---

## 1. Аппаратная часть

| Компонент | Значение |
| :--- | :--- |
| **Платформа** | GenMachine (серебристо-белый кубический мини-ПК) |
| **CPU** | AMD Ryzen 3 5425U (сверхпроизводительное решение для роутера) |
| **RAM** | 8 ГБ (распаяна на плате, нерасширяемо — с запасом для роутера) |
| **Сеть** | **4× порта 2.5 Gbps** RJ-45 + 2× USB-C, 2× USB-A, HDMI |
| **Накопитель** | M.2 SSD (легкий доступ) |
| **Охлаждение** | Активное (вентилятор); термопаста заменена с китайской «пластилиновой» на нормальную |
| **Потребление** | 6–7 Вт в простое |

**Температурный режим:** ~40–42°C в простое, до 84°C под 15-минутной нагрузкой (стабильно).

> ⚠️ **Нюанс железа:** мини-ПК нагревается сильнее в **выключенном** состоянии, чем во включенном (вероятно греется SSD). Не оставлять выключенным в розетке надолго.

---

## 2. Топология интерфейсов

| Порт | Интерфейс | Роль | IP / Подсеть |
| :--- | :--- | :--- | :--- |
| **1 (Левый)** | `enp6s0` | **WAN** (Интернет) | DHCP от провайдера, MAC `AA:BB:CC:DD:EE:FF` (клон старого роутера) |
| **2** | `enp5s0` | **LAN** (Основная сеть) | `172.20.0.1/16` |
| **3** | `enp3s0` | **IoT** (Сеть вещей) | `172.22.0.1/16` |
| **4 (Правый)** | `enp1s0` | **RESCUE** (Аварийный) | `192.168.99.1/24` |

**DHCP:** LAN `172.20.255.10–250/16` (12ч), IoT `172.22.0.10–250/16` (12ч), Rescue `192.168.99.10–20/24` (1ч).

> Все IP поднимаются через `ConfigureWithoutCarrier=yes` — адреса висят на интерфейсах даже без подключённого кабеля.

---

## 3. Ключевые пути и конфиги

| Файл | Назначение |
| :--- | :--- |
| `/etc/systemd/network/20-wan.network` | Конфиг WAN (DHCP + masquerade, клон MAC) |
| `/etc/systemd/network/30-lan.network` | Конфиг LAN |
| `/etc/systemd/network/40-iot.network` | Конфиг IoT |
| `/etc/systemd/network/10-rescue.network` | Конфиг Rescue |
| `/etc/sysctl.d/99-router.conf` | `net.ipv4.ip_forward = 1` |
| `/etc/nftables.conf` | Фаервол + NAT (masquerade только на WAN) |
| `/etc/dnsmasq.conf` | DHCP + backend DNS (порт 5353) |
| `/etc/dnsmasq.d/*.conf` | Динамические DNS-записи (добавляются скриптом автоматизации) |
| `/etc/unbound/unbound.conf` | Рекурсивный резолвер (порт 5335) |
| `/var/lib/adguardhome/AdGuardHome.yaml` | AdGuard Home (блокировка рекламы) |
| `/etc/step-ca/` | Центр сертификации (CA), ключи и конфиги |
| `/etc/step-ca/password.txt` | Пароль CA (`chmod 600`) |
| `/etc/step-ca/certs/root_ca.crt` | Корневой сертификат (распространяется на все клиенты) |
| `/opt/smart-shaper.py` | Скрипт авто-шейпинга (CAKE) |
| `/etc/vector-loc/vector.yaml` | Забор IDS-логов Suricata из RAM-диска → VictoriaLogs |
| `/etc/crowdsec/` | IPS CrowdSec |

---

## 4. Сетевые службы

### А. Firewall + NAT (nftables)
- `flush ruleset` → таблица `nat` (masquerade только на `enp6s0`) + таблица `filter` (input: drop, established/lo/icmp разрешены; доступ к роутеру только из LAN/IoT/Rescue, **не из WAN**)

### Б. DNS «Сэндвич» (гибридный резолвер)
Цепочка: **Клиент → AdGuard (53) → dnsmasq (5353) → Unbound (5335) → Интернет**

| Сервис | Роль | Порт | Веб-интерфейс |
| :--- | :--- | :--- | :--- |
| **AdGuard Home** | Блокировка рекламы, UI, frontend | 53 | `http://172.20.0.1:3000` |
| **dnsmasq** | DHCP-сервер, локальные домены `.internal` | 5353 | — |
| **Unbound** | Рекурсивный резолвер (вместо 8.8.8.8) | 5335 | — |

### В. QoS — умный шейпинг (борьба с Bufferbloat)
- **Метод:** `tc-cake` + Python-скрипт Autorate (`/opt/smart-shaper.py`)
- **Логика:** пингует шлюз провайдера. При пинге > 50 мс снижает скорость на 10%, при норме повышает на 2% (раз в 10с). Лимиты: `MAX_SPEED=900 Мбит`, `MIN_SPEED=50 Мбит`
- **Служба:** `smart-shaper.service` → `journalctl -u smart-shaper -f`
- **irqbalance** — распределение прерываний по ядрам CPU

### Г. Центр сертификации (Step-CA) — PKI
- **ПО:** `step-ca` + `step-cli`, работает от системного пользователя `step`
- **Адрес CA:** `https://172.20.0.1:9000`
- **ACME-эндпоинт:** `https://172.20.0.1:9000/acme/acme/directory` (используется Caddy для авто-выпуска сертификатов зоны `.internal`)
- **Провижинер ACME:** `acme` (добавлен отдельно)
- **Корневой сертификат:** раздаётся по сети `https://172.20.0.1:9000/roots.pem` и устанавливается на все устройства (Windows/Android/Linux) для «зелёного замочка»
- **Проверка здоровья:** `curl -k https://172.20.0.1:9000/health` → `{"status":"ok"}`

### Д. Управление DNS и статикой LAN — Intermasq
- **Что:** модульный менеджер `dnsmasq` (Go + Vue 3, один бинарник ~10 МБ); статические привязки MAC→IP, DHCP-аренды, мониторинг по ARP, импорт, откат `.bak`, pre-flight `dnsmasq --test`, ZIP-бэкап
- **Запуск:** от непривилегированного пользователя `intermasq`; повышение прав только через `/etc/sudoers.d/intermasq` (`systemctl is-active/restart dnsmasq`)
- **Данные:** `/etc/intermasq/` и `/etc/dnsmasq.d/` — таблица dnsmasq является источником правды по статике LAN
- **Обновление:** workflow `yadr00-deploy-intermasq.yml` (по кнопке, версия из реестра Forgejo)
- **Гайд:** [13 — Intermasq](../Настройка/13_Intermasq_менеджер_DNS.md); исходники — отдельный репозиторий `Intermasq` (два уровня выше и на уровень в глубину от этого репо)

---

## 5. Безопасность (IDS/IPS)

| Компонент | Роль |
| :--- | :--- |
| **RAM-диск для логов** | `tmpfs /var/log/ids-ram tmpfs defaults,size=512M` — SSD не изнашивается |
| ~~**Zeek (Docker)**~~ | **снят 30.11.2026**: жил 9 дней, но `/var/log/ids-ram/zeek` оставался пустым — телеметрия шла внутрь тома контейнера; второй сенсор дублировал Suricata и в мониторинге не использовался |
| **Suricata (Docker)** | Обнаружение вторжений (IDS), путь `~/uCPE/suricata/` |
| **CrowdSec (native)** | Активный бан (IPS): читает логи Suricata → банит в nftables. Баунсер `crowdsec-firewall-bouncer` (nftables mode). Конфиг: `/etc/crowdsec/` |

---

## 6. Внутренний контроль (Ops)

| Сервис | Назначение / Команда |
| :--- | :--- |
| **arpwatch** | Слежка за сменой MAC (защита от спуфинга, только управляемый свитч). `journalctl -u arpwatch@enp5s0` |
| **lldpd** | Топология сети (какой порт свитча). `lldpcli show neighbors` |
| **node_exporter-loc** | Метрики узла, `127.0.0.1:9100` (в LAN не выставляется), забирает `vmagent-loc` → `172.20.50.100:8428` |
| **blackbox_exporter-loc** | ICMP-пробы наружу, `127.0.0.1:9115`, юнит с `CAP_NET_RAW` |
| **vmagent-loc** | Агент метрик узла, `127.0.0.1:8429`, remote write на склад |
| **iperf3** | Сервер замера скорости, порт `5201` |
| **vector-loc** | Забирает IDS-логи Suricata из RAM-диска и отправляет в VictoriaLogs (`172.20.50.101:9428`), sink `blackhole` убран. Конфиг `/etc/vector-loc/vector.yaml`. `journalctl -u vector-loc -f` |
| **Etckeeper** | Все конфиги `/etc` под Git — откат `sudo etckeeper vcs checkout /etc/filename`, история `sudo etckeeper vcs log` |
| **Chrony** | Синхронизация времени |

---

## 7. Быстрые команды диагностики

| Задача | Команда |
| :--- | :--- |
| Общая нагрузка | `btop` |
| Работает ли шейпер? | `journalctl -u smart-shaper -f` |
| Текут ли данные? | `journalctl -u vector-loc -f` |
| Занятость RAM-диска | `df -h /var/log/ids-ram` |
| Кто забанен? | `sudo nft list ruleset \| grep crowdsec` |
| Соседи по кабелю | `lldpcli show neighbors` |
| Статус Docker (Zeek/Suricata) | `sudo docker ps` |
| Все интерфейсы с IP | `ip a` |
| Статус интерфейсов | `networkctl status` |

---

## Связанные документы
- [SKLD00 — NAS](SKLD00_NAS.md) — сетевое хранилище и базы данных
- [Архитектура и сетевая топология](../Инфраструктура/01_архитектура_и_сеть.md) — общая схема адресов и именования
- [04 — Роутер: базовая сеть](../Настройка/04_роутер_базовая_сеть.md)
- [05 — Роутер: NGFW (DNS, QoS, IPS)](../Настройка/05_роутер_NGFW_DNS_QoS_IPS.md)
- [06 — PKI: Step-CA](../Настройка/06_PKI_Step-CA.md)
- [07 — Автоматизация DNS и Reverse Proxy](../Настройка/07_автоматизация_DNS_и_прокси.md)

---

## 8. Мониторинг узла (серия 15, п. 4.6)

Конфиги — в репозитории `servers/shlz00/`, на узел попадают прогоном `apply.sh` (агента контура
на роутере нет: ТЗ 4.6 описывает узел как «вручную»), история `/etc` — в etckeeper.

| Что | Куда | Файл конфига |
| :--- | :--- | :--- |
| `node_exporter-loc` | `127.0.0.1:9100` | `/etc/conf.d/node_exporter-loc` |
| `blackbox_exporter-loc` (модуль `icmp`) | `127.0.0.1:9115` | `/etc/blackbox_exporter-loc/blackbox.yml` |
| `vmagent-loc` | `127.0.0.1:8429` → `172.20.50.100:8428` | `/etc/conf.d/vmagent-loc`, `/etc/vmagent-loc/scrape.yaml` |
| `vector-loc` | → `172.20.50.101:9428/insert/elasticsearch/` | `/etc/vector-loc/vector.yaml` |
| `eve-cleanup.timer` | удаляет `eve-*.json` старше 3 ч | `/etc/systemd/system/eve-cleanup.{service,timer}` |

Ротация `eve.json` — в конфиге самого Suricata (почасовые файлы `eve-%Y%m%d-%H.json`, `stats`
выключен): без неё одиночный файл за 9 дней занимал 462 МБ из 512 МБ RAM-диска.

Метрики узла: `up{host="SHLZ00"}`, `probe_success{job="probe-icmp"}`; логи: `host:SHLZ00` в UI
VictoriaLogs. Ожидаемых алертов на роутер нет — только сбор, как в ТЗ.
