#!/usr/bin/env bash
# install.sh — installs the multi-agent Docker stack (pic / pid launchers).
#
# Layout produced:
#   ~/.local/share/claude-agent-stack/  (lib/, catalog/, agents/, .env.example)
#   ~/.local/bin/pic, ~/.local/bin/pid  (launchers, per --agent scope)
#   one PATH line in ~/.zshrc
#
# bash 3.2 compatible (macOS): no declare -A, no ${var,,}, no mapfile.
set -euo pipefail

# --- Paths ---------------------------------------------------------------------
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="$HOME/.local/share/claude-agent-stack"
BIN_DIR="$HOME/.local/bin"
ZSHRC="$HOME/.zshrc"
PATH_MARKER="# agent-stack PATH (install.sh; remove this line to undo)"

usage() {
  cat <<'EOF'
Використання:
  ./install.sh [--agent claude|pi|both] [--default-model <slug>]
               [--skip-image-build] [-h|--help]

Опції:
  --agent <claude|pi|both>  які лончери встановлювати (за замовчуванням: both)
  --default-model <slug>    дефолтна модель pic/pid (інакше питається
                            інтрактивно; без TTY — зберігається наявна або
                            береться перша з каталогу)
  --skip-image-build        не будувати образи (потрібен робочий Docker;
                            без Docker — встановлюються лише файли)
  -h, --help                показати це довідкове повідомлення

Довкілля:
  INSTALL_DOCKER_TIMEOUT_SEC  ліміт очікування запуску Docker, сек (за замовчуванням: 60)
EOF
}

die()  { printf '❌ %s\n' "$1" >&2; exit 1; }
info() { printf 'ℹ️  %s\n' "$1"; }
warn() { printf '⚠️  %s\n' "$1" >&2; }
step() { printf '\n▶ [%s] %s\n' "$1" "$2"; }

# --- CLI parsing -------------------------------------------------------------------
AGENT="both"
SKIP_IMAGE_BUILD=0
DEFAULT_MODEL_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --agent)
      [ $# -ge 2 ] || die "--agent вимагає значення (claude|pi|both)"
      AGENT="$2"; shift 2 ;;
    --default-model)
      [ $# -ge 2 ] || die "--default-model вимагає значення (slug)"
      DEFAULT_MODEL_ARG="$2"; shift 2 ;;
    --skip-image-build) SKIP_IMAGE_BUILD=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Невідомий аргумент: $1 (./install.sh --help)" ;;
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

# --- 1/10. Docker availability ---------------------------------------------------------
step "1/10" "Перевірка доступності Docker..."
HAVE_DOCKER=0
if docker info >/dev/null 2>&1; then
  HAVE_DOCKER=1
else
  # Try to start OrbStack or Docker Desktop, then poll up to 60 seconds.
  if [ -d /Applications/OrbStack.app ]; then
    info "Спробую запустити OrbStack..."
    open -a OrbStack >/dev/null 2>&1 || true
  elif [ -d /Applications/Docker.app ]; then
    info "Спробую запустити Docker Desktop..."
    open -a Docker >/dev/null 2>&1 || true
  fi
  DOCKER_WAIT_SEC="${INSTALL_DOCKER_TIMEOUT_SEC:-60}"
  waited=0
  while [ "$waited" -lt "$DOCKER_WAIT_SEC" ] && ! docker info >/dev/null 2>&1; do
    sleep 2
    waited=$((waited + 2))
  done
  if docker info >/dev/null 2>&1; then
    HAVE_DOCKER=1
  elif [ "$SKIP_IMAGE_BUILD" -eq 1 ]; then
    NO_DOCKER=1
    warn "режим без Docker: файли встановлено, образи/томи пропущено"
  else
    die "Docker-демон недоступний. Запустіть OrbStack або Docker Desktop і повторіть. Або встановіть лише файли: ./install.sh --skip-image-build"
  fi
fi

# --- 2/10. Stack files (staging + атомарна заміна) ------------------------------------
step "2/10" "Копіювання файлів стеку у $INSTALL_DIR (staging)..."
mkdir -p "$INSTALL_DIR"

