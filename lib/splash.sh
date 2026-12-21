#!/usr/bin/env bash
# lib/splash.sh — lifecycle helpers for `splash serve` instances.
#
# Sourced, never executed directly. Safe to source multiple times
# (double-source guard via SPLASH_SOURCED).
#
# Layering: this library depends ONLY on lib/common.sh and
# catalog/models.conf. It must NOT source lib/lifecycle.sh (session-aware
# shutdown lives there, not here).
#
# bash 3.2 compatible (macOS): no declare -A, no ${var,,}, no mapfile.

# --- Self-relative sourcing ---------------------------------------------------
SPLASH_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Double-source guard ------------------------------------------------------
if [ -n "${SPLASH_SOURCED:-}" ]; then
  return 0
fi

# common.sh provides die/info/warn, http_get, marker_*, ts_now, constants.
if [ ! -f "$SPLASH_LIB_DIR/common.sh" ]; then
  printf '❌ Не знайдено lib/common.sh поряд із splash.sh: %s\n' \
    "$SPLASH_LIB_DIR/common.sh" >&2
  exit 1
fi
# shellcheck source=./common.sh
. "$SPLASH_LIB_DIR/common.sh"

SPLASH_SOURCED=1

# models.conf provides MODELS_CATALOG, catalog_get/catalog_slugs/catalog_validate.
if [ ! -f "$SPLASH_LIB_DIR/../catalog/models.conf" ]; then
  die "Не знайдено catalog/models.conf: $SPLASH_LIB_DIR/../catalog/models.conf"
fi
# shellcheck source=../catalog/models.conf
. "$SPLASH_LIB_DIR/../catalog/models.conf"

# --- URL / health --------------------------------------------------------------

# splash_url <port> <path>
# Echoes the full base URL for a splash instance on <port>.
splash_url() {
  printf '%s:%s%s\n' "$SPLASH_BASE_URL" "$1" "$2"
}

# splash_is_serving <port>
# rc 0 if /health answers, rc 1 otherwise. Never dies.
splash_is_serving() {
  http_get "$(splash_url "$1" /health)" 5 >/dev/null 2>&1
}

