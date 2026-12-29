#!/usr/bin/env bash
# seed-state.sh — ідемпотентний сідинг плагінів pi та дефолтного конфігу
# у docker-volume `pi-agent-state` (PI_HOME контейнера = /home/node/.pi).
#
# Що сідає:
#   - plugins/extensions/*.ts   -> /home/node/.pi/agent/extensions/
#   - agents/shared/skills/     -> /home/node/.pi/agent/skills/ (спільні з claude)
#   - plugins/AGENTS.md         -> /home/node/.pi/agent/AGENTS.md
#   - agent/settings.json       -> ЛИШЕ якщо відсутній (дефолт splash)
#   - agent/models.json         -> ЛИШЕ якщо відсутній (дефолт splash)
#
# Хост-каталог лишається чистим: усе пишемо у volume через helper-контейнер.
# Сумісність: bash 3.2 (без assoc-масивів, без ${var,,}).
set -euo pipefail

VOLUME_NAME="pi-agent-state"
# Образ helper-контейнера; перевизначається через PI_SEED_IMAGE
SEED_IMAGE="${PI_SEED_IMAGE:-alpine}"
DEFAULT_MODEL="unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M"
DEFAULT_MODEL_NAME="Qwen4 35B-A3B (Splash M5 Pro)"

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      echo "Використання: $(basename "$0") [--dry-run]"
      echo "  Сідає плагіни pi та дефолтний конфіг у volume '$VOLUME_NAME'."
      echo "  --dry-run  лише показати команди docker, не виконувати."
      exit 0 ;;
    *)
      echo "❌ Невідомий аргумент: $arg (очікується --dry-run)." >&2
      exit 1 ;;
  esac
done

# ---------------------------------------------------------------
# 1. Визначення кореня стеку (той самий 3-кроковий патерн, що і
#    у лончерів): AGENT_STACK_HOME -> dev-mode (../.. від скрипта)
#    -> встановлене розташування $HOME/.local/share/claude-agent-stack.
# ---------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -n "${AGENT_STACK_HOME:-}" ]; then
  STACK_ROOT="$AGENT_STACK_HOME"
else
  DEV_CANDIDATE="$(cd "$SCRIPT_DIR/../.." 2>/dev/null && pwd || true)"
  if [ -n "$DEV_CANDIDATE" ] && [ -d "$DEV_CANDIDATE/agents/pi/plugins" ]; then
    STACK_ROOT="$DEV_CANDIDATE"
  else
    STACK_ROOT="$HOME/.local/share/claude-agent-stack"
  fi
fi

PLUGIN_SRC="$STACK_ROOT/agents/pi/plugins"
if [ ! -d "$PLUGIN_SRC" ]; then
  echo "❌ Не знайдено каталог плагінів: $PLUGIN_SRC" >&2
  echo "   Встановіть стек (AGENT_STACK_HOME) або перевірте, що" >&2
  echo "   agents/pi/plugins/ існує поряд із цим скриптом." >&2
  exit 1
fi

SKILLS_SRC="$STACK_ROOT/agents/shared/skills"
if [ ! -d "$SKILLS_SRC" ]; then
  echo "❌ Не знайдено каталог shared skills: $SKILLS_SRC" >&2
  echo "   Встановіть стек (AGENT_STACK_HOME) або перевірте, що" >&2
  echo "   agents/shared/skills/ існує поряд із цим скриптом." >&2
  exit 1
fi

for required in extensions AGENTS.md; do
  if [ ! -e "$PLUGIN_SRC/$required" ]; then
    echo "❌ У $PLUGIN_SRC відсутній '$required' — сідинг неможливий." >&2
    exit 1
  fi
done

# ---------------------------------------------------------------
# 2–4. Docker + volume + helper-контейнер для копіювання.
# ---------------------------------------------------------------
if ! command -v docker >/dev/null 2>&1; then
  echo "❌ Docker не знайдено у PATH." >&2
  echo "   Запустіть OrbStack або Docker Desktop і повторіть спробу." >&2
  exit 1
fi