# Staging: lib/catalog/agents спочатку копіюються у temp-каталог Усередині
# INSTALL_DIR (та сама ФС → атомарні rename), каталог генерується і валідується
# ТУТ, і лише потім каталоги атомарно замінюються з бек-апом .old і rollback'ом
# у разі збою. Стан «встановлено наполовину» стає неможливим.
rm -rf "$INSTALL_DIR"/.stage.* 2>/dev/null || true   # лишки перерваних запусків
STAGE_DIR="$(mktemp -d "$INSTALL_DIR/.stage.XXXXXX")"
GEN_TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR" "$GEN_TMP_DIR"' EXIT

# catalog/models.conf — ГЕНЕРУЄТЬСЯ (catalog/generate-models.sh) і не зберігається
# у репо. Перед оновленням ховаємо попередню копію: генерація merge-ить з нею
# (зберігає slug/порт/flags/note існуючих моделей, додає нові з upstream).
PREV_MODELS_CONF=""
if [ -f "$INSTALL_DIR/catalog/models.conf" ]; then
  cp "$INSTALL_DIR/catalog/models.conf" "$GEN_TMP_DIR/models.conf.prev"
  PREV_MODELS_CONF="$GEN_TMP_DIR/models.conf.prev"
fi

STAGED=0
# If install.sh itself is run from an installed copy, refreshing in place is a
# no-op; skip the staging cycle in that case (never delete the target blindly).
if [ "$REPO_ROOT" != "$INSTALL_DIR" ]; then
  # Clean update: fresh copies into stage; the user's .env stays untouched.
  cp -R "$REPO_ROOT/lib" "$REPO_ROOT/catalog" "$REPO_ROOT/agents" "$STAGE_DIR/"
  # Локальна копія models.conf у репо — лише dev-артефакт тестів (.gitignore);
  # у встановленому стеці вона має з'явитися ВИЛЮЧНО від генерації нижче.
  rm -f "$STAGE_DIR/catalog/models.conf"
  STAGED=1
fi
if [ -f "$REPO_ROOT/.env.example" ]; then
  cp "$REPO_ROOT/.env.example" "$INSTALL_DIR/.env.example"
fi

# Генерація каталогу моделей з upstream Splash (та сама логіка отримання списку,
# що й у list-models.sh) + append-only доповнення pi-tuning для нових slug.
# Цілі: stage (чисте оновлення) або on-place (оновлення з встановленої копії).
if [ "$STAGED" -eq 1 ]; then
  GEN_OUT="$STAGE_DIR/catalog/models.conf"
  GEN_PI_CONF="$STAGE_DIR/agents/pi/pi-models.conf"
  GEN_SCRIPT="$STAGE_DIR/catalog/generate-models.sh"
else
  GEN_OUT="$INSTALL_DIR/catalog/models.conf"
  GEN_PI_CONF="$INSTALL_DIR/agents/pi/pi-models.conf"
  GEN_SCRIPT="$INSTALL_DIR/catalog/generate-models.sh"
fi
GEN_ARGS=(--out "$GEN_OUT" --pi-conf "$GEN_PI_CONF")
if [ -n "$PREV_MODELS_CONF" ]; then
  GEN_ARGS+=(--prev "$PREV_MODELS_CONF")
fi
if bash "$GEN_SCRIPT" "${GEN_ARGS[@]}"; then
  : # Генерація самостійко логує summary (stdout).
elif [ -n "$PREV_MODELS_CONF" ]; then
  cp "$PREV_MODELS_CONF" "$GEN_OUT"
  warn "не вдалося оновити каталог з upstream — відновлено попередню копію models.conf"
else
  die "не вдалося згенерувати catalog/models.conf і попередня копія відсутня (перевірте мережу, кеш ${TMPDIR:-/tmp}/splash-models-cache.txt або vendor-снапшот catalog/splash-models-snapshot.tsv)"
fi

# Validate the catalog right after generating (before any docker/build step) so a
# broken catalog fails fast. catalog_validate returns 0 on success, 1 otherwise.
# shellcheck source=catalog/models.conf
. "$GEN_OUT"
if ! catalog_validate; then
  die "каталог моделей пошкоджено (дубльовані порти/slug або недійсні рядки) — деталі див. вище"
fi

