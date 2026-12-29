#!/usr/bin/env bash
# agents/pi/pid.sh — `pid` launcher: run the pi coding agent against a local
# splash LLM server inside an ephemeral Docker container.
#
# Unlike `pic`, pi speaks OpenAI-completions: its model wiring lives in
# settings.json + models.json, which we WRITE INTO THE pi-agent-state VOLUME
# at runtime (host stays clean) via a tiny alpine helper container reading
# from stdin pipes.
#
# bash 3.2 compatible (macOS): no declare -A, no ${var,,}, no mapfile.

set -euo pipefail

# F2: лончер переживає Ctrl-C/закриття термінала достатньо, щоб поставити
# idle-таймер. docker run сам отримує груповий SIGINT і пересилає його в
# контейнер (агент завершується штатно), а його код виходу зберігається у
# `|| rc=$?`. Трап лише врятує bash від default-смерті ДО spawn_idle_timer —
# інакше відривний сервер лишився б сиротою без таймера.
foreground_signal=0
trap 'foreground_signal=1' INT HUP

# --- Usage --------------------------------------------------------------------
usage() {
  cat <<'EOF'
Використання:
  pid [--model <slug>] [аргументи pi...]
  pid gc
  pid -h | --help

Запускає pi coding agent у ефемерному Docker-контейнері поруч із локальним
сервером splash (OpenAI-completions через models.json). Модель та порт
піднімаються автоматично; після завершення сесії сервер вимикається за
бездіяльністю.

Опції:
  --model <slug>   модель із каталогу (одразу, без меню)
  --model          інтрактивний вибір моделі зі списку каталогу
  gc               очистити всі порожні splash-сервери
  -h, --help       показати це довідкове повідомлення

Без ключа — дефолтна модель. Пріоритет:
  PID_DEFAULT_MODEL > DEFAULT_MODEL з agent-stack.conf (задається в install.sh)
  > qwen4 > перший запис каталогу.

Усі інші аргументи передаються pi без змін.
Змінні середовища:
  PID_DEFAULT_MODEL  модель за замовчуванням (перевизначає agent-stack.conf)
  PID_IMAGE          образ контейнера (за замовчуванням: pi-agent)
  PI_STATE_IMAGE     образ хелпера для запису конфігу у том (за замовчуванням: alpine)
  PID_DOOD           1 — монтувати docker.sock у контейнер pi (УВАГА: повний
                     доступ до Docker-демона = втеча з піску). За замовчуванням
                     вимкнено; pi-плагін safety-gate все одно питає підтвердження
  AGENT_ENV_ALLOW    allowlist KEY-ів з .env (кома: KEY1,KEY2); якщо задано —
                     в контейнер потрапляють ЛИШЕ ці ключі
  AGENT_STACK_HOME   корінь стеку (перевизначає автопошук)
EOF
}

# --- Stack root resolution -----------------------------------------------------
# First candidate containing lib/common.sh wins:
#   1. $AGENT_STACK_HOME, 2. repo dev mode, 3. installed layout.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
stack_root=""
for candidate in \
  "${AGENT_STACK_HOME:-}" \
  "$SCRIPT_DIR/../.." \
  "$HOME/.local/share/claude-agent-stack"; do
  [ -n "$candidate" ] || continue
  if [ -f "$candidate/lib/common.sh" ]; then
    stack_root="$(cd "$candidate" && pwd)"
    break
  fi
done
if [ -z "$stack_root" ]; then
  printf '❌ Не знайдено корінь стеку: ані AGENT_STACK_HOME, ані repo-режим, ані %s не містять lib/common.sh\n' \
    "$HOME/.local/share/claude-agent-stack" >&2
  exit 1
fi

