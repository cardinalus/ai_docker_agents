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
# shellcheck source=./pi-models.conf
. "$stack_root/agents/pi/pi-models.conf"

PI_IMAGE="${PID_IMAGE:-pi-agent}"
PI_STATE_IMAGE="${PI_STATE_IMAGE:-alpine}"
PI_STATE_VOL="pi-agent-state"

# --- Stack config (agent-stack.conf) ---------------------------------------------
# STACK_ROOT-рівневий конфіг (створює install.sh): DEFAULT_MODEL — дефолтна
# модель, обрана користувачем під час встановлення. Опційний; source безпечний
# (власний файл стеку у INSTALL_DIR). Env PID_DEFAULT_MODEL лишається вищим за
# пріоритетом — тому читаємо конфіг ЛИШЕ якщо env не задано.
STACK_CONF="$stack_root/agent-stack.conf"
conf_default_model=""
if [ -z "${PID_DEFAULT_MODEL:-}" ] && [ -f "$STACK_CONF" ]; then
  # shellcheck source=/dev/null
  . "$STACK_CONF"
  conf_default_model="${DEFAULT_MODEL:-}"
fi

# --- CLI parsing ----------------------------------------------------------------
# slug_explicit: модель закріплена явно (--model [slug] або PID_DEFAULT_MODEL) —
# у цьому разі жодних фолбеків; відсутній slug = помилка. DEFAULT_MODEL з
# agent-stack.conf — НЕ explicit: якщо slug зник з каталогу, діє фолбек на
# першу доступну модель (каталог генерується з upstream і може змінитися).
slug_explicit=0
if [ -n "${PID_DEFAULT_MODEL:-}" ]; then
  slug="$PID_DEFAULT_MODEL"
  slug_explicit=1
elif [ -n "$conf_default_model" ]; then
  slug="$conf_default_model"
else
  slug="qwen4"
fi

if [ $# -gt 0 ]; then
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    gc)
      shift
      splash_gc
      exit $?
      ;;
    --model)
      # --model <slug> — пряме значення (наступний аргумент не починається
      # з '-'); --model без значення (кінець аргументів або далі прапорець) —
      # інтрактивний вибір моделі зі списку каталогу.
      if [ $# -ge 2 ] && [ "${2#-}" = "$2" ]; then
        slug="$2"
        slug_explicit=1
        shift 2
      else
        shift
        if picked="$(model_picker)"; then
          slug="$picked"
          slug_explicit=1
        else
          die "модель не вибрано"
        fi
      fi
      ;;
  esac
fi
# bash 3.2 + set -u: "$@" with zero args is an unbound-variable error.
if [ $# -gt 0 ]; then
  pi_args=("$@")
else
  pi_args=()
fi

# Fresh installs: каталог генерується з upstream, тож дефолтного slug 'qwen4'
# може не бути (похідний slug — напр. qwen4-35b-a3b). Фолбек на перший запис
# каталогу, ЛИШЕ якщо модель не закріплена явно (--model / PID_DEFAULT_MODEL).
if [ "$slug_explicit" -eq 0 ] && ! catalog_get "$slug" 3 >/dev/null 2>&1; then
  first_slug="$(catalog_slugs | head -n1)"
  if [ -n "$first_slug" ] && [ "$first_slug" != "$slug" ]; then
    warn "дефолтна модель '$slug' відсутня в каталозі — беремо першу доступну: $first_slug"
    slug="$first_slug"
  fi
fi

# Validate slug against the catalog (die with the list of known slugs).
if ! model_id="$(catalog_get "$slug" 2)"; then
  die "Модель '$slug' не знайдена у каталозі. Доступні: $(catalog_slugs | tr '\n' ' ')"
fi
port="$(catalog_get "$slug" 3)"
# flags are consumed internally by splash.sh (splash serve); kept here so the
# launcher reads the full catalog record in one place.
# shellcheck disable=SC2034
flags="$(catalog_get "$slug" 4)"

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
cleanup_tmp() {
  if [ -n "${secrets_tmp:-}" ]; then rm -f "$secrets_tmp"; fi
  if [ -n "${tmp_settings:-}" ]; then rm -f "$tmp_settings"; fi
  if [ -n "${tmp_models:-}" ]; then rm -f "$tmp_models"; fi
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

# --- Write pi config INTO THE VOLUME (host stays clean) --------------------------
# JSON-escape model ids / names: ids contain ':' and '/', so only quotes and
# backslashes can break JSON — escape them defensively anyway.
json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

tmp_settings="$(mktemp)"
{
  printf '{\n'
  printf '  "defaultProvider": "splash",\n'
  printf '  "defaultModel": "%s",\n' "$(json_escape "$model_id")"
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

# --- Optional DooD (graceful degradation, mirrors the reference) ------------------
DOCKER_SOCK="/var/run/docker.sock"
DOCKER_EXTRA=()
if [ -S "$DOCKER_SOCK" ]; then
  DOCKER_EXTRA=(-v "$DOCKER_SOCK:$DOCKER_SOCK")
  # Socket group GID: GNU stat first, BSD (macOS) stat as fallback.
  DOCKER_GID="$(stat -c %g "$DOCKER_SOCK" 2>/dev/null \
    || stat -f %g "$DOCKER_SOCK" 2>/dev/null || true)"
  case "$DOCKER_GID" in
    ''|*[!0-9]*) ;;
    *) DOCKER_EXTRA=(--group-add "$DOCKER_GID" "${DOCKER_EXTRA[@]}") ;;
  esac
else
  warn "docker.sock недоступно — контейнер без доступу до демона"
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
  "$PI_IMAGE" ${pi_args[@]+"${pi_args[@]}"} || rc=$?

# --- Post-run: schedule the grace-period idle check ------------------------------
# Runs only after the container exited; may stop splash if no sessions remain.
spawn_idle_timer "$slug"

exit "$rc"