# --- Атомарна заміна lib/catalog/agents (stage → установлений стан) ------------------
# Кожний mv — same-FS rename (stage створено усередині INSTALL_DIR). Збій на
# будь-якій фазі → rollback: прибрано недонесене, відновлено .old-бек-апи.
if [ "$STAGED" -eq 1 ]; then
  # Crash-recovery: якщо попередній перерваний запуск лишив .old-бек-апи, а
  # каталог відсутній (застав між фазами) — спершу відновлюємо попередній стан.
  for d in lib catalog agents; do
    if [ ! -d "$INSTALL_DIR/$d" ] && [ -d "$INSTALL_DIR/.$d.old" ]; then
      mv "$INSTALL_DIR/.$d.old" "$INSTALL_DIR/$d"
      info "crash-recovery: відновлено $INSTALL_DIR/$d з .$d.old"
    fi
  done
  # Фаза 1: бек-ап наявних каталогів як .<name>.old.
  BACKED_UP=""
  for d in lib catalog agents; do
    [ -d "$INSTALL_DIR/$d" ] || continue
    rm -rf "$INSTALL_DIR/.$d.old"   # лишки перерваних запусків (каталог на місці)
    # shellcheck disable=SC2086
    if ! mv "$INSTALL_DIR/$d" "$INSTALL_DIR/.$d.old"; then
      # shellcheck disable=SC2086
      for d_old in $BACKED_UP; do
        mv "$INSTALL_DIR/.$d_old.old" "$INSTALL_DIR/$d_old"
      done
      die "не вдалося створити бек-ап $INSTALL_DIR/$d — встановлення перервано, попередній стан не змінено"
    fi
    BACKED_UP="$BACKED_UP $d"
  done
  # Фаза 2: перенесення stage-каталогів на місце їхнього установки.
  MOVED_IN=""
  for d in lib catalog agents; do
    [ -d "$STAGE_DIR/$d" ] || continue
    # shellcheck disable=SC2086
    if ! mv "$STAGE_DIR/$d" "$INSTALL_DIR/$d"; then
      # shellcheck disable=SC2086
      for d_new in $MOVED_IN; do rm -rf "$INSTALL_DIR/$d_new"; done
      # shellcheck disable=SC2086
      for d_old in $BACKED_UP; do
        mv "$INSTALL_DIR/.$d_old.old" "$INSTALL_DIR/$d_old"
      done
      die "не вдалося замінити $INSTALL_DIR/$d — виконано відкат до попереднього стану"
    fi
    MOVED_IN="$MOVED_IN $d"
  done
  # Фаза 3: успіх — прибираємо .old-бек-апи.
  # shellcheck disable=SC2086
  for d_old in $BACKED_UP; do
    rm -rf "$INSTALL_DIR/.$d_old.old"
  done
fi

# --- 3/10. Дефолтна модель (вибір користувача) -----------------------------------------
# Запис у $INSTALL_DIR/agent-stack.conf (KEY=VALUE; лончери pic/pid читають
# його ЯК ДАНІ через sed — див. lib/launcher.sh). Файл лежить у КОРЕНІ
# INSTALL_DIR, тож оновлення (staging lib/catalog/agents) його не чіпає,
# а uninstall видаляє разом з INSTALL_DIR.
step "3/10" "Дефолтна модель..."
DEFAULT_MODEL_CONF="$INSTALL_DIR/agent-stack.conf"

# model_picker — у lib/common.sh (встановлена копія). Source-безпечний
# (double-source guard); die/info/warn у ньому ідентичні локальним.
# shellcheck source=lib/common.sh
. "$INSTALL_DIR/lib/common.sh"

# Наявне значення (повторне встановлення) — читаємо ЯК ДАНІ, без source.
conf_current=""
if [ -f "$DEFAULT_MODEL_CONF" ]; then
  conf_current="$(sed -n 's/^DEFAULT_MODEL=//p' "$DEFAULT_MODEL_CONF" | tail -n 1)"
fi

pick_default_model_interactive() {
  # Встановлює глобальну змінну PICKED_DEFAULT; до 3 спроб, далі —
  # фолбек на першу модель каталогу (інсталяція не падає через вибір).
  local tries=0
  while [ "$tries" -lt 3 ]; do
    tries=$((tries + 1))
    if PICKED_DEFAULT="$(model_picker)"; then
      return 0
    fi
  done
  PICKED_DEFAULT=""
}

