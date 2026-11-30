# Конфиги хоста obshaga: агенты наблюдаемости

Раскладка — те же четыре пакета, что на smotrilnya и на узле skld00, только без ZFS/SMART
(это ВМ: ни пула, ни дисков со SMART).

| Файл в репозитории | Куда на ВМ | Права |
| :--- | :--- | :--- |
| `node_exporter.conf` | `/etc/conf.d/node_exporter-loc` | 0644 root |
| `podman-exporter-args` | `~app-runner/.config/prometheus-podman-exporter-loc/args` | от `app-runner`; **пока не применяется** — пакета в репозитории нет |
| `vmagent.conf` | `/etc/conf.d/vmagent-loc` | 0644 root |
| `scrape.yml` | `/etc/vmagent-loc/scrape.yaml` | 0644 root |
| `vector.yaml` | `/etc/vector-loc/vector.yaml` | 0644 root |

Куда пушит: метрики — `http://172.20.50.100:8428/api/v1/write`, логи — `http://172.20.50.101:9428/insert/elasticsearch/` (по LAN (линка на p2p у неё нет)).
Метки: `{instance: "obshaga", host: "obshaga"}`.

## Установка (root, пакеты из своего репозитория)

```sh
pacman -S node_exporter-loc prometheus-podman-exporter-loc vector-loc vmagent-loc
```

## Раскладка конфигов

```sh
# системные — от root
install -D -m 0644 node_exporter.conf /etc/conf.d/node_exporter-loc
install -D -m 0644 vmagent.conf       /etc/conf.d/vmagent-loc
install -D -m 0644 scrape.yml         /etc/vmagent-loc/scrape.yaml
install -D -m 0644 vector.yaml        /etc/vector-loc/vector.yaml

# экспортёр контейнеров — от app-runner (user-юнит видит rootless-подман)
install -D -m 0644 podman-exporter-args ~/.config/prometheus-podman-exporter-loc/args
```

```sh
systemctl enable --now node_exporter-loc vector-loc vmagent-loc
systemctl --user enable --now prometheus-podman-exporter-loc     # от app-runner
```

## Приёмка

```sh
ping -c1 -W2 172.20.50.100                                   # путь до склада есть
ss -ltn | grep -E ':(9100|8429)'                          # только 127.0.0.1
systemctl is-active node_exporter-loc vector-loc vmagent-loc
curl -s 127.0.0.1:8429/targets | head -c 300              # оба таргета up
curl -s 127.0.0.1:8429/api/v1/targets 2>/dev/null | head -c 200
```

На складе (с любой машины лабы):

```sh
curl -s "http://172.20.50.100:8428/api/v1/query?query=up%7Bhost%3D%22obshaga%22%7D" | head -c 300
curl -s "http://172.20.50.100:8428/api/v1/query?query=node_uname_info%7Bhost%3D%22obshaga%22%7D" | head -c 300
```

Логи: в Grafana на источнике VictoriaLogs запрос `host:="obshaga"` должен отдать строки журнала
этой ВМ. Если пусто — смотреть `journalctl -u vector-loc -n 20`.

## Чего здесь нет и почему

- **SMART и ZFS** — у ВМ нет ни дисков со SMART, ни пула; джобы были бы вечно красными.
- **textfile-коллектор** — его каталог наполняют скрипты контура, а на этой ВМ таких нет.
- **`0.0.0.0` у экспортёров** — запрещено: источники метрик не выставляются в сеть, их
  забирает агент на том же узле.
- **Джоба podman** — не включена: пакета `prometheus-podman-exporter-loc` в репозитории нет
  (в Arch только AUR). Включится вместе с пакетом, иначе `TargetDown` будет врать в Matrix.