# splash_model_on_port <port>
# GETs /v1/models and echoes the first model id found in the JSON.
# rc 1 if the endpoint is unavailable or the id cannot be parsed.
splash_model_on_port() {
  local body id
  if ! body="$(http_get "$(splash_url "$1" /v1/models)" 5)"; then
    return 1
  fi
  id="$(printf '%s' "$body" \
    | grep -o '"id"[[:space:]]*:[[:space:]]*"[^"]*"' \
    | head -n 1 \
    | sed 's/.*"id"[[:space:]]*:[[:space:]]*"//; s/"$//')"
  if [ -z "$id" ]; then
    return 1
  fi
  printf '%s\n' "$id"
}

# wait_ready <port> [pid] <timeout_sec>
# Polls: splash_is_serving, then GET /ready. rc 0 once /ready succeeds,
# rc 1 after <timeout_sec> elapses (caller decides messaging). 5s between polls.
# Optional <pid>: if given (non-empty), stop polling immediately (rc 1) when
# that process dies, instead of waiting out the full timeout. Pass "" to skip.
wait_ready() {
  local port="$1" pid="${2:-}" timeout="${3:-600}" started now
  started="$(date +%s)"
  while :; do
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      return 1
    fi
    if splash_is_serving "$port"; then
      if http_get "$(splash_url "$port" /ready)" 5 >/dev/null 2>&1; then
        return 0
      fi
    fi
    now="$(date +%s)"
    if [ $((now - started)) -ge "$timeout" ]; then
      return 1
    fi
    sleep 5
  done
}

# --- Start ---------------------------------------------------------------------

# splash_start <slug>
# Launches `splash serve` for the catalog model, waits for readiness and
# writes the ownership marker on success.
splash_start() {
  local slug="$1" port model flags start_ts pid

  command -v splash >/dev/null 2>&1 \
    || die "splash не знайдено у PATH. Встановіть: brew tap incoai/splash && brew install splash"

  port="$(catalog_get "$slug" 3)" || die "Модель '$slug' не знайдена у каталозі"
  model="$(catalog_get "$slug" 2)"
  flags="$(catalog_get "$slug" 4)"
  start_ts="$(ts_now)"

  # Відривний запуск — сервер має пережити І вихід лончера, І закриття
  # термінала (інцидент 2026-12: закриття термінала Android Studio послало
  # TERM/INT на процес-групу, а splash, форкнутий з pic.sh без setpgid,
  # помер разом із нею — разом з моделлю для інших сесій). Два шари захисту:
  #   1. Нова сесія через perl POSIX::setsid() — групові/сесійні сигнали
  #      БУДЬ-ЯКОГО термінала (включно з IDE, що шлють TERM/INT при закритті)
  #      більше не дістають splash; зупинити його можуть лише цільовий
  #      SIGTERM за pid (stop_splash) та idle-таймер. macOS постачає
  #      /usr/bin/perl; без perl — фолбек на шар 2.
  #   2. trap '' HUP INT QUIT TSTP у субшелі — SIG_IGN успадковується крізь
  #      exec, тож навіть без setsid Ctrl-C/терміальні сигнали не вбивають
  #      сервер. SIGTERM лишається дефолтним — це сигнал graceful-зупинки
  #      stop_splash (його ігнорувати ЗАБОРОНЕНО).
  # $SPLASH_DEFAULT_FLAGS and $flags are INTENTIONALLY unquoted: each is a
  # list of `splash serve` arguments and must be word-split into separate
  # args. Defaults (model-INDEPENDENT flags) go FIRST, per-model catalog
  # flags AFTER: family-specific --kv-format and any user curation live in
  # the catalog record (field 4, seeded by generate-models.sh). Empty
  # SPLASH_DEFAULT_FLAGS = no defaults.
  local detached=0
  if command -v perl >/dev/null 2>&1; then
    detached=1
  fi
  # shellcheck disable=SC2086
  (
    trap '' HUP INT QUIT TSTP
    if [ "$detached" -eq 1 ]; then
      exec perl -e 'use POSIX; POSIX::setsid() or exit 1; exec @ARGV or exit 127;' \
        splash serve --model "$model" --port "$port" $SPLASH_DEFAULT_FLAGS $flags
    fi
    exec splash serve --model "$model" --port "$port" $SPLASH_DEFAULT_FLAGS $flags
  ) >>"$SPLASH_LOG" 2>&1 &
  pid=$!

  info "Запускаю splash ($slug) на порту $port, лог: $SPLASH_LOG"
  stack_log "splash_start slug=$slug port=$port pid=$pid model=$model setsid=$detached catalog_flags=${flags:-none}"

  if ! wait_ready "$port" "$pid" "$SPLASH_READY_TIMEOUT"; then
    # Три різні форми невдачі — розрізняємо їх, щоб не писати маркер з мертвим pid:
    # (a) процес ЖИВий, але не готовий — повільне завантаження: історична
    #     поведінка (best-effort маркер + die; таймер/gc прибере за простою);
    # (b) процес ПОМЕР, але порт обслуговує сервер — раса лончерів: вважати
    #     зовнішнім, маркер НЕ писати, rc 0;
    # (c) процес ПОМЕР і ніхто не слухає — краш: warn + rc 1 (без маркера).
    if kill -0 "$pid" 2>/dev/null; then
      warn "splash ($slug) не став готовим за ${SPLASH_READY_TIMEOUT}s — сервер, можливо, ще завантажує модель"
      # Best-effort ownership marker so timers/gc can clean it up once idle.
      marker_write "$port" "$pid" "$start_ts" "$model" \
        || warn "не вдалося записати маркер власності для процесу, що завантажується"
      die "splash ($slug) може ще завантажуватися; після простою його автоматично прибере \`pic gc\` або idle-таймер; перевірте через \`pic gc\` (лог: $SPLASH_LOG)"
    fi
    if splash_is_serving "$port"; then
      warn "наш splash-процес ($slug) помер, але порт $port обслуговує інший сервер (раса лончерів) — вважимо зовнішнім; маркер не пишемо"
      return 0
    fi
    warn "splash ($slug) помер під час завантаження — див. лог: $SPLASH_LOG"
    return 1
  fi

  # Our child may have died after /ready answered (e.g. another launcher's
  # server won the race): do not claim ownership via the marker.
  if ! kill -0 "$pid" 2>/dev/null; then
    warn "наш splash-процес помер під час очікування — сервер належить іншому лончеру; маркер не пишемо"
    return 0
  fi

  marker_write "$port" "$pid" "$start_ts" "$model" \
    || warn "не вдалося записати маркер власності — сервер запущено, але таймер/gc його не зупинять; зупиніть вручну (pgrep -fl 'splash serve')"
  info "splash ($slug) готовий: $(splash_url "$port" /v1/models)"
}

# --- Ensure --------------------------------------------------------------------

# ensure_splash <slug>
# Idempotent: validates the slug, and either confirms an already-listening
# server (no marker written — the server is not ours) or starts a fresh one.
ensure_splash() {
  local slug="$1" port expected model_on

  if ! port="$(catalog_get "$slug" 3)"; then
    die "Модель '$slug' не знайдена у каталозі"
  fi
  expected="$(catalog_get "$slug" 2)"

  if splash_is_serving "$port"; then
    model_on="$(splash_model_on_port "$port")" || model_on=""
    if [ -n "$model_on" ] && [ "$model_on" != "$expected" ]; then
      die "порт $port обслуговує іншу модель ($model_on); не втручаємось у чужий сервер"
    fi
    info "splash уже слухає порт $port"
    # Bounded readiness check (no pid — the server is not ours): /health is
    # up but the model may still be loading; configurable via env.
    local foreign_timeout="${SPLASH_FOREIGN_READY_TIMEOUT:-60}"
    if ! wait_ready "$port" "" "$foreign_timeout"; then
      die "порт слухає, але сервер не готовий за ${foreign_timeout}s (може ще завантажувати ваги моделі) — збільшьте SPLASH_FOREIGN_READY_TIMEOUT або спробуйте пізніше"
    fi
    return 0
  fi

  info "запускаю splash ($slug)…"
  splash_start "$slug"
}

# --- PID lookup ----------------------------------------------------------------

# splash_pid_of <port>
# Echoes the PID of the splash process on <port>, rc 0; rc 1 if unknown.
# Marker pid is verified with kill -0; with no marker pid, falls back to
# pgrep (the serve-PORT.json marker path is splash-internal — do NOT hardcode).
splash_pid_of() {
  local port="$1" pid

  pid="$(marker_get_field "$port" pid)"
  if [ -n "$pid" ]; then
    case "$pid" in
      ''|*[!0-9]*) return 1 ;;
    esac
    if kill -0 "$pid" 2>/dev/null; then
      printf '%s\n' "$pid"
      return 0
    fi
    # Marker pid is dead: report failure (no pgrep fallback by contract).
    return 1
  fi

  pid="$(pgrep -f "splash serve.*--port ${port}" | head -n 1)"
  if [ -n "$pid" ]; then
    printf '%s\n' "$pid"
    return 0
  fi
  return 1
}