if [ -n "$DEFAULT_MODEL_ARG" ]; then
  if ! catalog_get "$DEFAULT_MODEL_ARG" 1 >/dev/null 2>&1; then
    die "Модель '$DEFAULT_MODEL_ARG' не знайдена у каталозі. Доступні: $(catalog_slugs | tr '\n' ' ')"
  fi
  CHOSEN_DEFAULT="$DEFAULT_MODEL_ARG"
elif [ ! -t 0 ]; then
  # Неінтерактивно: зберегти наявну модель (якщо вона досі в каталозі)
  # або узяти першу з каталогу.
  if [ -n "$conf_current" ] && catalog_get "$conf_current" 1 >/dev/null 2>&1; then
    CHOSEN_DEFAULT="$conf_current"
    info "неінтерактивний режим — лишаю чинну дефолтну модель: $CHOSEN_DEFAULT"
  else
    # Без пайпа на head: pipefail + SIGPIPE в head вбив би скрипт (rc 141).
    CHOSEN_DEFAULT="$(catalog_slugs)"
    CHOSEN_DEFAULT="${CHOSEN_DEFAULT%%$'\n'*}"
    warn "неінтерактивний режим і наявної дефолтної моделі немає — беру першу з каталогу: $CHOSEN_DEFAULT (змінити: ./install.sh --default-model <slug>)"
  fi
else
  # Інтерактивно: спитати, чи лишити чинну; інакше — меню вибору.
  CHOSEN_DEFAULT=""
  if [ -n "$conf_current" ] && catalog_get "$conf_current" 1 >/dev/null 2>&1; then
    printf 'Поточна дефолтна модель: %s\n' "$conf_current"
    printf 'Залишити її? [Enter — так, n — обрати іншу]: '
    keep_ans=""
    if IFS= read -r keep_ans && [ "$keep_ans" != "n" ] && [ "$keep_ans" != "N" ]; then
      CHOSEN_DEFAULT="$conf_current"
    fi
  fi
  if [ -z "$CHOSEN_DEFAULT" ]; then
    pick_default_model_interactive
    if [ -n "$PICKED_DEFAULT" ]; then
      CHOSEN_DEFAULT="$PICKED_DEFAULT"
    else
      CHOSEN_DEFAULT="$(catalog_slugs)"
      CHOSEN_DEFAULT="${CHOSEN_DEFAULT%%$'\n'*}"
      warn "модель не вибрано — беру першу з каталогу: $CHOSEN_DEFAULT"
    fi
  fi
fi

if ! catalog_get "$CHOSEN_DEFAULT" 1 >/dev/null 2>&1; then
  die "невалідний slug дефолтної моделі: '$CHOSEN_DEFAULT'"
fi
{
  printf '# claude-agent-stack — налаштування стеку (створює install.sh).\n'
  printf '# Дефолтна модель для лончерів pic/pid; перевизначається env\n'
  printf '# PIC_DEFAULT_MODEL / PID_DEFAULT_MODEL.\n'
  printf 'DEFAULT_MODEL=%s\n' "$CHOSEN_DEFAULT"
} > "$DEFAULT_MODEL_CONF"
chmod 644 "$DEFAULT_MODEL_CONF"
info "дефолтна модель: $CHOSEN_DEFAULT (записано у $DEFAULT_MODEL_CONF)"

# --- 4/10. Volumes ---------------------------------------------------------------------
step "4/10" "Створення docker-томів..."
if [ "$HAVE_DOCKER" -eq 1 ]; then
  docker volume create agent-shared >/dev/null
  if [ "$WANT_CLAUDE" -eq 1 ]; then docker volume create claude-agent-state >/dev/null; fi
  if [ "$WANT_PI" -eq 1 ]; then docker volume create pi-agent-state >/dev/null; fi
else
  info "пропущено (Docker недоступний)"
fi

