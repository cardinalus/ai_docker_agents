#!/usr/bin/env bash
# uninstall.sh — removes the installed agent stack (launchers, PATH line,
# installed copy; optionally images and volumes).
#
# Runs from the REPO checkout (it only removes installed artifacts).
# bash 3.2 compatible (macOS): no declare -A, no ${var,,}, no mapfile.
set -euo pipefail

INSTALL_DIR="$HOME/.local/share/claude-agent-stack"
BIN_DIR="$HOME/.local/bin"
ZSHRC="$HOME/.zshrc"
PATH_MARKER="# agent-stack PATH"

usage() {
  cat <<'EOF'
Використання:
  ./uninstall.sh [--agent claude|pi|both] [--purge-images] [--purge-volumes] [--yes] [-h|--help]

Опції:
  --agent <claude|pi|both>  що видаляти (за замовчуванням: both)
  --purge-images            видалити образи claude-agent / pi-agent
  --purge-volumes           видалити томи в межах --agent (agent-shared лише при --agent both)
  --yes                     не питати підтвердження (для --purge-volumes)
  -h, --help                показати це довідкове повідомлення
EOF
}

die()  { printf '❌ %s\n' "$1" >&2; exit 1; }
info() { printf 'ℹ️  %s\n' "$1"; }
warn() { printf '⚠️  %s\n' "$1" >&2; }
step() { printf '\n▶ [%s] %s\n' "$1" "$2"; }

docker_up() { docker info >/dev/null 2>&1; }

# --- CLI parsing -------------------------------------------------------------------
AGENT="both"
PURGE_IMAGES=0
PURGE_VOLUMES=0
ASSUME_YES=0
while [ $# -gt 0 ]; do
  case "$1" in
    --agent)
      [ $# -ge 2 ] || die "--agent вимагає значення (claude|pi|both)"
      AGENT="$2"; shift 2 ;;
    --purge-images)   PURGE_IMAGES=1; shift ;;
    --purge-volumes)  PURGE_VOLUMES=1; shift ;;
    --yes)            ASSUME_YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Невідомий аргумент: $1 (./uninstall.sh --help)" ;;
  esac
done

WANT_CLAUDE=0
WANT_PI=0
case "$AGENT" in
  claude) WANT_CLAUDE=1 ;;
  pi)     WANT_PI=1 ;;
  both)   WANT_CLAUDE=1; WANT_PI=1 ;;
  *)      die "--agent приймає лише claude, pi або both (отримано: $AGENT)" ;;
esac

# --- 1. Launchers -----------------------------------------------------------------------
step "1" "Видалення лончерів..."
if [ "$WANT_CLAUDE" -eq 1 ]; then
  rm -f "$BIN_DIR/pic" "$BIN_DIR/pic.bak"
  info "видалено $BIN_DIR/pic"
fi
if [ "$WANT_PI" -eq 1 ]; then
  rm -f "$BIN_DIR/pid" "$BIN_DIR/pid.bak"
  info "видалено $BIN_DIR/pid"
fi

# --- 2. PATH line ------------------------------------------------------------------------
step "2" "Видалення запису PATH з $ZSHRC..."
# Scope-aware: the PATH record is shared — only remove it when both launchers go.
if [ "$AGENT" != "both" ]; then
  case "$AGENT" in
    claude) sibling="pi" ;;
    *)      sibling="claude" ;;
  esac
  info "запис PATH у ~/.zshrc збережено — лончеру $sibling він ще знадобиться; видалення: --agent both"
else
  if [ -f "$ZSHRC" ] && grep -qF "$PATH_MARKER" "$ZSHRC"; then
    cp "$ZSHRC" "$HOME/.zshrc.bak-agent-stack"
    # Remove the marker line AND the export line immediately following it.
    awk -v marker="$PATH_MARKER" '
      index($0, marker) { skip = 1; next }
      skip && index($0, "export PATH=\"$HOME/.local/bin") { skip = 0; next }
      { skip = 0; print }
    ' "$ZSHRC" > "$ZSHRC.tmp-agent-stack"
    mv "$ZSHRC.tmp-agent-stack" "$ZSHRC"
    info "запис PATH видалено; резервну копію збережено: ~/.zshrc.bak-agent-stack"
else
    info "запис PATH не знайдено — нічого не змінюю"
fi
fi

# --- 3. Installed stack --------------------------------------------------------------------
step "3" "Видалення встановленого стеку..."
# Scope-aware: never wipe the shared tree when only one launcher is removed.
case "$AGENT" in
  both)
    rm -rf "$INSTALL_DIR"
    info "видалено $INSTALL_DIR"
    ;;
  claude)
    rm -rf "$INSTALL_DIR/agents/claude"
    info "видалено $INSTALL_DIR/agents/claude"
    info "спільні бібліотеки збережено (~/.local/share/claude-agent-stack) — знадобляться лончеру pi; для повного видалення: --agent both"
    ;;
  pi)
    rm -rf "$INSTALL_DIR/agents/pi"
    info "видалено $INSTALL_DIR/agents/pi"
    info "спільні бібліотеки збережено (~/.local/share/claude-agent-stack) — знадобляться лончеру claude; для повного видалення: --agent both"
    ;;
esac

# --- 4. Claude Code statusLine ------------------------------------------------------------------
# Removes the statusLine entry ONLY if it points at our speed-statusline.js.
# A user-owned statusLine is never touched. Surgical key removal (the rest of
# settings.json stays as-is), with a one-time backup.
step "4" "Видалення запису statusLine з ~/.claude/settings.json..."
CLAUDE_SETTINGS="$HOME/.claude/settings.json"
if [ "$WANT_CLAUDE" -ne 1 ]; then
  info "пропущено (--agent pi: statusLine стосується лише claude-стека)"