# --- Source libs (each has a double-source guard) ------------------------------
# shellcheck source=../../lib/common.sh
. "$stack_root/lib/common.sh"
# shellcheck source=../../catalog/models.conf
. "$stack_root/catalog/models.conf"
# Runtime sanity check: catalog_validate prints details to stderr and returns
# 1 on corruption; propagate via die so the launcher fails fast.
catalog_validate || die "каталог моделей пошкоджено: див. деталі вище"
# shellcheck source=../../lib/splash.sh
. "$stack_root/lib/splash.sh"
# shellcheck source=../../lib/lifecycle.sh
. "$stack_root/lib/lifecycle.sh"
# shellcheck source=../../lib/launcher.sh
. "$stack_root/lib/launcher.sh"
# shellcheck source=./pi-models.conf
. "$stack_root/agents/pi/pi-models.conf"

PI_IMAGE="${PID_IMAGE:-pi-agent}"
PI_STATE_IMAGE="${PI_STATE_IMAGE:-alpine}"
PI_STATE_VOL="pi-agent-state"

# --- CLI parsing + slug resolution (shared lib/launcher.sh) ----------------------
# agent-stack.conf читається ЯК ДАНІ (sed, не source); priority: --model <slug>
# > PID_DEFAULT_MODEL > DEFAULT_MODEL з agent-stack.conf > qwen4 > перший запис
# каталогу (фолбек — лише для неявних slug). Деталі — в описі launcher_init
# (lib/launcher.sh). flags каталогу споживає splash.sh — тут не потрібні.
launcher_init usage "${PID_DEFAULT_MODEL:-}" "$stack_root" "$@"
slug="$LAUNCHER_SLUG"
model_id="$LAUNCHER_MODEL_ID"
port="$LAUNCHER_PORT"

# --- Pi tuning for this slug -----------------------------------------------------
tuning_ctx="$(pi_tuning_get "$slug" 1)" \
  || die "Для моделі '$slug' немає tuning-запису у agents/pi/pi-models.conf"
tuning_maxtok="$(pi_tuning_get "$slug" 2)"
tuning_reserve="$(pi_tuning_get "$slug" 3)"
tuning_keep="$(pi_tuning_get "$slug" 4)"
model_name="$(pi_tuning_get "$slug" 5)"

# --- Temp files + cleanup ---------------------------------------------------------
# One EXIT trap removes every temp artifact this script may have created
# (secrets, generated JSON). All vars start empty so set -u is safe.
secrets_tmp=""
tmp_settings=""
tmp_models=""
tmp_mcp=""
cleanup_tmp() {
  if [ -n "${secrets_tmp:-}" ]; then rm -f "$secrets_tmp"; fi
  if [ -n "${tmp_settings:-}" ]; then rm -f "$tmp_settings"; fi
  if [ -n "${tmp_models:-}" ]; then rm -f "$tmp_models"; fi
  if [ -n "${tmp_mcp:-}" ]; then rm -f "$tmp_mcp"; fi
  return 0
}
trap cleanup_tmp EXIT

# --- Env/secrets ----------------------------------------------------------------
# .env in CWD (project dir) wins over the stack-root .env. Parsed into a
# temp file passed to docker via --env-file (secret values stay out of ps).
env_src=""
if [ -f "$PWD/.env" ]; then
  env_src="$PWD/.env"
elif [ -f "$stack_root/.env" ]; then
  env_src="$stack_root/.env"
fi

ENV_FLAG=""
if [ -n "$env_src" ]; then
  secrets_tmp="$(mktemp)"
  parse_env_file "$env_src" "$secrets_tmp"
  ENV_FLAG="$(env_file_flag "$secrets_tmp")"
fi
# No ANTHROPIC_* env vars: pi reaches splash via OpenAI-completions from
# the models.json written into the volume below.

# --- Ensure splash is up for this model ------------------------------------------
ensure_splash "$slug"

