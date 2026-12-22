#!/usr/bin/env bash
# lib/common.sh — shared library for the agent stack scripts.
#
# Sourced, never executed directly. Safe to source multiple times
# (double-source guard via AGENT_STACK_COMMON_SOURCED).
# This library does NOT set -euo pipefail (executables do that) and does
# NOT source the models catalog or any other lib.
#
# bash 3.2 compatible (macOS): no declare -A, no ${var,,}, no mapfile.

# --- Double-source guard ----------------------------------------------------
if [ -n "${AGENT_STACK_COMMON_SOURCED:-}" ]; then
  return 0
fi
AGENT_STACK_COMMON_SOURCED=1

# --- Constants ---------------------------------------------------------------
LABEL_SESSION="agent-session=true"
LABEL_MODEL="agent-model"
LABEL_PROJECT="agent-project"

VOL_SHARED="agent-shared"

# Idle-shutdown threshold (seconds) and splash readiness timeout (seconds);
# both overridable from the environment.
IDLE_SHUTDOWN_SEC="${IDLE_SHUTDOWN_SEC:-180}"
SPLASH_READY_TIMEOUT="${SPLASH_READY_TIMEOUT:-600}"

SPLASH_LOG="${TMPDIR:-/tmp}/splash-serve.log"
SPLASH_BASE_URL="http://127.0.0.1"

# Default `splash serve` flags for EVERY stack-managed server — MODEL-INDEPENDENT
# flags only (applied before the per-model catalog flags, so catalog curation
# can extend them):
#   --language-only              skip vision tower; image/PDF input rejected
#   --max-memory 25G             explicit Metal-allocation ceiling instead of auto
#   --max-cache-disk 0           SSD KV cache off (no /var/folders bloat, no wear)
#   --state-format bf16          recurrent state bf16 instead of fp32 (half the size)
#   --max-concurrent-requests 3  3 lanes instead of the default 4 (less memory per
#                                start, each request faster; fits the 25G ceiling)
# FAMILY-SPECIFIC flags (e.g. --kv-format: nvfp4 on Qwen4-35B-A3B,
# q4_gs32_zpf16 on Muse Glimmer — splash REFUSES 4-bit formats on other
# families) do NOT go here: they live in the catalog record's flags field
# (field 4), seeded per family by generate-models.sh. RULE: a flag you vary
# per model must not be duplicated here — keep it only in the catalog record.
# Override or disable from the environment (SPLASH_DEFAULT_FLAGS="" = no
# defaults). NOTE: `${VAR-default}` WITHOUT the colon — an empty-but-SET value
# must win over the default (with `:-` an empty env would silently re-arm it).
SPLASH_DEFAULT_FLAGS="${SPLASH_DEFAULT_FLAGS---language-only --max-memory 25G --max-cache-disk 0 --state-format bf16 --max-concurrent-requests 3}"

# --- Logging -----------------------------------------------------------------
die() {
  printf '❌ %s\n' "$1" >&2
  exit 1
}

info() {
  printf 'ℹ️  %s\n' "$1"
}

warn() {
  printf '⚠️  %s\n' "$1" >&2
}

# --- Stack forensic log --------------------------------------------------------
# stack_log <message>
# Доповнює ${TMPDIR}/splash-stack.log рядком з UTC-міткою — журнал РІШЕНЬ
# життєвого циклу splash: запуски лончерами, вердикти таймера/gc (kept/abort/
# no-marker), SIGTERM і veto-відмови stop_splash. Вивід таймерів іде у
# /dev/null, тож цей файл — єдиний спосіб після факту відповісти «хто, коли
# і чому зупинив сервер». Best-effort: збій логування ніколи не ламає потік.
stack_log() {
  local log="${SPLASH_STACK_LOG:-${TMPDIR:-/tmp}/splash-stack.log}"
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" >>"$log" 2>/dev/null || true
}