# --- 5/10. Images ------------------------------------------------------------------------
step "5/10" "Побудова образів..."
if [ "$HAVE_DOCKER" -eq 1 ] && [ "$SKIP_IMAGE_BUILD" -eq 0 ]; then
  # Build from the INSTALLED copy so the images match the installed layout.
  if [ "$WANT_CLAUDE" -eq 1 ]; then
    info "Будую claude-agent (це може тривати кілька хвилин)..."
    docker build -t claude-agent "$INSTALL_DIR/agents/claude/" \
      --build-arg "NPM_CACHE_BUST=$(date +%s)"
  fi
  if [ "$WANT_PI" -eq 1 ]; then
    info "Будую pi-agent (це може тривати кілька хвилин)..."
    docker build -t pi-agent "$INSTALL_DIR/agents/pi/" \
      --build-arg "NPM_CACHE_BUST=$(date +%s)"
  fi
else
  info "пропущено (--skip-image-build або Docker недоступний)"
fi

# --- 6/10. State-volume seeding ------------------------------------------------------------
# claude-agent-state: дефолтні skills (plugins/skills -> <config>/skills)
# pi-agent-state:     плагіни pi (extensions/skills/AGENTS.md + дефолтний конфіг)
step "6/10" "Сідинг томів стану..."
if [ "$WANT_CLAUDE" -eq 1 ]; then
  if [ "$HAVE_DOCKER" -eq 1 ]; then
    AGENT_STACK_HOME="$INSTALL_DIR" bash "$INSTALL_DIR/agents/claude/seed-claude-state.sh"
  else
    info "claude-agent-state: пропущено (Docker недоступний)"
  fi
fi
if [ "$WANT_PI" -eq 1 ]; then
  if [ "$HAVE_DOCKER" -eq 1 ]; then
    AGENT_STACK_HOME="$INSTALL_DIR" bash "$INSTALL_DIR/agents/pi/seed-state.sh"
  else
    info "pi-agent-state: пропущено (Docker недоступний)"
  fi
fi

# --- Context7 MCP: інформативний warning, якщо ключ не підхоплено з .env ---------------
# І pic, і pid реєструють Context7 MCP; без ключа обидва працюють АНОНІМНО
# (низькі ліміти) — це не помилка, а стан за замовчуванням. Попереджаємо лише
# коли .env уже існує, але ключ у ньому не заповнено.
if [ "$WANT_CLAUDE" -eq 1 ] || [ "$WANT_PI" -eq 1 ]; then
  c7_env_src=""
  if [ -f "$PWD/.env" ]; then
    c7_env_src="$PWD/.env"
  elif [ -f "$INSTALL_DIR/.env" ]; then
    c7_env_src="$INSTALL_DIR/.env"
  fi
  if [ -n "$c7_env_src" ] && ! grep -Eq '^CONTEXT7_API_KEY=.+' "$c7_env_src"; then
    info "CONTEXT7_API_KEY відсутній у $c7_env_src — Context7 MCP (pic і pid) працюватиме АНОНІМНО (низькі ліміти)"
    info "Ключ: https://context7.com/dashboard?tab=settings (формат ctx7sk-...; безкоштовно — 1000 викликів/міс)"
  fi
fi

# --- 7/10. Launchers -----------------------------------------------------------------------
step "7/10" "Встановлення лончерів у $BIN_DIR..."
mkdir -p "$BIN_DIR"

# install_launcher <src> <dst>: keep a .bak of a differing previous version.
install_launcher() {
  src="$1"; dst="$2"
  if [ -e "$dst" ] && ! cmp -s "$src" "$dst"; then
    cp "$dst" "$dst.bak"
    info "копія попередньої версії: $dst.bak"
  fi
  cp "$src" "$dst"
  chmod +x "$dst"
}

if [ "$WANT_CLAUDE" -eq 1 ]; then
  install_launcher "$INSTALL_DIR/agents/claude/pic.sh" "$BIN_DIR/pic"
  # Smoke check: must exit 0; failure is a warning, not fatal.
  if ! "$BIN_DIR/pic" --help >/dev/null 2>&1; then
    warn "pic --help завершився помилково — перевірте встановлення"
  fi
fi
if [ "$WANT_PI" -eq 1 ]; then
  install_launcher "$INSTALL_DIR/agents/pi/pid.sh" "$BIN_DIR/pid"
  if ! "$BIN_DIR/pid" --help >/dev/null 2>&1; then
    warn "pid --help завершився помилково — перевірте встановлення"
  fi
fi