# --- Race guard: живі сесії ІНШИХ моделей у спільному томі --------------------------
# pi читає settings.json/models.json на старті сесії, а pid ПЕРЕЗАПИСУЄ їх при
# кожному запуску. Якщо в томі pi-agent-state лишаються живі сесії інших моделей —
# їхні подальші запити підуть до НАШОЇ моделі (last-writer-wins). Попереджаємо;
# повна ізоляція (per-session bind-mount конфігів) — задокументоване обмеження.
other_n="$(other_model_sessions "$slug")"
if [ "$other_n" -gt 0 ]; then
  warn "у томі pi-agent-state живі сесії інших моделей ($other_n) — pid перезапише settings.json/models.json/mcp.json під цей запуск; після їх завершення наступні запити цих сесій підуть до вашої моделі (last-writer-wins)"
fi

# --- Write pi config INTO THE VOLUME (host stays clean) --------------------------
# JSON-escape model ids / names: ids contain ':' and '/', so only quotes and
# backslashes can break JSON — escape them defensively anyway.
json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

# Пакети pi: єдине джерело — agents/pi/plugins/packages.txt (один запис на
# рядок, '#' і порожні рядки ігноруються). pid перезаписує settings.json при
# кожному запуску, тож саме тут декларація має жити: pi доінсталює пакети
# у <agentDir>/npm на старті за цим списком. Порожній файл => "packages": [].
packages_json() {
  local pkgs="" p
  if [ -f "$stack_root/agents/pi/plugins/packages.txt" ]; then
    while IFS= read -r p; do
      case "$p" in ''|'#'*) continue ;; esac
      pkgs="${pkgs:+$pkgs, }\"$(json_escape "$p")\""
    done < "$stack_root/agents/pi/plugins/packages.txt"
  fi
  printf '[%s]' "$pkgs"
}

tmp_settings="$(mktemp)"
{
  printf '{\n'
  printf '  "defaultProvider": "splash",\n'
  printf '  "defaultModel": "%s",\n' "$(json_escape "$model_id")"
  printf '  "packages": %s,\n' "$(packages_json)"
  printf '  "compaction": {\n'
  printf '    "enabled": true,\n'
  printf '    "reserveTokens": %s,\n' "$tuning_reserve"
  printf '    "keepRecentTokens": %s\n' "$tuning_keep"
  printf '  }\n'
  printf '}\n'
} > "$tmp_settings"

tmp_models="$(mktemp)"
{
  printf '{\n'
  printf '  "providers": {\n'
  printf '    "splash": {\n'
  printf '      "baseUrl": "http://127.0.0.1:%s/v1",\n' "$port"
  printf '      "api": "openai-completions",\n'
  printf '      "apiKey": "splash",\n'
  printf '      "compat": {\n'
  printf '        "supportsDeveloperRole": false,\n'
  printf '        "supportsReasoningEffort": false\n'
  printf '      },\n'
  printf '      "models": [\n'
  printf '        {\n'
  printf '          "id": "%s",\n' "$(json_escape "$model_id")"
  printf '          "name": "%s",\n' "$(json_escape "$model_name")"
  printf '          "contextWindow": %s,\n' "$tuning_ctx"
  printf '          "maxTokens": %s\n' "$tuning_maxtok"
  printf '        }\n'
  printf '      ]\n'
  printf '    }\n'
  printf '  }\n'
  printf '}\n'
} > "$tmp_models"

# Pipe the files into the volume through a throwaway alpine container.
docker run --rm -i -v "$PI_STATE_VOL":/s "$PI_STATE_IMAGE" \
  sh -c 'mkdir -p /s/agent && cat > /s/agent/settings.json && chown -R 1000:1000 /s/agent' < "$tmp_settings"
docker run --rm -i -v "$PI_STATE_VOL":/s "$PI_STATE_IMAGE" \
  sh -c 'cat > /s/agent/models.json && chown -R 1000:1000 /s/agent' < "$tmp_models"
rm -f "$tmp_settings" "$tmp_models"
tmp_settings=""
tmp_models=""