# --- HTTP --------------------------------------------------------------------
# Single curl wrapper: one place to mock in tests.
# Usage: http_get <url> <timeout_sec>
http_get() {
  curl -sf -m "$2" "$1"
}

# --- .env parsing (DATA, never code) ------------------------------------------
# parse_env_file <src_env> <dst_secrets>
#
# HARD parser: never sources/evals the input. Reads line by line; skips blank
# lines and lines starting with '#'. Splits on the FIRST '='. Key must match
# [A-Za-z_][A-Za-z0-9_]*. Keys on the deny-list (PATH, HOME, SHELL, USER,
# TMPDIR, IFS, BASH_ENV, LD_PRELOAD, LD_LIBRARY_PATH, DYLD_* prefix) are
# rejected. Values must contain printable characters only (no newline —
# guaranteed by line-based reading). Invalid lines are skipped with a warning
# that names the KEY ONLY (never the value — values may be secret).
# Valid pairs accumulate into a temp file created in the SAME directory as
# dst; the temp file is chmod 600 BEFORE mv (chmod-before-mv), so dst never
# exists with open permissions. Missing src file → die.
#
# Optional allowlist: AGENT_ENV_ALLOW=KEY1,KEY2 (comma-separated, whitespace
# tolerant). When set, ONLY the listed keys pass (deny-list still applies
# first — system vars are never allowed even if listed).
#
# Transparency: after a successful parse, an info line names the INJECTED KEY
# NAMES only (never values) — what the .env actually contributed to the
# container environment.
parse_env_file() {
  local src="$1" dst="$2"
  local dst_dir tmp line key val lineno=0
  local allow_csv injected_keys=""

  if [ ! -f "$src" ]; then
    die "Не знайдено файл .env: $src"
  fi

  # Normalize the allowlist: strip ALL whitespace ("KEY1, KEY2" == "KEY1,KEY2").
  allow_csv="$(printf '%s' "${AGENT_ENV_ALLOW:-}" | tr -d '[:space:]')"

  dst_dir="$(dirname "$dst")"
  mkdir -p "$dst_dir"
  tmp="$(mktemp "$dst_dir/.secrets.XXXXXX")"

  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    # Tolerate CRLF (file may have been edited on another OS)
    line="${line%$'\r'}"

    # Blank lines and comments — skip silently
    case "$line" in
      ''|'#'*) continue ;;
    esac

    # Must contain '=' at all
    case "$line" in
      *=*) ;;
      *)
        # Do NOT print the line: it may contain a secret value
        warn "Файл $src, рядок $lineno: невалідний рядок (очікувався формат KEY=VALUE), пропущено"
        continue
        ;;
    esac

    # Split on FIRST '='
    key="${line%%=*}"
    val="${line#*=}"

    # Key charset check (warn with the KEY NAME ONLY — never the value)
    if ! [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
      warn "Файл $src, рядок $lineno: недійсне ім'я змінної '$key', рядок пропущено"
      continue
    fi

    # Deny-list: exact names and DYLD_* prefix
    case "$key" in
      PATH|HOME|SHELL|USER|TMPDIR|IFS|BASH_ENV|LD_PRELOAD|LD_LIBRARY_PATH)
        warn "Файл $src, рядок $lineno: $key у deny-list (системна змінна), пропущено"
        continue
        ;;
      DYLD_*)
        warn "Файл $src, рядок $lineno: $key у deny-list (префікс DYLD_), пропущено"
        continue
        ;;
    esac

    # Optional allowlist (AGENT_ENV_ALLOW): if set, only listed keys pass.
    if [ -n "$allow_csv" ]; then
      case ",$allow_csv," in
        *",$key,"*) ;;
        *)
          warn "Файл $src, рядок $lineno: $key не в AGENT_ENV_ALLOW — пропущено"
          continue
          ;;
      esac
    fi

    # Value: printable characters only (no newline possible here — line read)
    case "$val" in
      *[![:print:]]*)
        # Print the KEY NAME ONLY — the value may be secret
        warn "Файл $src, рядок $lineno: $key — значення з забороненими символами, пропущено"
        continue
        ;;
    esac

    printf '%s=%s\n' "$key" "$val" >> "$tmp"
    injected_keys="${injected_keys:+$injected_keys, }$key"
  done < "$src"

  # chmod BEFORE mv: dst never exists with open permissions.
  # On any failure the temp file (which may hold secrets) is removed.
  if ! chmod 600 "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if ! mv "$tmp" "$dst"; then
    rm -f "$tmp"
    return 1
  fi

  # Transparency: KEY NAMES only — never values (values may be secret).
  if [ -n "$injected_keys" ]; then
    info ".env: ін'єктовано KEY: $injected_keys"
  else
    info ".env: жодного KEY не ін'єктовано (усі відкинуто/відфільтровано)"
  fi
}

