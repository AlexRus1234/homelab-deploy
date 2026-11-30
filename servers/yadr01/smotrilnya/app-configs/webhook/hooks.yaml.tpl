# Шаблон hooks.yaml для adnanh/webhook (пакет webhook-loc) на этой ВМ.
#
# Секретов в репозитории нет: два плейсхолдера подставляет sync-state.sh (шаг 3b) из файла
# ~/.config/webhook-loc/secrets.env (0600, gitignored):
#   SYNC_SECRET — секрет хука деплоя, тот же, что в Forgejo (HMAC X-Gitea-Signature)
#   VM_SECRET   — секрет хука статуса контейнеров, тот же, что в Intermasq для этой ВМ (X-VM-Secret)
#
# Ставится как ~/.config/webhook-loc/hooks.yaml, режим 0600, владелец app-runner.
# Правки только здесь: файл на узле перезаписывается при каждом пуше.

# Хук деплоя: Forgejo POST → sync-state.sh. Ответ содержит stdout скрипта, по нему видно,
# что именно применилось (контур пишет его в журнал Forgejo).
- id: sync-smotrilnya
  execute-command: /bin/bash
  command-working-directory: /opt/appdata/git-repo
  pass-arguments-to-command:
    - source: string
      name: /opt/appdata/git-repo/servers/yadr01/smotrilnya/sync-state.sh
  capture-command-output: true
  include-command-output-in-response: true
  trigger-rule:
    match:
      type: payload-hmac-sha256
      secret: "__SYNC_SECRET__"
      parameter:
        source: header
        name: X-Gitea-Signature

# Хук статуса контейнеров для Intermasq (плагин Pomen): POST с пустым JSON-телом,
# ответ — сырой `podman ps --format json`, который Pomen нормализует в список сервисов.
# Исполняется от app-runner (user-юнит webhook-loc) — иначе rootless-контейнеры не видны.
#
# Без этого хука Intermasq на этой ВМ показывает «Hook not found» и пустой список.
- id: podman
  execute-command: /usr/bin/podman
  command-working-directory: /home/app-runner
  pass-arguments-to-command:
    - source: string
      name: ps
    - source: string
      name: --format
    - source: string
      name: json
  capture-command-output: true
  include-command-output-in-response: true
  trigger-rule:
    match:
      type: value
      value: "__VM_SECRET__"
      parameter:
        source: header
        name: X-VM-Secret