elif [ ! -f "$CLAUDE_SETTINGS" ]; then
  info "$CLAUDE_SETTINGS не знайдено — нічого не змінюю"
elif ! command -v node >/dev/null 2>&1; then
  warn "node не знайдено — вилучіть ключ \"statusLine\" з $CLAUDE_SETTINGS вручну"
else
  sl_result="$(node -e '
    const fs = require("fs");
    const settingsPath = process.argv[1];
    let settings;
    try {
      settings = JSON.parse(fs.readFileSync(settingsPath, "utf8")) || {};
    } catch (e) {
      console.log("PARSE_ERROR");
      process.exit(0);
    }
    const cur = settings.statusLine;
    if (!cur || typeof cur !== "object" || typeof cur.command !== "string"
        || cur.command.indexOf("speed-statusline.js") === -1) {
      console.log("NOT_OURS");
      process.exit(0);
    }
    const bak = settingsPath + ".bak-agent-stack";
    if (!fs.existsSync(bak)) fs.copyFileSync(settingsPath, bak);
    delete settings.statusLine;
    fs.writeFileSync(settingsPath, JSON.stringify(settings, null, 2) + "\n", { mode: 0o600 });
    console.log("REMOVED");
  ' "$CLAUDE_SETTINGS" 2>/dev/null)" || sl_result=""
  case "$sl_result" in
    REMOVED)    info "запис statusLine вилучено (бек-ап: $CLAUDE_SETTINGS.bak-agent-stack)" ;;
    NOT_OURS)   info "statusLine не належить стеку — не чіпаю" ;;
    PARSE_ERROR) warn "$CLAUDE_SETTINGS — невалідний JSON, statusLine не змінено" ;;
    *)          warn "не вдалося вилучити statusLine; видаліть ключ вручну, якщо він вказує на speed-statusline.js" ;;
  esac
fi

# --- 4b. Host skills (~/.claude/skills) — LEGACY cleanup ---------------------------------------
# install.sh no longer writes host skills; this only removes leftovers from
# older installs, recorded in the stack manifest (.agent-stack-skills).
# Removes ONLY the skills recorded in the stack manifest. The user's own skills are never touched; without a
# manifest nothing is removed.
HOST_SKILLS="$HOME/.claude/skills"
SKILLS_MANIFEST="$HOST_SKILLS/.agent-stack-skills"
if [ "$WANT_CLAUDE" -ne 1 ]; then
  info "host-skills: пропущено (--agent pi)"
elif [ -f "$SKILLS_MANIFEST" ]; then
  removed_skills=""
  while IFS= read -r skill_name; do
    case "$skill_name" in ''|'#'*) continue ;; esac
    if [ -d "$HOST_SKILLS/$skill_name" ]; then
      rm -rf "$HOST_SKILLS/$skill_name"
      removed_skills="${removed_skills:+$removed_skills }$skill_name"
    fi
  done < "$SKILLS_MANIFEST"
  rm -f "$SKILLS_MANIFEST"
  info "host-skills вилучено за маніфестом: ${removed_skills:-немає}"
else
  info "маніфест $SKILLS_MANIFEST не знайдено — власні skills не чіпаю"
fi

# --- 5. Images -------------------------------------------------------------------------------
step "5" "Образи..."
if [ "$PURGE_IMAGES" -eq 1 ]; then
  if docker_up; then
    # "no such image" errors are expected when an image was never built.
    if [ "$WANT_CLAUDE" -eq 1 ]; then
      docker rmi claude-agent >/dev/null 2>&1 || info "образ claude-agent не знайдено"
    fi
    if [ "$WANT_PI" -eq 1 ]; then
      docker rmi pi-agent >/dev/null 2>&1 || info "образ pi-agent не знайдено"
    fi
  else
    warn "Docker недоступний — образи не видалено"
  fi
else
  info "образи збережено (для видалення: --purge-images)"
fi

# --- 6. Volumes ---------------------------------------------------------------------------------
step "6" "Томи..."
if [ "$PURGE_VOLUMES" -eq 1 ]; then
  # Scope volumes by --agent: agent-shared holds ownership markers shared by
  # both launchers — it is only removed when both agents are in scope.
  VOL_LIST=""
  case "$AGENT" in
    claude) VOL_LIST="claude-agent-state" ;;
    pi)     VOL_LIST="pi-agent-state" ;;
    both)   VOL_LIST="claude-agent-state pi-agent-state agent-shared" ;;
  esac
  confirmed=0
  if [ "$ASSUME_YES" -eq 1 ]; then
    confirmed=1
  elif [ -t 0 ]; then
    printf 'Видалити томи %s? дані безповоротно втрачаються (y/N) ' "$VOL_LIST"
    read -r answer
    case "$answer" in
      y|Y|yes|YES) confirmed=1 ;;
    esac
  else
    warn "потрібен --yes у неінтерактивному режимі — томи не видалено"
  fi
  if [ "$confirmed" -eq 1 ]; then
    if docker_up; then
      for vol in $VOL_LIST; do
        docker volume rm "$vol" >/dev/null 2>&1 || info "том $vol не знайдено"
      done
      info "томи видалено"
    else
      warn "Docker недоступний — томи не видалено"
    fi
  fi
else
  info "томи збережено (дані сесій); для видалення: --purge-volumes"
fi

# --- 6. Summary ----------------------------------------------------------------------------------
printf '\n✅ Видалення завершено.\n'
printf '   Контейнери лончерів запускаються з --rm — постійних контейнерів не лишається.\n'
printf '   Зовнішній сервер splash uninstall НЕ зачіпає: зупиніть його вручну.\n'
printf '   Перевірити: pgrep -fl "splash serve"\n'