# Shell-скрипт, що виконується УНІТРИ helper-контейнера (busybox sh):
# копіює extensions/AGENTS.md (з plugins) та skills (зі shared) і створює дефолтні JSON ЛИШЕ якщо
# вони відсутні (користувацькі зміни ніколи не перезаписуються).
SEED_SH=$(cat <<'SEED_EOF'
set -eu
mkdir -p /s/agent/extensions /s/agent/skills
cp -r /src/extensions/. /s/agent/extensions/
# Legacy names renamed to review_python/testing_python: drop stale copies
# (user-owned skills with other names are never touched).
rm -rf /s/agent/skills/reviewer /s/agent/skills/tester
cp -r /skills-src/. /s/agent/skills/
cp /src/AGENTS.md /s/agent/AGENTS.md
if [ ! -f /s/agent/settings.json ]; then
  cat > /s/agent/settings.json <<'JSON_EOF'
{
  "defaultProvider": "splash",
  "defaultModel": "__DEFAULT_MODEL__",
  "packages": __PACKAGES_JSON__,
  "compaction": {
    "enabled": true,
    "reserveTokens": 6554,
    "keepRecentTokens": 4915
  }
}
JSON_EOF
  echo "settings.json: створено дефолт"
else
  echo "settings.json: вже існує — лишаю без змін"
fi
if [ ! -f /s/agent/models.json ]; then
  cat > /s/agent/models.json <<'JSON_EOF'
{
  "providers": {
    "splash": {
      "baseUrl": "http://127.0.0.1:8000/v1",
      "api": "openai-completions",
      "apiKey": "splash",
      "compat": {
        "supportsDeveloperRole": false,
        "supportsReasoningEffort": false
      },
      "models": [
        {
          "id": "__DEFAULT_MODEL__",
          "name": "__DEFAULT_MODEL_NAME__",
          "contextWindow": 32768,
          "maxTokens": 16384
        }
      ]
    }
  }
}
JSON_EOF
  echo "models.json: створено дефолт"
else
  echo "models.json: вже існує — лишаю без змін"
fi
SEED_EOF
)
# Підставляємо значення моделі (єдине місце, де вони потрібні)
SEED_SH="${SEED_SH//__DEFAULT_MODEL__/$DEFAULT_MODEL}"
SEED_SH="${SEED_SH//__DEFAULT_MODEL_NAME__/$DEFAULT_MODEL_NAME}"
# Пакети pi: парсимо хост-копію plugins/packages.txt ('#' і порожні рядки
# ігноруються) у JSON-масив для дефолтного settings.json. pid.sh генерує той
# самий список при кожному запуску, тож це лише шаблон першого сідингу.
PI_PACKAGES_JSON=""
if [ -f "$PLUGIN_SRC/packages.txt" ]; then
  while IFS= read -r _pkg; do
    case "$_pkg" in ''|'#'*) continue ;; esac
    PI_PACKAGES_JSON="${PI_PACKAGES_JSON:+$PI_PACKAGES_JSON, }\"$_pkg\""
  done < "$PLUGIN_SRC/packages.txt"
fi
SEED_SH="${SEED_SH//__PACKAGES_JSON__/[$PI_PACKAGES_JSON]}"
# Helper containers run as root; hand ownership of the agent state dir to
# uid 1000 (the `node` user of the pi image) or PI_HOME writes fail EACCES.
SEED_SH="${SEED_SH}"$'\n'"chown -R 1000:1000 /s/agent"

DOCKER_RUN_CMD=(docker run --rm
  -v "${VOLUME_NAME}:/s"
  -v "${PLUGIN_SRC}:/src:ro"
  -v "${SKILLS_SRC}:/skills-src:ro"
  "$SEED_IMAGE" sh -c "$SEED_SH")

if [ "$DRY_RUN" -eq 1 ]; then
  echo "Dry-run: виконуватимуться такі команди (без фактичного запуску):"
  echo
  echo "docker volume create $VOLUME_NAME"
  echo
  printf ' %q' "${DOCKER_RUN_CMD[@]}"
  printf '\n'
  echo
  echo "(де $SEED_SH — тіло сідингу; $PLUGIN_SRC -> /src:ro)"
  exit 0
fi

if ! docker info >/dev/null 2>&1; then
  echo "❌ Docker-демон недоступний." >&2
  echo "   Запустіть OrbStack або Docker Desktop, дочекайтесь готовності демона" >&2
  echo "   та повторіть: $0" >&2
  exit 1
fi

echo "📦 Сідинг плагінів pi у volume '$VOLUME_NAME'..."

echo "  -> Переконаюсь, що volume існує..."
docker volume create "$VOLUME_NAME" >/dev/null

echo "  -> Копіюю extensions/AGENTS.md (plugins), shared skills та дефолтний конфіг..."
"${DOCKER_RUN_CMD[@]}"

echo ""
echo "✅ Готово. Засіяно у volume '$VOLUME_NAME':"
echo "   • agent/extensions/  — розширення pi (з $PLUGIN_SRC/extensions)"
echo "   • agent/skills/      — профілі субагентів"
echo "   • agent/AGENTS.md    — глобальні правила"
echo "   • agent/settings.json, agent/models.json — дефолт (лише якщо відсутні)"
echo ""
echo "Наступний крок: запустіть pid.sh — pi побачить усі плагіни."
