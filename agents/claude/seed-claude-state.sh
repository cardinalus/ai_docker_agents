#!/usr/bin/env bash
# seed-claude-state.sh — ідемпотентний сідинг дефолтних skills Claude Code
# у docker-volume `claude-agent-state` (CLAUDE_CONFIG_DIR контейнера =
# /home/node/.claude; персональні skills живуть у <config>/skills/).
#
# Що сіє:
#   - agents/shared/skills/          -> /home/node/.claude/skills/ (перезаписується; спільні з pi)
#   - plugins/AGENTS.md              -> /home/node/.claude/CLAUDE.md (ЛИШЕ якщо відсутній)
#   - plugins/hooks/*.js             -> /home/node/.claude/hooks/  (кожен файл copy-if-absent)
#   - plugins/agent-stack-settings.json -> корінь config-dir      (ЛИШЕ якщо відсутній)
#
# Файли skills перезаписуються при кожному сіянгу (оновлення), власні
# skills користувача (інші імена каталогів) ніколи не видаляються.
# Глобальні правила (AGENTS.md пакета) сіються як CLAUDE.md — user-level
# інструкції, які Claude Code читає щосесії; якщо файл у томі вже є
# (власна версія після перевстановлення чи правки користувача) — НЕ чіпаємо.
# Hooks (git-ask.js / sql-ask.js) + agent-stack-settings.json (permissions.ask
# та PreToolUse hooks) — жорсткий примус для pic-сесій (лончер передає файл
# через --settings); також copy-if-absent: правки користувача переживуть
# перевстановлення.
# Хост-каталог лишається чистим: усе пишемо у volume через helper-контейнер.
# Сумісність: bash 3.2 (без assoc-масивів, без ${var,,}).
set -euo pipefail

VOLUME_NAME="claude-agent-state"
# Образ helper-контейнера; перевизначається через CLAUDE_SEED_IMAGE
SEED_IMAGE="${CLAUDE_SEED_IMAGE:-alpine}"

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      echo "Використання: $(basename "$0") [--dry-run]"
      echo "  Сіє дефолтні skills Claude Code у volume '$VOLUME_NAME'."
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
  if [ -n "$DEV_CANDIDATE" ] && [ -d "$DEV_CANDIDATE/agents/shared/skills" ]; then
    STACK_ROOT="$DEV_CANDIDATE"
  else
    STACK_ROOT="$HOME/.local/share/claude-agent-stack"
  fi
fi

PLUGINS_SRC="$STACK_ROOT/agents/claude/plugins"
SKILLS_SRC="$STACK_ROOT/agents/shared/skills"
AGENTS_SRC="$PLUGINS_SRC/AGENTS.md"
if [ ! -d "$SKILLS_SRC" ]; then
  echo "❌ Не знайдено каталог skills: $SKILLS_SRC" >&2
  echo "   Встановіть стек (AGENT_STACK_HOME) або перевірте, що" >&2
  echo "   agents/shared/skills/ існує поряд із цим скриптом." >&2
  exit 1
fi
# AGENTS.md — опціональний: сіється лише якщо присутній у пакеті.
if [ ! -f "$AGENTS_SRC" ]; then
  AGENTS_SRC=""
fi

# ---------------------------------------------------------------
# 2. Shell-скрипт, що виконується УНІТРИ helper-контейнера (busybox sh):
#    копіює skills у CLAUDE_CONFIG_DIR/skills та повертає ownership
#    користувачу контейнера (uid 1000 = `node` в образі claude-agent).
# ---------------------------------------------------------------
SEED_SH=$(cat <<'SEED_EOF'
set -eu
mkdir -p /s/skills
cp -r /skills-src/. /s/skills/
chown -R 1000:1000 /s/skills
# Глобальні правила: copy-if-absent. CLAUDE.md у корені config-dir —
# user-level інструкції Claude Code; власну версію користувача не
# перезаписуємо ніколи.
if [ -f /src/AGENTS.md ] && [ ! -f /s/CLAUDE.md ]; then
  cp /src/AGENTS.md /s/CLAUDE.md
  chown 1000:1000 /s/CLAUDE.md
fi
# Safety-hooks: кожен файл copy-if-absent (правки користувача зберігаємо).
if [ -d /src/hooks ]; then
  mkdir -p /s/hooks
  for f in /src/hooks/*.js; do
    [ -f "$f" ] || continue
    b="${f##*/}"
    if [ ! -f "/s/hooks/$b" ]; then
      cp "$f" "/s/hooks/$b"
      chown 1000:1000 "/s/hooks/$b"
    fi
  done
fi
# Settings для --settings (permissions.ask + hooks): copy-if-absent.
if [ -f /src/agent-stack-settings.json ] && [ ! -f /s/agent-stack-settings.json ]; then
  cp /src/agent-stack-settings.json /s/agent-stack-settings.json
  chown 1000:1000 /s/agent-stack-settings.json
fi
SEED_EOF
)

DOCKER_RUN_CMD=(docker run --rm
  -v "${VOLUME_NAME}:/s"
  -v "${PLUGINS_SRC}:/src:ro"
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
  echo "(де $SEED_SH — тіло сідингу; $PLUGINS_SRC -> /src:ro, $SKILLS_SRC -> /skills-src:ro;"
  echo " skills -> /s/skills (перезапис); AGENTS.md -> /s/CLAUDE.md, hooks/*.js -> /s/hooks/,"
  echo " agent-stack-settings.json — всі copy-if-absent)"
  exit 0
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "❌ Docker не знайдено у PATH." >&2
  echo "   Запустіть OrbStack або Docker Desktop і повторіть спробу." >&2
  exit 1
fi

if ! docker info >/dev/null 2>&1; then
  echo "❌ Docker-демон недоступний." >&2
  echo "   Запустіть OrbStack або Docker Desktop, дочекайтесь готовності демона" >&2
  echo "   та повторіть: $0" >&2
  exit 1
fi

echo "📦 Сідинг дефолтних файлів Claude Code у volume '$VOLUME_NAME'..."

echo "  -> Переконаюсь, що volume існує..."
docker volume create "$VOLUME_NAME" >/dev/null

echo "  -> Копіюю shared/skills/ у /s/skills..."
if [ -n "$AGENTS_SRC" ]; then
  echo "  -> Копіюю plugins/AGENTS.md у /s/CLAUDE.md (лише якщо /s/CLAUDE.md відсутній)..."
fi
echo "  -> Копіюю plugins/hooks/*.js у /s/hooks/ та agent-stack-settings.json (copy-if-absent)..."
"${DOCKER_RUN_CMD[@]}"

echo ""
echo "✅ Готово. Засіяно у volume '$VOLUME_NAME':"
echo "   • skills/ — дефолтні skills Claude Code (з $SKILLS_SRC)"
if [ -n "$AGENTS_SRC" ]; then
  echo "   • CLAUDE.md — глобальні правила (з $AGENTS_SRC; copy-if-absent —"
  echo "     наявну версію у томі не перезаписано)"
fi
echo "   • hooks/ + agent-stack-settings.json — safety-hooks (git/SQL)"
echo "     для pic (передаються через --settings; copy-if-absent)"
echo ""
echo "Наступний крок: запустіть pic — Claude Code побачить усі skills, правила та hooks."