# env_file_flag <secrets_file>
# Echoes `--env-file <secrets_file>` if the file exists and has at least one
# non-comment, non-blank line; otherwise echoes nothing. Launchers pass this
# into docker run, so secret VALUES never appear in ps output.
env_file_flag() {
  local f="$1"
  [ -f "$f" ] || return 0
  # Any line that is not blank and not a comment?
  if grep -Eqv '^(#|$)' "$f"; then
    printf -- '--env-file %s\n' "$f"
  fi
}

# --- Ownership markers in the shared volume -----------------------------------
# Marker file name (relative to the volume mount point).
marker_file() {
  printf 'splash-%s.owner\n' "$1"
}

# marker_write <port> <pid> <start_ts> <model_id>
# Writes 4 lines (pid=, start_ts=, port=, model=) via a helper container.
# Values are passed as positional args to sh (no shell quoting games).
marker_write() {
  local port="$1" pid="$2" start_ts="$3" model_id="$4" name
  name="$(marker_file "$port")"
  docker run --rm -v "$VOL_SHARED":/s alpine sh -c \
    'printf "pid=%s\nstart_ts=%s\nport=%s\nmodel=%s\n" "$1" "$2" "$3" "$4" > "/s/$5"' \
    sh "$pid" "$start_ts" "$port" "$model_id" "$name"
}

# marker_read <port>
# Prints marker contents to stdout; rc 0 if it exists, rc 1 if not.
marker_read() {
  local port="$1" name
  name="$(marker_file "$port")"
  docker run --rm -v "$VOL_SHARED":/s alpine sh -c \
    'if [ -f "/s/$1" ]; then cat "/s/$1"; else exit 1; fi' \
    sh "$name"
}

# marker_remove <port>
# rm -f via helper container; always rc 0.
marker_remove() {
  local port="$1" name
  name="$(marker_file "$port")"
  docker run --rm -v "$VOL_SHARED":/s alpine sh -c \
    'rm -f "/s/$1"' \
    sh "$name" || :
  return 0
}

# marker_get_field <port> <field>
# Prints the value of the pid=/start_ts=/port=/model= line; empty output
# (rc 0) if there is no marker.
marker_get_field() {
  local port="$1" field="$2" content line
  if ! content="$(marker_read "$port")"; then
    printf ''
    return 0
  fi
  line="$(printf '%s\n' "$content" | grep "^${field}=" | head -n 1)"
  printf '%s' "${line#*=}"
}

# marker_read_all <port>
# ONE container launch prints all marker fields at once (pid=, start_ts=,
# port=, model= lines). Empty output (rc 0) if there is no marker.
marker_read_all() {
  local port="$1" name
  name="$(marker_file "$port")"
  docker run --rm -v "$VOL_SHARED":/s alpine sh -c \
    'if [ -f "/s/$1" ]; then cat "/s/$1"; fi' \
    sh "$name" || :
  return 0
}