# --- Context7 MCP: user-level сервер у томі (дзеркало pic.sh) ------------------------
# Рішення keyed/anon приймається при кожному запуску із фактичного стану .env:
# якщо CONTEXT7_API_KEY підхоплено — у конфізі зберігається лише посилання на
# ${CONTEXT7_API_KEY} (pi розв'язує змінну на конекті; секрет не осідає в томі),
# інакше — анонімний конфіг без headers (низькі ліміти). mcp.json перезаписується
# щоразу — як settings.json/models.json (той самий last-writer-wins).
tmp_mcp="$(mktemp)"
if [ -n "$secrets_tmp" ] && grep -Eq '^CONTEXT7_API_KEY=.+' "$secrets_tmp"; then
  context7_mcp_config_json keyed > "$tmp_mcp"
  info "Context7 MCP увімкнено (автентифіковано через CONTEXT7_API_KEY)"
else
  context7_mcp_config_json anon > "$tmp_mcp"
  info "Context7 MCP увімкнено (анонімно; додайте CONTEXT7_API_KEY у .env для вищих лімітів)"
fi
docker run --rm -i -v "$PI_STATE_VOL":/s "$PI_STATE_IMAGE" \
  sh -c 'cat > /s/agent/mcp.json && chown 1000:1000 /s/agent/mcp.json' < "$tmp_mcp"
rm -f "$tmp_mcp"
tmp_mcp=""

# --- DooD (docker.sock) — OPT-IN через PID_DOOD=1 -----------------------------------
# Дефолт ВИМКНЕНО: сокет = повний доступ до Docker-демона (root на хості) =
# втеча з піску; safety-модель стеку тримається на підтвердженнях, які сокет
# обходить. Увімкнуйте свідомо, коли pi справді потрібен Docker-in-Pi.
DOCKER_EXTRA=()
if [ "${PID_DOOD:-0}" = "1" ]; then
  DOCKER_SOCK="/var/run/docker.sock"
  if [ -S "$DOCKER_SOCK" ]; then
    warn "PID_DOOD=1: docker.sock монтується у контейнер pi — повний доступ до Docker-демона (втеча з піску); використовуйте лише у довіреному оточенні"
    DOCKER_EXTRA=(-v "$DOCKER_SOCK:$DOCKER_SOCK")
    # Socket group GID: GNU stat first, BSD (macOS) stat as fallback.
    DOCKER_GID="$(stat -c %g "$DOCKER_SOCK" 2>/dev/null \
      || stat -f %g "$DOCKER_SOCK" 2>/dev/null || true)"
    case "$DOCKER_GID" in
      ''|*[!0-9]*) ;;
      *) DOCKER_EXTRA=(--group-add "$DOCKER_GID" "${DOCKER_EXTRA[@]}") ;;
    esac
  else
    warn "PID_DOOD=1, але docker.sock недоступно — контейнер без доступу до демона"
  fi
fi

# --- Run the agent container ------------------------------------------------------
rc=0
# $ENV_FLAG is intentionally UNQUOTED: it is `--env-file <path>` produced by
# env_file_flag and must be word-split into two docker arguments.
# shellcheck disable=SC2086
docker run -it --rm --net=host \
  -v "$PWD:$PWD" -w "$PWD" \
  -v "$PI_STATE_VOL:/home/node/.pi" \
  --label agent-session=true \
  --label "agent-model=$slug" \
  --label "agent-project=$(basename "$PWD")" \
  $ENV_FLAG \
  ${DOCKER_EXTRA[@]+"${DOCKER_EXTRA[@]}"} \
  "$PI_IMAGE" ${LAUNCHER_ARGS[@]+"${LAUNCHER_ARGS[@]}"} || rc=$?

# Якщо сигнал надійшов, а docker run повернув 0 (крайній випадок: трап
# затертий $?), виходимо 130 — перервана сесія не має завершуватись «успіхом».
if [ "$foreground_signal" -eq 1 ] && [ "$rc" -eq 0 ]; then
  rc=130
fi

# --- Post-run: schedule the grace-period idle check ------------------------------
# Runs only after the container exited; may stop splash if no sessions remain.
# The timer is fully detached (HUP-ignored, disowned): it survives this
# launcher's exit AND terminal close — the owner terminal need NOT stay open.
spawn_idle_timer "$slug"

exit "$rc"