# --- Stop ----------------------------------------------------------------------
#
# IMPORTANT: callers MUST verify that zero live sessions use this instance
# before calling stop_splash. The session check lives in lib/lifecycle.sh,
# not here (splash.sh must not depend on lifecycle.sh).

# stop_splash <slug> [pre_kill_fn]
# Gracefully stops OUR splash instance via the ownership marker.
# No marker → external server, no-op (rc 0). Dead pid → marker cleaned (rc 0).
# PID reuse detected → refuse to kill (rc 1). Success → SIGTERM + marker
# removed (rc 0).
#
# pre_kill_fn (optional): name of a function, called as "$pre_kill_fn" "$slug"
# after ALL guards passed, immediately before SIGTERM. Non-zero rc VETOES the
# stop (rc 1, marker preserved, server untouched). lib/lifecycle.sh passes its
# session gate here — a last-moment live-session re-check (TOCTOU mitigation);
# splash.sh itself knows nothing about sessions and must not source lifecycle.
stop_splash() {
  local slug="$1" pre_kill="${2:-}" port pid start_ts model lstart lstart_epoch waited

  port="$(catalog_get "$slug" 3)" || die "Модель '$slug' не знайдена у каталозі"
  # Batch marker read: ONE container launch for all fields instead of 3.
  local marker_all
  marker_all="$(marker_read_all "$port")"
  pid="$(printf '%s\n' "$marker_all" | sed -n 's/^pid=//p' | head -n 1)"
  start_ts="$(printf '%s\n' "$marker_all" | sed -n 's/^start_ts=//p' | head -n 1)"
  model="$(printf '%s\n' "$marker_all" | sed -n 's/^model=//p' | head -n 1)"

  if [ -z "$pid" ]; then
    stack_log "stop_splash slug=$slug port=$port: no marker — external server, no-op"
    info "маркера немає — сервер зовнішній (ручно запущений), не зупиняємо"
    return 0
  fi

  case "$pid" in
    ''|*[!0-9]*)
      stack_log "stop_splash slug=$slug port=$port: invalid pid '$pid' — marker removed, refused"
      warn "маркер для порту $port містить некоректний pid '$pid', маркер прибрано"
      marker_remove "$port"
      return 1
      ;;
  esac

  if ! kill -0 "$pid" 2>/dev/null; then
    marker_remove "$port"
    stack_log "stop_splash slug=$slug port=$port pid=$pid: process already dead — marker cleaned"
    info "процес уже завершився, маркер прибрано"
    return 0
  fi

  # PID-reuse guard: compare process start time (as epoch) against the marker
  # timestamp with a small tolerance window [start_ts-2, start_ts+10].
  lstart="$(ps -o lstart= -p "$pid" 2>/dev/null)"
  lstart_epoch=""
  if [ -n "$lstart" ]; then
    # BSD date (macOS) first, GNU date (Linux CI) as fallback: parse
    # "Wed Oct  1 12:34:56 2025" back to epoch seconds.
    lstart_epoch="$(date -j -f '%a %b %e %T %Y' "$lstart" +%s 2>/dev/null \
      || date -d "$lstart" +%s 2>/dev/null)"
  fi
  case "$lstart_epoch" in ''|*[!0-9]*) lstart_epoch="" ;; esac
  case "$start_ts" in ''|*[!0-9]*) start_ts="" ;; esac
  # Conversion failure or missing/invalid timestamp → treat as mismatch.
  if [ -z "$lstart_epoch" ] || [ -z "$start_ts" ] \
    || [ $((lstart_epoch - start_ts)) -lt -2 ] \
    || [ $((lstart_epoch - start_ts)) -gt 10 ]; then
    stack_log "stop_splash slug=$slug port=$port pid=$pid: PID-reuse guard mismatch — refused, marker kept"
    warn "процес $pid було перезапущено — час запуску не збігається; маркер НЕ видаляємо, сервер не чіпаємо"
    return 1
  fi

  # Veto-гейт (F4): остання перевірка сесій безпосередньо перед SIGTERM.
  # pre_kill_fn з lib/lifecycle.sh перераховує живі сесії в останній момент;
  # ненульовий rc (сесії є або docker недоступний) — відмова. Це стискає
  # TOCTOU-вікно між рахунком сесій і вбивством до затримки самого kill і
  # робить напрямок «docker підвис у критичну мить» безпечним (вектор:
  # краще лишити сервер, ніж убити під живою сесією).
  if [ -n "$pre_kill" ] && ! "$pre_kill" "$slug"; then
    stack_log "stop_splash slug=$slug port=$port pid=$pid: vetoed by ${pre_kill} — stop refused, marker kept"
    warn "фінальна перевірка сесій заборонила зупинку — сервер збережено (маркер не прибрано)"
    return 1
  fi

  if ! kill -TERM "$pid" 2>/dev/null; then
    stack_log "stop_splash slug=$slug port=$port pid=$pid: SIGTERM send failed"
    warn "не вдалося надіслати SIGTERM процесу pid=$pid"
    return 1
  fi
  stack_log "stop_splash slug=$slug port=$port pid=$pid model=$model: SIGTERM sent (graceful drain)"
  info "splash зупинено (SIGTERM, graceful drain): $model на порту $port"

  # Bounded wait for graceful exit: up to 30s, 1s poll on kill -0.
  waited=0
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge 30 ]; then
      warn "splash не встиг завершитись за 30s — маркер прибрано, процес може ще виконувати drain"
      break
    fi
    sleep 1
    waited=$((waited + 1))
  done

  if kill -0 "$pid" 2>/dev/null; then
    stack_log "stop_splash slug=$slug port=$port pid=$pid: not exited in 30s — marker removed, process may be draining"
  else
    stack_log "stop_splash slug=$slug port=$port pid=$pid: process exited — marker removed"
  fi
  marker_remove "$port"
  return 0
}