# --- Interactive model picker ---------------------------------------------------
# model_picker
#
# Друкує нумерований список моделей каталогу (slug + note) на stderr і читає
# вибір зі stdin: номер рядка АБО slug. Slug вибраної моделі — на stdout
# (rc 0); помилка вибору (порожній ввод / EOF / невідоме значення) — rc 1
# з поясненням на stderr. Викликаючий мусить спершу заsourcitи
# catalog/models.conf (функції catalog_get/catalog_slugs) — сама бібліотека
# каталог не тягне.
#
# Читає саме stdin (не /dev/tty), тож вибір можна задемонструвати/протестувати
# через pipe: `echo 2 | pic --model`.
model_picker() {
  local slugs slug note choice i
  slugs="$(catalog_slugs)"
  if [ -z "$slugs" ]; then
    printf '❌ Каталог моделей порожній\n' >&2
    return 1
  fi

  printf 'Доступні моделі:\n' >&2
  i=0
  while IFS= read -r slug; do
    [ -n "$slug" ] || continue
    i=$((i + 1))
    note="$(catalog_get "$slug" 5 2>/dev/null || true)"
    if [ -n "$note" ]; then
      printf '  %2d) %-28s %s\n' "$i" "$slug" "$note" >&2
    else
      printf '  %2d) %s\n' "$i" "$slug" >&2
    fi
  done <<EOF
$slugs
EOF

  printf 'Модель (номер або slug; Enter/EOF — скасувати): ' >&2
  if ! IFS= read -r choice; then
    printf '\n' >&2
    return 1
  fi
  # Жодних пробілів у виборі; порожній ввод = скасування.
  choice="$(printf '%s' "$choice" | tr -d '[:space:]')"
  if [ -z "$choice" ]; then
    return 1
  fi

  # Номер?
  case "$choice" in
    ''|*[!0-9]*)
      # Не номер — спроба як slug.
      if catalog_get "$choice" 1 >/dev/null 2>&1; then
        printf '%s' "$choice"
        return 0
      fi
      printf '❌ Модель не знайдена: %s\n' "$choice" >&2
      return 1
      ;;
  esac

  i=0
  while IFS= read -r slug; do
    [ -n "$slug" ] || continue
    i=$((i + 1))
    if [ "$i" -eq "$choice" ]; then
      printf '%s' "$slug"
      return 0
    fi
  done <<EOF
$slugs
EOF
  printf '❌ Невірний номер: %s (має бути 1..%d)\n' "$choice" "$i" >&2
  return 1
}

# --- Context7 MCP ----------------------------------------------------------------
# context7_mcp_config_json <keyed|anon> — виводить JSON-об'єкт реєстрації
# Context7 MCP-сервера для user-level mcp.json (pi читає його з
# ~/.pi/agent/mcp.json; у контейнері pid — /home/node/.pi/agent/mcp.json з тому).
# keyed: Bearer-заголовок посилається на env-змінну ${CONTEXT7_API_KEY} — pi
# розв'язує посилання на конекті, тому секрет не осідає в конфізі.
# anon: без заголовка (низькі ліміти Context7).
# Дзеркалить конфіг, який pic.sh генерує для Claude Code через --mcp-config.
context7_mcp_config_json() {
  case "${1:-anon}" in
    keyed)
      printf '%s\n' '{"mcpServers":{"context7":{"url":"https://mcp.context7.com/mcp","headers":{"Authorization":"Bearer ${CONTEXT7_API_KEY}"},"exposure":"direct","description":"Up-to-date library documentation and code examples via Context7 (tools: resolve-library-id, query-docs)"}}}'
      ;;
    anon)
      printf '%s\n' '{"mcpServers":{"context7":{"url":"https://mcp.context7.com/mcp","exposure":"direct","description":"Up-to-date library documentation and code examples via Context7 (tools: resolve-library-id, query-docs)"}}}'
      ;;
    *)
      printf 'context7_mcp_config_json: невідомий режим: %s (очікується keyed|anon)\n' "$1" >&2
      return 1
      ;;
  esac
}

# --- Misc ---------------------------------------------------------------------
# ts_now — echoes current epoch seconds.
ts_now() {
  date +%s
}