# --- 8/10. Claude Code (host): default skills + statusLine ------------------------------
# 1) skills: merge-copy agents/claude/plugins/skills/ у ~/.claude/skills/ —
#    однакові імена перезаписуються, ЧУЖІ (власні) skills користувача ніколи
#    не видаляються; маніфест .agent-stack-skills забезпечує surgical uninstall.
# 2) statusLine: wires agents/claude/plugins/speed-statusline.js (⚡ tok/s analog
#    of the pi speed-meter extension) into ~/.claude/settings.json. Conservative
#    merge via node:
#      - no node            -> warn with manual instructions, continue;
#      - user has a DIFFERENT statusLine -> warn and skip (never clobber);
#      - absent / already ours -> set/refresh, backing the file up once first.
step "8/10" "Налаштування Claude Code (host): skills + statusLine..."
SKILLS_SRC="$INSTALL_DIR/agents/claude/plugins/skills"
HOST_SKILLS="$HOME/.claude/skills"
SKILLS_MANIFEST="$HOST_SKILLS/.agent-stack-skills"
if [ "$WANT_CLAUDE" -eq 1 ]; then
  if [ -d "$SKILLS_SRC" ]; then
    mkdir -p "$HOST_SKILLS"
    copied=0
    for skill_dir in "$SKILLS_SRC"/*/; do
      [ -d "$skill_dir" ] || continue
      skill_name="$(basename "$skill_dir")"
      mkdir -p "$HOST_SKILLS/$skill_name"
      cp -R "${skill_dir}." "$HOST_SKILLS/$skill_name/"
      copied=$((copied + 1))
    done
    # Маніфест = імена skills, якими володіє стек (uninstall видаляє ЛИШЕ їх).
    {
      printf '# agent-stack skills manifest (install.sh; surgical uninstall)\n'
      for skill_dir in "$SKILLS_SRC"/*/; do
        [ -d "$skill_dir" ] || continue
        basename "$skill_dir"
      done
    } > "$SKILLS_MANIFEST"
    info "дефолтні skills скопійовано у $HOST_SKILLS ($copied шт.) + маніфест"
  else
    warn "$SKILLS_SRC не знайдено — host-skills пропущено"
  fi
fi

CLAUDE_SETTINGS="$HOME/.claude/settings.json"
STATUSLINE_SRC="$INSTALL_DIR/agents/claude/plugins/speed-statusline.js"
if [ "$WANT_CLAUDE" -ne 1 ]; then
  info "пропущено (--agent pi: statusLine стосується лише claude-стека)"
elif ! command -v node >/dev/null 2>&1; then
  warn "node не знайдено — statusLine не налаштовано. Вручну додайте у ~/.claude/settings.json:"
  warn "  \"statusLine\": { \"type\": \"command\", \"command\": \"node $STATUSLINE_SRC\", \"padding\": 0 }"
elif [ ! -f "$STATUSLINE_SRC" ]; then
  warn "$STATUSLINE_SRC не знайдено — statusLine пропущено"
else
  sl_result="$(node -e '
    const fs = require("fs");
    const [settingsPath, scriptPath] = process.argv.slice(1);
    const want = "node " + scriptPath;
    let settings = {};
    try {
      if (fs.existsSync(settingsPath)) {
        settings = JSON.parse(fs.readFileSync(settingsPath, "utf8")) || {};
      }
    } catch (e) {
      console.log("PARSE_ERROR");
      process.exit(0);
    }
    const cur = settings.statusLine;
    if (cur && typeof cur === "object" && typeof cur.command === "string"
        && cur.command !== want && cur.command.indexOf("speed-statusline.js") === -1) {
      console.log("USER_OWNED");
      process.exit(0);
    }
    if (cur && cur.command === want) {
      console.log("ALREADY");
      process.exit(0);
    }
    // Back up once (first write wins; later refreshes keep the original).
    const bak = settingsPath + ".bak-agent-stack";
    if (fs.existsSync(settingsPath) && !fs.existsSync(bak)) {
      fs.copyFileSync(settingsPath, bak);
    }
    settings.statusLine = { type: "command", command: want, padding: 0 };
    fs.mkdirSync(require("path").dirname(settingsPath), { recursive: true });
    fs.writeFileSync(settingsPath, JSON.stringify(settings, null, 2) + "\n", { mode: 0o600 });
    console.log("OK");
  ' "$CLAUDE_SETTINGS" "$STATUSLINE_SRC" 2>/dev/null)" || sl_result=""
  case "$sl_result" in
    OK)          info "statusLine вказує на $STATUSLINE_SRC (бек-ап: $CLAUDE_SETTINGS.bak-agent-stack)" ;;
    ALREADY)     info "statusLine уже налаштовано на цей скрипт" ;;
    USER_OWNED)  warn "у $CLAUDE_SETTINGS вже є ВЛАСНИЙ statusLine — не чіпаю. Щоб увімкнути ⚡ tok/s, замініть його command на: node $STATUSLINE_SRC" ;;
    PARSE_ERROR) warn "$CLAUDE_SETTINGS — невалідний JSON, statusLine не змінено" ;;
    *)           warn "не вдалося налаштувати statusLine (деталі: node $STATUSLINE_SRC у ручному режимі)" ;;
  esac
fi

# --- 9/10. PATH -----------------------------------------------------------------------------
step "9/10" "Перевірка PATH у $ZSHRC..."
case ":$PATH:" in
  *":$HOME/.local/bin:"*)
    info "$HOME/.local/bin уже у PATH — нічого не змінюю" ;;
  *)
    if [ -f "$ZSHRC" ] && grep -qF "$PATH_MARKER" "$ZSHRC"; then
      info "запис PATH уже є у $ZSHRC"
    else
      {
        printf '\n%s\n' "$PATH_MARKER"
        printf 'export PATH="$HOME/.local/bin:$PATH"\n\n'
      } >> "$ZSHRC"
      info "додано запис PATH до $ZSHRC"
    fi ;;
esac

# --- 10/10. .env + alias conflicts ----------------------------------------------------------------
step "10/10" "Налаштування .env..."
if [ ! -f "$INSTALL_DIR/.env" ]; then
  if [ -f "$INSTALL_DIR/.env.example" ]; then
    cp "$INSTALL_DIR/.env.example" "$INSTALL_DIR/.env"
    chmod 600 "$INSTALL_DIR/.env"
    info "відредагуйте .env за потреби (ANTHROPIC_AUTH_TOKEN=dummy працює локально)"
  else
    # .env is optional by design — warn and continue instead of dying here.
    warn "$INSTALL_DIR/.env.example не знайдено — .env не створено; створіть його вручну (мод 600)"
  fi
else
  info "$INSTALL_DIR/.env уже існує — лишаю без змін"
fi
if [ -f "$ZSHRC" ] && grep -n "alias pic=\|alias pid=" "$ZSHRC" >/dev/null 2>&1; then
  warn "у $ZSHRC знайдено старі аліаси pic/pid — вони перекривають бінаріжі з PATH."
  warn "Видаліть ці аліаси або запускайте через \`command pic\` / \`command pid\`."
fi

# --- Summary -------------------------------------------------------------------------------------
printf '\n✅ Встановлення завершено.\n'
printf '   Стек:    %s\n' "$INSTALL_DIR"
if [ "$WANT_CLAUDE" -eq 1 ]; then printf '   Лончер:  %s/pic\n' "$BIN_DIR"; fi
if [ "$WANT_PI" -eq 1 ]; then printf '   Лончер:  %s/pid\n' "$BIN_DIR"; fi
printf '\nНаступні кроки:\n'
printf '  • дефолтна модель: %s (agent-stack.conf; змінити: install.sh --default-model <slug> або env PIC_DEFAULT_MODEL/PID_DEFAULT_MODEL)\n' "$CHOSEN_DEFAULT"
printf '  • відкрийте новий термінал або виконайте: source %s\n' "$ZSHRC"
if [ "$WANT_CLAUDE" -eq 1 ]; then printf '  • запустіть: pic\n'; fi
if [ "$WANT_CLAUDE" -eq 1 ]; then
  printf '  • Context7 MCP уже увімкнено у кожній сесії pic (анонімно);\n'
  printf '    додайте CONTEXT7_API_KEY=<ключ> у %s/.env для вищих лімітів.\n' "$INSTALL_DIR"
fi
if [ "$WANT_PI" -eq 1 ]; then printf '  • запустіть: pid\n'; fi
printf '  • під час першого запуску модель завантажиться автоматично —\n'
printf '    це може зайняти кілька хвилин.\n'
