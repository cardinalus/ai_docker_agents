#!/usr/bin/env bash
# tests/run.sh — offline test harness for the agent stack libs.
# Run from the repo root:  bash tests/run.sh
# Exits non-zero if any assertion fails. All tests run against the mocks in
# tests/mock_docker.sh — no real docker/splash/curl/network is used.
# bash 3.2 compatible: no declare -A, no ${var,,}, no mapfile.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# catalog/models.conf — генерований артефакт (.gitignore; створює install.sh
# через catalog/generate-models.sh). На свіжому клоні harness бутстрапить його
# з fixture, щоб sourcing ланцюжка lib/ працював офлайн і детерміновано.
if [ ! -f "$ROOT/catalog/models.conf" ]; then
  bash "$ROOT/catalog/generate-models.sh" \
    --tsv "$ROOT/tests/fixtures/splash-models-sample.tsv" \
    --out "$ROOT/catalog/models.conf" >/dev/null 2>&1 \
    || { printf '❌ tests: bootstrap — не вдалося згенерувати catalog/models.conf\n' >&2; exit 1; }
fi

# Mock framework (no side effects until mock_setup is called).
. "$ROOT/tests/mock_docker.sh"
# Libraries under test. lifecycle.sh pulls in splash.sh -> common.sh and
# catalog/models.conf through its own sourcing chain.
. "$ROOT/lib/lifecycle.sh"
# Shared launcher front-end (pic/pid): pulls its own deps through guards.
. "$ROOT/lib/launcher.sh"

# --- Assertion helpers --------------------------------------------------------

PASSED=0
FAILED=0
FAILED_NAMES=""

_assert_fail() {
  FAILED=$((FAILED + 1))
  FAILED_NAMES="${FAILED_NAMES:+$FAILED_NAMES, }$3"
  printf '  ✗ %s\n' "$3" >&2
  printf '    очікувалось: %s\n    отримано:     %s\n' "$2" "$1" >&2
}

# assert_eq <actual> <expected> <name>
assert_eq() {
  if [ "$1" = "$2" ]; then
    PASSED=$((PASSED + 1))
  else
    _assert_fail "$1" "$2" "$3"
  fi
}

# assert_rc <rc> <expected> <name>
assert_rc() {
  if [ "$1" = "$2" ]; then
    PASSED=$((PASSED + 1))
  else
    _assert_fail "$1" "$2" "$3"
  fi
}

# assert_contains <haystack> <needle> <name>
assert_contains() {
  case "$1" in
    *"$2"*) PASSED=$((PASSED + 1)) ;;
    *) _assert_fail "$1" "*$2*" "$3" ;;
  esac
}

# file_perms <path> — prints octal perms; GNU stat first, BSD fallback.
file_perms() {
  stat -c '%a' "$1" 2>/dev/null && return 0
  stat -f '%Lp' "$1"
}

# pid_start_ts <pid> — epoch seconds matching the process start time, so the
# PID-reuse guard in stop_splash (ps lstart vs marker start_ts) sees equal
# timestamps. If ps is unavailable the guard is skipped by stop_splash itself
# (empty lstart), so ts_now is a safe fallback.
pid_start_ts() {
  _pid="$1"
  _lstart="$(ps -o lstart= -p "$_pid" 2>/dev/null)" || _lstart=""
  if [ -z "$_lstart" ]; then
    ts_now
    return 0
  fi
  date -d "$_lstart" +%s 2>/dev/null && return 0
  date -j -f '%a %b %e %T %Y' "$_lstart" +%s 2>/dev/null
}

# start_mock_splash <port> — launches the mock splash stub in the background
# and echoes its PID; waits until the stub wrote its pid file.
start_mock_splash() {
  _port="$1"
  splash serve --model "mock-model:latest" --port "$_port" \
    --activations auto >/dev/null 2>&1 &
  _sp=$!
  _i=0
  while [ ! -f "$MOCK_DIR/splash-$_port.pid" ] && [ "$_i" -lt 40 ]; do
    sleep 0.05
    _i=$((_i + 1))
  done
  printf '%s' "$_sp"
}

# wait_for_term — polls kills.log until the TERM line for <port> shows up
# (the stub's trap writes it asynchronously after SIGTERM).
wait_for_term() {
  _i=0
  while ! grep -q "^TERM $1 " "$MOCK_DIR/kills.log" 2>/dev/null \
    && [ "$_i" -lt 40 ]; do
    sleep 0.05
    _i=$((_i + 1))
  done
}

# reset_state — kills leftover mock-splash processes (waiting for reaping so
# their TERM trap finished writing kills.log), then resets mutable state.
reset_state() {
  _pf=""
  for _pf in "$MOCK_DIR"/splash-*.pid; do
    [ -f "$_pf" ] || continue
    _p="$(cat "$_pf" 2>/dev/null)" || _p=""
    if [ -n "$_p" ]; then
      kill -TERM "$_p" 2>/dev/null || true
      # The stub is NOT a child of this shell (start_mock_splash runs inside
      # a command substitution), so `wait` cannot reap it — poll until the
      # process is gone so its TERM trap finished writing kills.log before
      # we truncate it below (otherwise stale TERM lines leak into the next
      # test).
      _j=0
      while kill -0 "$_p" 2>/dev/null && [ "$_j" -lt 100 ]; do
        sleep 0.05
        _j=$((_j + 1))
      done
    fi
  done
  rm -f "$MOCK_DIR"/splash-*.pid "$MOCK_DIR"/shared/splash-*.owner "$MOCK_DIR"/READY \
    "$MOCK_DIR"/detach-diag.txt "$MOCK_DIR"/detach-args.txt
  : > "$MOCK_DIR/kills.log"
  : > "$MOCK_DIR/volumes-rm.log"
  : > "$MOCK_DIR/run-count.log"
  # Форензік-лог рішень (F3) — обрізаємо між тестами (TMPDIR ізольований у main()).
  : > "${TMPDIR:-/tmp}/splash-stack.log" 2>/dev/null || true
  # Відновлюємо README-фікстуру для мокованого curl (тест снапшот-фолбеку
  # може її вилучати/замінювати; решта тестів покладається на її наявність).
  cp "$ROOT/tests/fixtures/splash-readme-sample.md" "$MOCK_DIR/curl_readme.md"
  mock_clear_sessions
  mock_set_health ok
  mock_set_ready no
}

# --- install/uninstall sandbox --------------------------------------------------

# mk_sandbox_home — створює фейковий $HOME (з .zshrc) для тестів
# install.sh/uninstall.sh і реєструє EXIT-trap, ланцюжком до mock_teardown.
# Використовувати ЛИШЕ в тестах 17–18 (жоден інший тест не залежить від HOME).
SBX_HOME=""
_sbx_trap_done=0
mk_sandbox_home() {
  if [ -n "$SBX_HOME" ]; then
    rm -rf "$SBX_HOME"
  fi
  SBX_HOME="$(mktemp -d)"
  touch "$SBX_HOME/.zshrc"
  if [ "$_sbx_trap_done" -eq 0 ]; then
    trap 'mock_teardown; if [ -n "$SBX_HOME" ]; then rm -rf "$SBX_HOME"; fi' EXIT
    _sbx_trap_done=1
  fi
}

# --- Tests --------------------------------------------------------------------

# 1. catalog_get field access and missing-slug behaviour.
test_catalog_get() {
  local out rc

  out="$(catalog_get qwen4 2)"; rc=$?
  assert_rc "$rc" 0 "catalog_get qwen4 2: rc 0"
  assert_eq "$out" "unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M" \
    "catalog_get qwen4 2 == unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M"

  out="$(catalog_get qwen4 3)"; rc=$?
  assert_rc "$rc" 0 "catalog_get qwen4 3: rc 0"
  assert_eq "$out" "8000" "catalog_get qwen4 3 == 8000"

  out="$(catalog_get nosuch 2 2>/dev/null)"; rc=$?
  assert_rc "$rc" 1 "catalog_get nosuch 2: rc 1"
}

# 2. catalog_validate on the real catalog and on a broken one.
test_catalog_validate() {
  local rc

  catalog_validate >/dev/null 2>&1; rc=$?
  assert_rc "$rc" 0 "catalog_validate справжного каталогу: rc 0"

  # Broken catalog: duplicate port 8000 injected in a subshell so the
  # parent's MODELS_CATALOG stays untouched.
  (
    MODELS_CATALOG[1]="qwen4dup|unsloth/Dup-GGUF:UD-Q4_K_M|8000|--activations auto|дубль"
    catalog_validate >/dev/null 2>&1
  )
  rc=$?; assert_rc "$rc" 1 "catalog_validate з дубльованим портом: rc 1"
}

# 3. parse_env_file: hard parsing, deny-list, output perms.
test_parse_env_file() {
  local src dst out rc perms

  src="$MOCK_DIR/test.env"
  dst="$MOCK_DIR/secrets.out"
  cat > "$src" <<'EOF'
# Секретний файл (коментар)
GOOD_KEY=good_value

BAD KEY=oops
PATH=/tmp/evil
EOF

  parse_env_file "$src" "$dst" 2>/dev/null; rc=$?
  assert_rc "$rc" 0 "parse_env_file: rc 0"

  out="$(cat "$dst")"
  assert_eq "$out" "GOOD_KEY=good_value" \
    "parse_env_file: у виході лише валідні ключі"

  perms="$(file_perms "$dst")"
  assert_eq "$perms" "600" "parse_env_file: права доступу 600"
}

# 4. env_file_flag: flag emitted only for a non-empty secrets file.
test_env_file_flag() {
  local f out

  f="$MOCK_DIR/secret.env"
  printf 'GOOD_KEY=good_value\n' > "$f"
  out="$(env_file_flag "$f")"
  assert_eq "$out" "--env-file $f" \
    "env_file_flag: непорожній файл -> --env-file"

  : > "$MOCK_DIR/empty.env"
  out="$(env_file_flag "$MOCK_DIR/empty.env")"
  assert_eq "$out" "" "env_file_flag: порожній файл -> порожньо"

  out="$(env_file_flag "$MOCK_DIR/missing.env")"
  assert_eq "$out" "" "env_file_flag: відсутній файл -> порожньо"
}

# 5. Marker round-trip through the mocked docker (write/read/remove).
test_marker_roundtrip() {
  local v rc

  mock_write_marker 8000 4242 1000 "mock-model:latest"

  v="$(marker_get_field 8000 pid)"
  assert_eq "$v" "4242" "marker_get_field 8000 pid == 4242"

  v="$(marker_get_field 8000 model)"
  assert_eq "$v" "mock-model:latest" \
    "marker_get_field 8000 model == mock-model:latest"

  marker_remove 8000; rc=$?
  assert_rc "$rc" 0 "marker_remove 8000: rc 0"

  v="$(marker_get_field 8000 pid)"
  assert_eq "$v" "" "після marker_remove маркер порожній"
}

# 6. session_count counts mock docker containers per slug.
test_session_count() {
  local n

  n="$(session_count qwen4)"
  assert_eq "$n" "0" "session_count без сесій: 0"

  mock_add_session qwen4
  mock_add_session qwen4
  n="$(session_count qwen4)"
  assert_eq "$n" "2" "session_count qwen4 після двох сесій: 2"

  n="$(session_count qwen36)"
  assert_eq "$n" "0" "session_count qwen36 (інші сесії): 0"

  # Daemon-like validation: a non-label filter name must be rejected
  # (this is the C1-class bug the old mock silently accepted).
  docker ps -q --filter "agent-session=true" >/dev/null 2>&1
  assert_rc $? 1 "mock-демон відкидає невалідне ім'я фільтра"
}

# 7. timer_check no-stop paths: live session, and no marker.
test_timer_check_no_stop() {
  local rc

  # (а) live session + marker -> do not shut down.
  mock_add_session qwen4
  mock_write_marker 8000 999999 1000 "mock-model:latest"
  timer_check qwen4 >/dev/null 2>&1; rc=$?
  assert_rc "$rc" 0 "timer_check з живою сесією: rc 0"
  assert_eq "$(mock_kills_log)" "" \
    "timer_check з живою сесією: kills.log залишається порожнім"

  # (б) no sessions and NO marker -> external server, leave it alone.
  mock_clear_sessions
  marker_remove 8000
  timer_check qwen4 >/dev/null 2>&1; rc=$?
  assert_rc "$rc" 0 "timer_check без маркера: rc 0"
  assert_eq "$(mock_kills_log)" "" \
    "timer_check без маркера: kills.log залишається порожнім"
}

# 8. timer_check stop path: real mock-splash process gets SIGTERM.
test_timer_check_stop() {
  local sp_pid ts v

  sp_pid="$(start_mock_splash 8000)"
  ts="$(pid_start_ts "$sp_pid")"
  mock_write_marker 8000 "$sp_pid" "$ts" "mock-model:latest"
  mock_clear_sessions

  timer_check qwen4 >/dev/null 2>&1

  wait_for_term 8000
  grep -q "^TERM 8000 " "$MOCK_DIR/kills.log"
  assert_rc $? 0 "timer_check: у kills.log з'явився запис TERM"

  wait "$sp_pid" 2>/dev/null || true

  v="$(marker_get_field 8000 pid)"
  assert_eq "$v" "" "timer_check: маркер видалено після зупинки"
}

# 9. stop_splash with no marker: external-server no-op.
test_stop_splash_no_marker() {
  local out rc

  out="$(stop_splash qwen4 2>&1)"; rc=$?
  assert_rc "$rc" 0 "stop_splash без маркера: rc 0"
  assert_contains "$out" "зовнішній" \
    "stop_splash без маркера: повідомлення про зовнішній сервер"
  assert_eq "$(mock_kills_log)" "" \
    "stop_splash без маркера: kills.log порожній"
}

# _pid_lstart_epoch <pid> — ps lstart -> epoch, same dual conversion the
# stop_splash guard uses (BSD date -j -f first, GNU date -d fallback).
# rc 1 when ps/lstart is unavailable or neither date can parse it.
_pid_lstart_epoch() {
  _ls="$(ps -o lstart= -p "$1" 2>/dev/null)" || _ls=""
  [ -n "$_ls" ] || return 1
  date -j -f '%a %b %e %T %Y' "$_ls" +%s 2>/dev/null \
    || date -d "$_ls" +%s 2>/dev/null
}

# PID-reuse guard: marker start_ts must match the live process's lstart epoch
# within [start_ts-2, start_ts+10]; on mismatch stop_splash must refuse to
# kill and KEEP the marker.
test_stop_splash_pid_guard() {
  local pid pid2 rc lstart_epoch

  # Case ACCEPT: marker start_ts == process lstart -> guard passes, SIGTERM sent.
  sleep 30 &
  pid=$!
  if ! lstart_epoch="$(_pid_lstart_epoch "$pid")"; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    printf '  ! пропускаю: ps lstart не вдалося розпарсити (ні BSD, ні GNU date)\n' >&2
    return 0
  fi
  mock_write_marker 8000 "$pid" "$lstart_epoch" "mock-model:latest"
  stop_splash qwen4 >/dev/null 2>&1; rc=$?
  assert_rc "$rc" 0 "stop_splash pid-guard: збіг lstart == start_ts -> rc 0"
  # A plain `sleep` has no TERM trap and logs nothing to kills.log, so prove
  # the SIGTERM by the process' death (stop_splash waits for it to exit).
  wait "$pid" 2>/dev/null
  if kill -0 "$pid" 2>/dev/null; then
    _assert_fail "alive" "dead" "stop_splash pid-guard: SIGTERM надіслано dummy-процесу"
  else
    PASSED=$((PASSED + 1))
  fi

  # Case REJECT: process started 60s AFTER the recorded start_ts (simulates
  # PID reuse) -> guard must refuse (rc 1) and keep the marker.
  sleep 30 &
  pid2=$!
  mock_write_marker 8000 "$pid2" "$((lstart_epoch + 60))" "mock-model:latest"
  stop_splash qwen4 >/dev/null 2>&1; rc=$?
  assert_rc "$rc" 1 "stop_splash pid-guard: перезапуск pid -> rc 1"
  assert_eq "$(marker_get_field 8000 pid)" "$pid2" \
    "stop_splash pid-guard: маркер НЕ видалено при незбігу"
  assert_eq "$(mock_kills_log)" "" \
    "stop_splash pid-guard: kills.log порожній (SIGTERM не надіслано)"

  # Cleanup both dummies (first may already be dead).
  kill "$pid2" 2>/dev/null || true
  wait "$pid2" 2>/dev/null || true
}

# wait_ready must bail out immediately (rc 1) when the given pid dies,
# instead of burning the full timeout.
test_wait_ready_bails_on_dead_pid() {
  local dp start end rc elapsed

  sleep 0.3 &
  dp=$!
  sleep 0.6  # make sure it is dead before polling starts
  wait "$dp" 2>/dev/null

  # The pid check is FIRST in wait_ready's loop, so a dead pid returns 1
  # regardless of the mocked curl/serving status.
  start=$(date +%s)
  wait_ready 59999 "$dp" 60; rc=$?
  end=$(date +%s)
  assert_rc "$rc" 1 "wait_ready: мертвий pid -> rc 1"
  elapsed=$((end - start))
  if [ "$elapsed" -le 5 ]; then
    PASSED=$((PASSED + 1))
  else
    _assert_fail "$elapsed" "<= 5" "wait_ready: вийшов одразу, не чекаючи 60s"
  fi
}

# 10. splash_gc: stops an orphaned server; leaves marker-less state alone.
test_splash_gc() {
  local sp_pid ts rc v

  # (а) no markers anywhere -> nothing touched.
  splash_gc >/dev/null 2>&1; rc=$?
  assert_rc "$rc" 0 "splash_gc без маркерів: rc 0"
  assert_eq "$(mock_kills_log)" "" \
    "splash_gc без маркерів: kills.log порожній"

  # (б) marker + live mock-splash pid + zero sessions -> stopped.
  sp_pid="$(start_mock_splash 8000)"
  ts="$(pid_start_ts "$sp_pid")"
  mock_write_marker 8000 "$sp_pid" "$ts" "mock-model:latest"
  mock_clear_sessions

  splash_gc >/dev/null 2>&1; rc=$?
  assert_rc "$rc" 0 "splash_gc: rc 0"

  wait_for_term 8000
  grep -q "^TERM 8000 " "$MOCK_DIR/kills.log"
  assert_rc $? 0 "splash_gc: процес зупинено (TERM у kills.log)"

  wait "$sp_pid" 2>/dev/null || true

  v="$(marker_get_field 8000 pid)"
  assert_eq "$v" "" "splash_gc: маркер видалено"
}

# 11. session_count returns the -1 sentinel when the docker query fails.
test_session_count_fail() {
  local n rc

  export MOCK_DOCKER_PS_FAIL=1
  n="$(session_count qwen4)"; rc=$?
  unset MOCK_DOCKER_PS_FAIL
  assert_rc "$rc" 0 "session_count при збої ps: rc 0 (sentinel, не помилка)"
  assert_eq "$n" "-1" "session_count при збої ps: друкує -1"
}

# 12. timer_check aborts (non-zero rc, no kill) when session state is unknown.
test_timer_check_unknown_state_abort() {
  local sp_pid ts rc

  export MOCK_DOCKER_PS_FAIL=1
  sp_pid="$(start_mock_splash 8000)"
  ts="$(pid_start_ts "$sp_pid")"
  mock_write_marker 8000 "$sp_pid" "$ts" "mock-model:latest"
  timer_check qwen4 >/dev/null 2>&1; rc=$?
  unset MOCK_DOCKER_PS_FAIL
  assert_rc "$rc" 1 "timer_check при невідомому стані: ненульовий rc"
  assert_eq "$(mock_kills_log)" "" \
    "timer_check при невідомому стані: kill не виконувався"
}

# 13. splash_gc aborts (marker kept, no kill) when session state is unknown.
test_gc_unknown_state_abort() {
  local sp_pid ts rc v

  export MOCK_DOCKER_PS_FAIL=1
  sp_pid="$(start_mock_splash 8000)"
  ts="$(pid_start_ts "$sp_pid")"
  mock_write_marker 8000 "$sp_pid" "$ts" "mock-model:latest"
  splash_gc >/dev/null 2>&1; rc=$?
  unset MOCK_DOCKER_PS_FAIL
  assert_rc "$rc" 0 "splash_gc при невідомому стані: rc 0 (скасовано, не помилка)"
  assert_eq "$(mock_kills_log)" "" \
    "splash_gc при невідомому стані: kill не виконувався"
  v="$(marker_get_field 8000 pid)"
  assert_eq "$v" "$sp_pid" "splash_gc при невідомому стані: маркер НЕ видалено"
}

# 14. Static check: helper containers chown the volume to uid 1000 (node).
test_helper_chown() {
  local c

  grep -q "chown -R 1000:1000" "$ROOT/agents/pi/seed-state.sh"
  assert_rc $? 0 "seed-state.sh: присутній chown -R 1000:1000"
  c="$(grep -c "chown -R 1000:1000" "$ROOT/agents/pi/pid.sh")"
  [ "$c" -ge 2 ]
  assert_rc $? 0 "pid.sh: обидві writer-команди мають chown -R 1000:1000 (знайдено $c >= 2)"
}

# 17. Round-trip install.sh -> uninstall.sh у пісочному HOME: лончери,
#     .env (мод 600), запис PATH у .zshrc, повне видалення + бекап.
#     Docker-демон «ламаний» (MOCK_DOCKER_NO_DAEMON=1) — файловий режим.
test_install_uninstall_roundtrip() {
  local rc perms

  mk_sandbox_home
  # Власний skill користувача — мусить пережити і install, і uninstall.
  mkdir -p "$SBX_HOME/.claude/skills/my-own-skill"
  printf -- '---\nname: my-own-skill\n---\n' > "$SBX_HOME/.claude/skills/my-own-skill/SKILL.md"
  INSTALL_DOCKER_TIMEOUT_SEC=2 MOCK_DOCKER_NO_DAEMON=1 HOME="$SBX_HOME" \
    bash "$ROOT/install.sh" --agent both --skip-image-build \
    >"$MOCK_DIR/install.log" 2>&1 </dev/null
  rc=$?
  assert_rc "$rc" 0 "install.sh (демон недоступний): rc 0"

  if [ -x "$SBX_HOME/.local/bin/pic" ] && [ -x "$SBX_HOME/.local/bin/pid" ]; then
    PASSED=$((PASSED + 1))
  else
    _assert_fail "відсутні" "-x" "лончери pic/pid встановлено та виконувані"
  fi
  if [ -d "$SBX_HOME/.local/share/claude-agent-stack/lib" ]; then
    PASSED=$((PASSED + 1))
  else
    _assert_fail "відсутній" "каталог" "stack lib/ скопійовано"
  fi
  # Атомарна заміна (staging): після успішного install лишки .stage.*/.old
  # відсутні (фаза 3 прибрала бек-апи, EXIT-trap — stage).
  local stack="$SBX_HOME/.local/share/claude-agent-stack"
  if ls -d "$stack"/.stage.* "$stack"/.lib.old "$stack"/.catalog.old \
      "$stack"/.agents.old >/dev/null 2>&1; then
    _assert_fail "лишки staging" "чисто" \
      "після install лишки .stage.*/.old відсутні"
  else
    PASSED=$((PASSED + 1))
  fi
  # .env створюється у stack-каталозі (не у корені HOME) — мод 600.
  perms="$(file_perms "$SBX_HOME/.local/share/claude-agent-stack/.env" 2>/dev/null)" || perms=""
  assert_eq "$perms" "600" ".env створено з правами 600"
  grep -q "agent-stack PATH" "$SBX_HOME/.zshrc"
  assert_rc $? 0 "маркер PATH додано до .zshrc"
  # statusLine (⚡ tok/s) — merge у ~/.claude/settings.json потрібен node;
  # без нього install.sh лише попереджає, тож асерція обмежена наявністю node.
  if command -v node >/dev/null 2>&1; then
    grep -q "speed-statusline" "$SBX_HOME/.claude/settings.json" 2>/dev/null
    assert_rc $? 0 "statusLine додано до ~/.claude/settings.json"
  fi
  # Host-skills: install більше НЕ пише скіли на хост (лише у томи); чужий — цілий.
  [ ! -e "$SBX_HOME/.claude/skills/testing" ]
  assert_rc $? 0 "host-skill testing НЕ встановлено на хост"
  [ ! -e "$SBX_HOME/.claude/skills/.agent-stack-skills" ]
  assert_rc $? 0 "маніфест .agent-stack-skills НЕ створено install'ом"
  [ -f "$SBX_HOME/.claude/skills/my-own-skill/SKILL.md" ]
  assert_rc $? 0 "власний skill користувача не чіпкий install'ом"
  # Legacy host-skills (з попередніх інсталяцій): uninstall §4b видаляє лише маніфестні.
  mkdir -p "$SBX_HOME/.claude/skills/testing"
  printf -- '---\nname: testing\n---\n' > "$SBX_HOME/.claude/skills/testing/SKILL.md"
  printf '# legacy manifest\ntesting\n' > "$SBX_HOME/.claude/skills/.agent-stack-skills"

  HOME="$SBX_HOME" bash "$ROOT/uninstall.sh" --agent both --yes \
    >"$MOCK_DIR/uninstall.log" 2>&1
  rc=$?
  assert_rc "$rc" 0 "uninstall.sh --agent both --yes: rc 0"

  if [ ! -e "$SBX_HOME/.local/bin/pic" ] && [ ! -e "$SBX_HOME/.local/bin/pid" ]; then
    PASSED=$((PASSED + 1))
  else
    _assert_fail "лишились" "видалені" "лончери видалено"
  fi
  if [ ! -d "$SBX_HOME/.local/share/claude-agent-stack" ]; then
    PASSED=$((PASSED + 1))
  else
    _assert_fail "лишився" "видалений" "stack-каталог видалено"
  fi
  ! grep -q "agent-stack PATH" "$SBX_HOME/.zshrc"
  assert_rc $? 0 "маркер PATH вилучено з .zshrc"
  if [ -f "$SBX_HOME/.zshrc.bak-agent-stack" ]; then
    PASSED=$((PASSED + 1))
  else
    _assert_fail "відсутній" "бекап" "бекап .zshrc створено"
  fi
  # statusLine: uninstall вилучає ЛИШЕ свій запис (surgical key removal).
  if command -v node >/dev/null 2>&1 && [ -f "$SBX_HOME/.claude/settings.json" ]; then
    ! grep -q "speed-statusline" "$SBX_HOME/.claude/settings.json"
    assert_rc $? 0 "запис statusLine вилучено після uninstall"
  fi
  # Legacy host-skills: uninstall видаляє ЛИШЕ skills з маніфесту стеку.
  [ ! -d "$SBX_HOME/.claude/skills/testing" ]
  assert_rc $? 0 "legacy host-skill testing вилучено після uninstall"
  [ ! -f "$SBX_HOME/.claude/skills/.agent-stack-skills" ]
  assert_rc $? 0 "маніфест skills вилучено після uninstall"
  [ -f "$SBX_HOME/.claude/skills/my-own-skill/SKILL.md" ]
  assert_rc $? 0 "власний skill користувача лишився після uninstall"
}

# 18. Регресія скопу --purge-volumes: --agent claude видаляє ЛИШЕ
#     claude-agent-state; --agent both — усі три томи (за логом mock-docker).
test_purge_scoping() {
  local rc log="$MOCK_DIR/volumes-rm.log"

  mk_sandbox_home
  INSTALL_DOCKER_TIMEOUT_SEC=2 MOCK_DOCKER_NO_DAEMON=1 HOME="$SBX_HOME" \
    bash "$ROOT/install.sh" --agent both --skip-image-build \
    >"$MOCK_DIR/install.log" 2>&1 </dev/null
  assert_rc $? 0 "purge-scoping: попередній install: rc 0"
  : > "$log"

  HOME="$SBX_HOME" bash "$ROOT/uninstall.sh" --agent claude --purge-volumes --yes \
    >"$MOCK_DIR/uninstall.log" 2>&1
  rc=$?
  assert_rc "$rc" 0 "uninstall --agent claude --purge-volumes: rc 0"
  grep -qxF "claude-agent-state" "$log"
  assert_rc $? 0 "claude-скоуп: claude-agent-state витягнуто"
  ! grep -qxF "pi-agent-state" "$log"
  assert_rc $? 0 "claude-скоуп: pi-agent-state НЕ зачеплено"
  ! grep -qxF "agent-shared" "$log"
  assert_rc $? 0 "claude-скоуп: agent-shared НЕ зачеплено"

  : > "$log"
  HOME="$SBX_HOME" bash "$ROOT/uninstall.sh" --agent both --purge-volumes --yes \
    >"$MOCK_DIR/uninstall.log" 2>&1
  rc=$?
  assert_rc "$rc" 0 "uninstall --agent both --purge-volumes: rc 0"
  grep -qxF "claude-agent-state" "$log"
  assert_rc $? 0 "both-скоуп: claude-agent-state у лозі"
  grep -qxF "pi-agent-state" "$log"
  assert_rc $? 0 "both-скоуп: pi-agent-state у лозі"
  grep -qxF "agent-shared" "$log"
  assert_rc $? 0 "both-скоуп: agent-shared у лозі"
}

# 19. Регресія batch-read: ОДИН docker-run на marker_read_all, усі поля.
test_marker_read_all() {
  local out n

  mock_write_marker 8000 4242 1000 "qwen4"
  : > "$MOCK_DIR/run-count.log"
  out="$(marker_read_all 8000)"

  assert_contains "$out" "pid=4242" "marker_read_all: pid=4242"
  assert_contains "$out" "start_ts=1000" "marker_read_all: start_ts=1000"
  assert_contains "$out" "model=qwen4" "marker_read_all: model=qwen4"

  n="$(grep -c '^run$' "$MOCK_DIR/run-count.log" 2>/dev/null)" || n="?"
  assert_eq "$n" "1" "marker_read_all: рівно один запуск docker run"
}

# 20. seed-state.sh --dry-run: rc 0, план містить chown і models.json,
#     هیچого не виконує (docker-викликів не додається).
test_seed_dry_run() {
  local out rc before

  before="$(cat "$MOCK_DIR/run-count.log" 2>/dev/null)" || before=""
  out="$(bash "$ROOT/agents/pi/seed-state.sh" --dry-run 2>&1)"
  rc=$?
  assert_rc "$rc" 0 "seed-state.sh --dry-run: rc 0"
  assert_contains "$out" "chown" "dry-run: у плані є chown"
  assert_contains "$out" "models.json" "dry-run: у плані є models.json"
  assert_contains "$out" "agents/shared/skills" "dry-run: skills сіються зі shared-каталогу"
  assert_contains "$out" "/skills-src:ro" "dry-run: skills mount /skills-src:ro"
  assert_contains "$out" "reviewer" "dry-run: legacy reviewer прибирається"
  after="$(cat "$MOCK_DIR/run-count.log" 2>/dev/null)" || after=""
  assert_eq "$after" "$before" "dry-run: жодного docker-виклику"
}

# 23. packages.txt — живе джерело для "packages" у settings.json: лише
#     піновані npm-записи; pid.sh і seed-state.sh парсять саме його;
#     AGENTS.md містить гібридне правило делегування.
test_pi_packages_declaration() {
  local pkgs out rc

  pkgs="$(grep -v '^#' "$ROOT/agents/pi/plugins/packages.txt" | grep -v '^$')"
  assert_contains "$pkgs" "npm:@tintinweb/pi-subagents@0.27.0" "packages.txt: пінована версія pi-subagents"
  grep -qE '^npm:.+@[0-9]' "$ROOT/agents/pi/plugins/packages.txt"
  assert_rc $? 0 "packages.txt: кожен запис має точний пін версії"
  ! grep -q '^npm:[^@]*$' "$ROOT/agents/pi/plugins/packages.txt"
  assert_rc $? 0 "packages.txt: немає записів без піну (напр. @latest)"
  grep -q 'plugins/packages.txt' "$ROOT/agents/pi/pid.sh"
  assert_rc $? 0 "pid.sh: читає plugins/packages.txt для packages"
  grep -q '"packages": %s' "$ROOT/agents/pi/pid.sh"
  assert_rc $? 0 "pid.sh: генерує \"packages\" у settings.json"
  grep -q '__PACKAGES_JSON__' "$ROOT/agents/pi/seed-state.sh"
  assert_rc $? 0 "seed-state.sh: підставляє packages у дефолтний settings.json"
  out="$(bash "$ROOT/agents/pi/seed-state.sh" --dry-run 2>&1)"
  rc=$?
  assert_rc "$rc" 0 "packages: seed-state --dry-run rc 0"
  assert_contains "$out" '"packages": ["npm:@tintinweb/pi-subagents@0.27.0"]' "packages: dry-run містить піновану декларацію"
  assert_contains "$(cat "$ROOT/agents/pi/plugins/AGENTS.md")" "лише коли інструмент" "AGENTS.md: делегування лише за наявності Agent"
  if grep -q 'Zero Direct Execution' "$ROOT/agents/pi/plugins/AGENTS.md"; then
    _assert_fail "present" "absent" "AGENTS.md: прибрано Zero Direct Execution"
  else
    PASSED=$((PASSED + 1))
  fi
}

# 24. update-agent-stack.sh: застосовує пакети pi у томі (pi install через
#     образ, фолбек — наступний pid), перевіряє AGENTS.md/пакети, без rebuild.
test_update_agent_stack() {
  local upd="$ROOT/update-agent-stack.sh"
  [ -f "$upd" ] || { _assert_fail "absent" "present" "update-agent-stack.sh: файл існує"; return; }
  PASSED=$((PASSED + 1))
  grep -q 'pi-agent install' "$upd"
  assert_rc $? 0 "update: pi install у том pi-agent-state"
  grep -q 'docker image inspect pi-agent' "$upd"
  assert_rc $? 0 "update: фолбек, якщо образу pi-agent немає"
  grep -q 'plugins/packages.txt' "$upd"
  assert_rc $? 0 "update: читає installed plugins/packages.txt"
  grep -q 'md5sum /s/agent/AGENTS.md' "$upd"
  assert_rc $? 0 "update: перевіряє синхронізацію AGENTS.md у томі"
  grep -q 'project-agents.ts' "$upd"
  assert_rc $? 0 "update: перевіряє наявність project-agents.ts у томі"
  grep -q -- '--skip-image-build' "$upd"
  assert_rc $? 0 "update: образ не перебудовується"
  grep -q 'packages_json' "$upd"
  assert_rc $? 0 "update: перевіряє packages_json у pid.sh"
}

# 21. Сідинг дефолтних skills Claude Code: dry-run будує план (skills + chown)
#     і не робить жодного docker-виклику.
test_seed_claude_dry_run() {
  local out rc before after

  before="$(cat "$MOCK_DIR/run-count.log" 2>/dev/null)" || before=""
  out="$(bash "$ROOT/agents/claude/seed-claude-state.sh" --dry-run 2>&1)"
  rc=$?
  assert_rc "$rc" 0 "seed-claude-state.sh --dry-run: rc 0"
  assert_contains "$out" "skills" "claude dry-run: у плані є skills"
  assert_contains "$out" "agents/shared/skills" "claude dry-run: skills зі shared-каталогу"
  assert_contains "$out" "/skills-src:ro" "claude dry-run: skills mount /skills-src:ro"
  assert_contains "$out" "chown" "claude dry-run: у плані є chown"
  assert_contains "$out" "claude-agent-state" "claude dry-run: правильний том"
  # Глобальні правила: AGENTS.md пакета сіється як CLAUDE.md (copy-if-absent).
  assert_contains "$out" "AGENTS.md" "claude dry-run: у плані є AGENTS.md"
  assert_contains "$out" "CLAUDE.md" "claude dry-run: ціль — CLAUDE.md"
  # Safety-hooks + settings: copy-if-absent у том (для --settings у pic).
  assert_contains "$out" "hooks" "claude dry-run: у плані є hooks"
  assert_contains "$out" "agent-stack-settings.json" "claude dry-run: є agent-stack-settings.json"
  after="$(cat "$MOCK_DIR/run-count.log" 2>/dev/null)" || after=""
  assert_eq "$after" "$before" "claude dry-run: жодного docker-виклику"
}

# 22. generate-models.sh: чиста генерація з TSV — похідні slug, порти від 8000,
#     note=назва, дедуплікація по model_id, невалідні id, унікалізація slug.
test_generate_models_pure() {
  local tsv out rc body n
  tsv="$MOCK_DIR/gen.tsv"
  out="$MOCK_DIR/gen.conf"

  printf 'Qwen4\tunsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M\tmlx/one\n' > "$tsv"
  printf 'Qwen3.6 35B-A3B\tunsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M\tmlx/two\n' >> "$tsv"
  # Конфлікт похідного slug із першою моделлю -> суфікс -2.
  printf 'Qwen4!\ttest/Dup-Slug-GGUF:Q4\tmlx/three\n' >> "$tsv"
  # Дубль model_id -> має бути пропущений.
  printf 'Qwen4 Alt\tunsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M\tmlx/four\n' >> "$tsv"
  # Невалідний model_id (символ injection) -> має бути пропущений.
  printf 'Evil model\tno/such|id\tmlx/five\n' >> "$tsv"

  bash "$ROOT/catalog/generate-models.sh" --tsv "$tsv" --out "$out" \
    >"$MOCK_DIR/gen.log" 2>&1
  rc=$?
  assert_rc "$rc" 0 "generate-models (чиста): rc 0"

  body="$(cat "$out")"
  assert_contains "$body" '"qwen4|unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M|8000|--kv-format nvfp4|Qwen4"' \
    "generate-models: slug qwen4, порт 8000, note=назва, flags: засіяно --kv-format nvfp4"
  assert_contains "$body" '"qwen36-35b-a3b|unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M|8001||Qwen3.6 35B-A3B"' \
    "generate-models: 'Qwen3.6 35B-A3B' -> qwen36-35b-a3b, порт 8001"
  assert_contains "$body" '"qwen4-2|test/Dup-Slug-GGUF:Q4|8002||Qwen4!"' \
    "generate-models: конфлікт slug -> qwen4-2 (унікалізація)"
  n="$(grep -c '^  "' "$out")"
  assert_eq "$n" "3" "generate-models: рівно 3 записи (дубль і невалідний пропущено)"
  if printf '%s' "$body" | grep -q 'no/such'; then
    _assert_fail "знайдено" "відсутній" "generate-models: невалідний model_id пропущено"
  else
    PASSED=$((PASSED + 1))
  fi
}

# 23. generate-models.sh: merge з prev — запис існуючої моделі зберігається
#     ЯК Є (curation: flags/note), нова отримує порт max(prev)+1, модель
#     поза upstream прибирається і згадується у summary.
test_generate_models_merge() {
  local tsv prev out rc body
  tsv="$MOCK_DIR/gen-merge.tsv"
  prev="$MOCK_DIR/gen-merge.prev.conf"
  out="$MOCK_DIR/gen-merge.conf"

  printf 'Qwen4\tunsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M\tmlx/a\n' > "$tsv"
  printf 'Tiny Model\ttest/Tiny-GGUF:Q4\tmlx/b\n' >> "$tsv"

  # Мінімальна валідна prev-копія: qwen4 з curation + ornith, якого нема в upstream.
  cat > "$prev" <<'PREVEOF'
MODELS_CATALOG=(
  "qwen4|unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M|8000|--activations bf16|Дефолтна модель Splash"
  "ornith|unsloth/Ornith-1.5-122B-GGUF:UD-Q4_K_XL|8006||122B: ~80 ГБ ОЗП"
)
PREVEOF

  bash "$ROOT/catalog/generate-models.sh" --tsv "$tsv" --prev "$prev" --out "$out" \
    >"$MOCK_DIR/gen.log" 2>&1
  rc=$?
  assert_rc "$rc" 0 "generate-models (merge): rc 0"

  body="$(cat "$out")"
  assert_contains "$body" '"qwen4|unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M|8000|--activations bf16|Дефолтна модель Splash"' \
    "merge: запис prev збережено як є (slug, порт, flags, note)"
  # Порт ornith (8006) НЕ резервується: модель прибрано (немає в upstream),
  # тому звільнений порт можна перевикористати -> нова модель отримує 8001.
  assert_contains "$body" '"tiny-model|test/Tiny-GGUF:Q4|8001||Tiny Model"' \
    "merge: нова модель отримала порт max(зарезервованих)+1 = 8001"
  if printf '%s' "$body" | grep -q 'ornith'; then
    _assert_fail "ornith присутній" "відсутній" "merge: модель поза upstream прибрано"
  else
    PASSED=$((PASSED + 1))
  fi
  assert_contains "$(cat "$MOCK_DIR/gen.log")" "прибрано 1" \
    "merge: summary згадує прибрану модель"
}

# 24. generate-models.sh: атомарність — невалідний вхід не чіпає цільовий
#     файл (rc 1); пошкоджений prev -> попередження + чиста генерація (rc 0).
test_generate_models_atomicity() {
  local out rc tsv badprev out2
  out="$MOCK_DIR/gen-atomic.conf"
  printf '# sentinel\n' > "$out"

  # TSV, що не дає жодного запису (лише невалідний id).
  tsv="$MOCK_DIR/gen-bad.tsv"
  printf 'Evil model\tno|pipe\tmlx\n' > "$tsv"
  bash "$ROOT/catalog/generate-models.sh" --tsv "$tsv" --out "$out" \
    >/dev/null 2>&1
  rc=$?
  assert_rc "$rc" 1 "атомарність: нуль записів -> rc 1"
  assert_eq "$(cat "$out")" "# sentinel" \
    "атомарність: цільовий файл не чіпний"

  # Пошкоджений prev (синтаксична помилка) -> warn + чиста генерація.
  badprev="$MOCK_DIR/gen-badprev.conf"
  printf 'MODELS_CATALOG=(\n  "broken record without closing\n' > "$badprev"
  out2="$MOCK_DIR/gen-atomic2.conf"
  printf 'Qwen4\tunsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M\tmlx/a\n' > "$tsv"
  bash "$ROOT/catalog/generate-models.sh" --tsv "$tsv" --prev "$badprev" --out "$out2" \
    >"$MOCK_DIR/gen.log" 2>&1
  rc=$?
  assert_rc "$rc" 0 "атомарність: пошкоджений prev -> rc 0 (генерація без merge)"
  assert_contains "$(cat "$out2")" '"qwen4|unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M|8000|--kv-format nvfp4|Qwen4"' \
    "атомарність: чиста генерація попри пошкоджений prev"
  assert_contains "$(cat "$MOCK_DIR/gen.log")" "генерую без merge" \
    "атомарність: попередження про нечитаний prev"
}

# 25. generate-models.sh: pi-models.conf — append-only синхронізація tuning
#     для нових slug; існуючі (curated) записи не чіпаються; ідемпотентність.
test_generate_models_pi_sync() {
  local tsv pi out rc n_before n_after expected
  tsv="$MOCK_DIR/gen-pi.tsv"
  pi="$MOCK_DIR/gen-pi-models.conf"
  out="$MOCK_DIR/gen-pi.conf"

  printf 'Qwen4\tunsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M\tmlx/a\n' > "$tsv"
  printf 'Tiny Model\ttest/Tiny-GGUF:Q4\tmlx/b\n' >> "$tsv"

  # Копія справжнього curated pi-models.conf (має qwen4 та ornith 64K).
  cp "$ROOT/agents/pi/pi-models.conf" "$pi"
  n_before="$(grep -c '^  "' "$pi")"

  bash "$ROOT/catalog/generate-models.sh" --tsv "$tsv" --out "$out" --pi-conf "$pi" \
    >"$MOCK_DIR/gen.log" 2>&1
  rc=$?
  assert_rc "$rc" 0 "pi-sync: rc 0"

  assert_contains "$(cat "$pi")" '"tiny-model|128000|16384|25600|19200|Tiny Model"' \
    "pi-sync: tuning для нового slug додано (дефолти 128K)"
  assert_contains "$(cat "$pi")" '"ornith|64000|16384|12800|9600|Ornith 1.5 122B (Splash M5 Pro)"' \
    "pi-sync: curated tuning (ornith 64K) не змінено"
  bash -n "$pi"
  assert_rc $? 0 "pi-sync: pi-models.conf досі валідний bash"

  # Ідемпотентність: повторний запуск нічого не додає.
  bash "$ROOT/catalog/generate-models.sh" --tsv "$tsv" --out "$out" --pi-conf "$pi" \
    >/dev/null 2>&1
  n_after="$(grep -c '^  "' "$pi")"
  expected=$((n_before + 1))
  assert_eq "$n_after" "$expected" "pi-sync: повторний запуск нічого не додає"
}

# 26. model_picker: вибір за номером і slug зі stdin; невалідний ввод /
#     порожній рядок / EOF — rc 1 (сленот для `pic/pid --model` без значення).
test_model_picker() {
  local second out rc
  second="$(catalog_slugs | sed -n 2p)"

  out="$(printf '2\n' | model_picker 2>/dev/null)"; rc=$?
  assert_rc "$rc" 0 "model_picker: вибір за номером -> rc 0"
  assert_eq "$out" "$second" "model_picker: вибір за номером == 2-й slug каталогу"

  out="$(printf 'qwen4\n' | model_picker 2>/dev/null)"; rc=$?
  assert_rc "$rc" 0 "model_picker: вибір за slug -> rc 0"
  assert_eq "$out" "qwen4" "model_picker: вибір за slug == qwen4"

  out="$(printf '99\n' | model_picker 2>/dev/null)"; rc=$?
  assert_rc "$rc" 1 "model_picker: невірний номер -> rc 1"

  out="$(printf 'nosuch\n' | model_picker 2>/dev/null)"; rc=$?
  assert_rc "$rc" 1 "model_picker: невідомий slug -> rc 1"

  out="$(printf '\n' | model_picker 2>/dev/null)"; rc=$?
  assert_rc "$rc" 1 "model_picker: порожній ввод -> rc 1"

  out="$(model_picker </dev/null 2>/dev/null)"; rc=$?
  assert_rc "$rc" 1 "model_picker: EOF -> rc 1"
}

# 27. install.sh дефолтна модель: --default-model пише agent-stack.conf;
#     повторний неінтерактивний install зберігає наявну; валідація slug;
#     без TTY і без прапорця — фолбек на першу з каталогу.
test_install_default_model() {
  local conf rc
  mk_sandbox_home
  conf="$SBX_HOME/.local/share/claude-agent-stack/agent-stack.conf"

  INSTALL_DOCKER_TIMEOUT_SEC=2 MOCK_DOCKER_NO_DAEMON=1 HOME="$SBX_HOME" \
    bash "$ROOT/install.sh" --agent both --skip-image-build \
    --default-model qwen4 >"$MOCK_DIR/install.log" 2>&1 </dev/null
  rc=$?
  assert_rc "$rc" 0 "install --default-model qwen4: rc 0"
  grep -qxF 'DEFAULT_MODEL=qwen4' "$conf" 2>/dev/null
  assert_rc $? 0 "agent-stack.conf містить DEFAULT_MODEL=qwen4"

  # Невалідний slug у прапорці — install падає.
  INSTALL_DOCKER_TIMEOUT_SEC=2 MOCK_DOCKER_NO_DAEMON=1 HOME="$SBX_HOME" \
    bash "$ROOT/install.sh" --agent both --skip-image-build \
    --default-model nosuch >"$MOCK_DIR/install2.log" 2>&1 </dev/null
  rc=$?
  assert_rc "$rc" 1 "install --default-model nosuch: rc 1"

  # Повторний неінтерактивний install без прапорця — зберігає чинну модель.
  INSTALL_DOCKER_TIMEOUT_SEC=2 MOCK_DOCKER_NO_DAEMON=1 HOME="$SBX_HOME" \
    bash "$ROOT/install.sh" --agent both --skip-image-build \
    >"$MOCK_DIR/install3.log" 2>&1 </dev/null
  rc=$?
  assert_rc "$rc" 0 "reinstall (без TTY, без прапорця): rc 0"
  grep -qxF 'DEFAULT_MODEL=qwen4' "$conf" 2>/dev/null
  assert_rc $? 0 "reinstall зберіг DEFAULT_MODEL=qwen4"

  # Свіжий sandbox без прапорця і без TTY — фолбек на першу з каталогу.
  # (conf ОБОВ'ЯЗКОВО перерахувати: mk_sandbox_home міняє SBX_HOME.)
  mk_sandbox_home
  conf="$SBX_HOME/.local/share/claude-agent-stack/agent-stack.conf"
  INSTALL_DOCKER_TIMEOUT_SEC=2 MOCK_DOCKER_NO_DAEMON=1 HOME="$SBX_HOME" \
    bash "$ROOT/install.sh" --agent both --skip-image-build \
    >"$MOCK_DIR/install4.log" 2>&1 </dev/null
  rc=$?
  assert_rc "$rc" 0 "install свіжого sandbox (без TTY): rc 0"
  assert_contains "$(cat "$conf" 2>/dev/null)" "DEFAULT_MODEL=$(catalog_slugs | head -n1)" \
    "свіжий install без TTY: фолбек DEFAULT_MODEL == перший slug каталогу"
}

# 28. lib/launcher.sh: agent-stack.conf читається ЯК ДАНІ (injection не
#     виконується), дефолтний slug з конфіга, фолбек на перший запис каталогу,
#     пріоритет env > conf.
_launcher_usage_stub() { printf 'LAUNCHER_USAGE_STUB\n'; }

test_launcher_conf_and_defaults() {
  local out rc
  local fake_root="$MOCK_DIR/fake-stack"
  mkdir -p "$fake_root"

  # (а) Конфіг з injection-рядком: sed-парсинг не виконує код.
  #     При source такий рядок створив би файл-маркер; при data-парсингу — ні.
  printf 'DEFAULT_MODEL=qwen4\nPWNED=$(touch %s/pwned-marker)\n' "$MOCK_DIR" \
    > "$fake_root/agent-stack.conf"
  rm -f "$MOCK_DIR/pwned-marker"
  out="$(
    { launcher_init _launcher_usage_stub "" "$fake_root"; printf 'SLUG=%s' "$LAUNCHER_SLUG"; } 2>/dev/null
  )"
  assert_eq "$out" "SLUG=qwen4" \
    "launcher: conf читається ЯК ДАНІ (slug з DEFAULT_MODEL)"
  [ ! -e "$MOCK_DIR/pwned-marker" ]
  assert_rc $? 0 "launcher: conf-ін'єкція НЕ виконана (безпечний sed-парсинг)"

  # (б) Conf-default, якого немає в каталозі -> фолбек на перший запис (qwen4).
  printf 'DEFAULT_MODEL=nosuch-model\n' > "$fake_root/agent-stack.conf"
  out="$(
    { launcher_init _launcher_usage_stub "" "$fake_root"; printf 'SLUG=%s' "$LAUNCHER_SLUG"; } 2>&1
  )"
  assert_contains "$out" "SLUG=qwen4" \
    "launcher: conf-default поза каталогом -> фолбек на перший slug"
  assert_contains "$out" "відсутня в каталозі" \
    "launcher: фолбек супроводжується warn"

  # (в) Env-дефолт вищий за conf (і без фолбеків — явний).
  printf 'DEFAULT_MODEL=nosuch-model\n' > "$fake_root/agent-stack.conf"
  out="$(
    { launcher_init _launcher_usage_stub "tiny-model" "$fake_root"; printf 'SLUG=%s' "$LAUNCHER_SLUG"; } 2>/dev/null
  )"
  assert_eq "$out" "SLUG=tiny-model" \
    "launcher: env-дефолт має пріоритет над conf"

  # (г) Без аргументів і без conf -> 'qwen4' (є у каталозі).
  out="$(
    { launcher_init _launcher_usage_stub "" "$ROOT"; printf 'SLUG=%s' "$LAUNCHER_SLUG"; } 2>/dev/null
  )"
  assert_eq "$out" "SLUG=qwen4" "launcher: жодного джерела -> дефолт qwen4"
}

# 29. lib/launcher.sh: CLI-парсинг — -h (usage+exit 0), gc (splash_gc+exit),
#     --model <slug>, --model (picker зі stdin), решта аргументів — агента,
#     невалідний явний slug -> die.
test_launcher_cli() {
  local out rc

  # (а) -h -> usage-функція + exit 0.
  out="$(launcher_init _launcher_usage_stub "" "$ROOT" -h 2>&1)"; rc=$?
  assert_rc "$rc" 0 "launcher -h: rc 0"
  assert_contains "$out" "LAUNCHER_USAGE_STUB" "launcher -h: викликано usage-функцію"

  # (б) gc -> splash_gc (моки), exit 0.
  out="$(launcher_init _launcher_usage_stub "" "$ROOT" gc 2>&1)"; rc=$?
  assert_rc "$rc" 0 "launcher gc: rc 0"
  assert_contains "$out" "очищення" "launcher gc: splash_gc summary"

  # (в) --model <slug> + решта аргументів -> LAUNCHER_ARGS.
  out="$(
    { launcher_init _launcher_usage_stub "" "$ROOT" --model inkling-2-mini --continue -x; \
      printf 'SLUG=%s ARGS=%s' "$LAUNCHER_SLUG" "${LAUNCHER_ARGS[*]}"; } 2>/dev/null
  )"
  assert_eq "$out" "SLUG=inkling-2-mini ARGS=--continue -x" \
    "launcher --model <slug>: slug + решта аргументів"

  # (г) --model без значення -> інтрактивний picker (stdin: номер 2).
  local second
  second="$(catalog_slugs | sed -n 2p)"
  out="$(
    printf '2\n' | { launcher_init _launcher_usage_stub "" "$ROOT" --model; \
      printf 'SLUG=%s' "$LAUNCHER_SLUG"; } 2>/dev/null
  )"
  assert_eq "$out" "SLUG=$second" "launcher --model (picker): вибір за номером"

  # (д) Невалідний ЯВНИЙ slug -> die (rc 1), жодних фолбеків.
  rc=0
  ( launcher_init _launcher_usage_stub "" "$ROOT" --model nosuch ) 2>/dev/null || rc=$?
  assert_rc "$rc" 1 "launcher --model nosuch: die rc 1 (явний slug без фолбеків)"
}

# 30. splash_start: невдача wait_ready без маркера з мертвим pid —
#     (а) раса лончерів (порт обслуговує інший сервер) -> rc 0, маркера нема;
#     (б) краш (ніхто не слухає) -> rc 1, маркера нема;
#     (в) повільне завантаження (процес живий) -> маркер + die (історична поведінка).
test_splash_start_race() {
  local rc out pid_file marker_pid model_on

  # Приватний bin: splash-стаб, що одразу вмирає (раса/краш) + швидкий sleep
  # (опитування wait_ready не тягнеться 5 с).
  mkdir -p "$MOCK_DIR/race-bin"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$MOCK_DIR/race-bin/splash"
  printf '#!/usr/bin/env bash\nexec %s 0.05\n' "$(command -v sleep)" \
    > "$MOCK_DIR/race-bin/sleep"
  chmod +x "$MOCK_DIR/race-bin/splash" "$MOCK_DIR/race-bin/sleep"

  # (а) Раса: наш процес помер, але порт обслуговує інший сервер (health ok).
  mock_set_health ok
  out="$(
    PATH="$MOCK_DIR/race-bin:$PATH"
    SPLASH_READY_TIMEOUT=2
    splash_start tiny-model 2>&1
  )"; rc=$?
  assert_rc "$rc" 0 "splash_start раса: чужий сервер на порту -> rc 0"
  assert_contains "$out" "раса лончерів" "splash_start раса: повідомлення про расу"
  assert_eq "$(marker_get_field 8003 pid)" "" \
    "splash_start раса: маркер НЕ записано"

  # (б) Краш: процес помер і ніхто не слухає (health down).
  mock_set_health down
  out="$(
    PATH="$MOCK_DIR/race-bin:$PATH"
    SPLASH_READY_TIMEOUT=2
    splash_start tiny-model 2>&1
  )"; rc=$?
  assert_rc "$rc" 1 "splash_start краш: процес помер -> rc 1"
  assert_contains "$out" "помер" "splash_start краш: повідомлення про смерть"
  assert_eq "$(marker_get_field 8003 pid)" "" \
    "splash_start краш: маркер НЕ записано (не мертвий pid у маркері)"

  # (в) Повільне завантаження: ЖИвий mock-splash, timeout=0 -> маркер + die.
  mock_set_health ok
  out="$(
    SPLASH_READY_TIMEOUT=0
    splash_start tiny-model 2>&1
  )"; rc=$?
  assert_rc "$rc" 1 "splash_start slow-loader: die rc 1"
  assert_contains "$out" "завантажує" "splash_start slow-loader: die-повідомлення"
  marker_pid="$(marker_get_field 8003 pid)"
  [ -n "$marker_pid" ]
  assert_rc $? 0 "splash_start slow-loader: маркер записано (живий процес)"
  # Стаб пише свій pid у splash-8003.pid — зачекаємо (до 2 с) і зіставимо.
  pid_file="$MOCK_DIR/splash-8003.pid"
  local i=0
  while [ ! -f "$pid_file" ] && [ "$i" -lt 40 ]; do sleep 0.05; i=$((i + 1)); done
  if [ -f "$pid_file" ]; then
    assert_eq "$marker_pid" "$(cat "$pid_file")" \
      "splash_start slow-loader: pid у маркері == pid mock-стаба"
  else
    _assert_fail "немає" "є" "splash_start slow-loader: pid-файл стаба з'явився"
  fi
  model_on="$(marker_get_field 8003 model)"
  assert_eq "$model_on" "test/Tiny-GGUF:Q4" \
    "splash_start slow-loader: модель у маркері == каталожна"
}

# 31. lib/lifecycle.sh: other_model_sessions — живі сесії ІНШИХ моделей
#     (для race-warning у pid) + sentinel -1 при збої запиту.
test_other_model_sessions() {
  local n rc

  n="$(other_model_sessions qwen4)"
  assert_eq "$n" "0" "other_model_sessions: без сесій -> 0"

  mock_add_session qwen4
  mock_add_session qwen4
  mock_add_session qwen36-35b-a3b
  n="$(other_model_sessions qwen4)"
  assert_eq "$n" "1" "other_model_sessions: 2 свої + 1 чужа -> 1"
  n="$(other_model_sessions qwen36-35b-a3b)"
  assert_eq "$n" "2" "other_model_sessions: з погляду іншої моделі -> 2"

  export MOCK_DOCKER_PS_FAIL=1
  n="$(other_model_sessions qwen4)"; rc=$?
  unset MOCK_DOCKER_PS_FAIL
  assert_rc "$rc" 0 "other_model_sessions: збій docker -> rc 0 (sentinel)"
  assert_eq "$n" "-1" "other_model_sessions: збій docker -> -1"
}

# 32. parse_env_file: allowlist AGENT_ENV_ALLOW + прозорість (info-рядок з
#     іменами KEY, ніколи значень).
test_parse_env_file_allowlist() {
  local src dst out
  src="$MOCK_DIR/allow.env"
  dst="$MOCK_DIR/allow.out"
  cat > "$src" <<'EOF'
GOOD_KEY=good_value
OTHER_KEY=other_value
EOF

  # (а) Без allowlist: обидва ключі проходять; info — імена KEY, не значення.
  out="$(parse_env_file "$src" "$dst" 2>&1)"
  assert_eq "$(cat "$dst")" "$(printf 'GOOD_KEY=good_value\nOTHER_KEY=other_value')" \
    "allowlist: без AGENT_ENV_ALLOW проходять обидва ключі"
  assert_contains "$out" "GOOD_KEY" "allowlist: info згадує GOOD_KEY"
  assert_contains "$out" "OTHER_KEY" "allowlist: info згадує OTHER_KEY"
  case "$out" in
    *good_value*|*other_value*)
      _assert_fail "значення у виводі" "лише імена" \
        "allowlist: info-рядок показує ІМЕНА KEY, а не значення"
      ;;
    *) PASSED=$((PASSED + 1)) ;;
  esac

  # (б) З allowlist: лише дозволений ключ; інший — warn + пропуск.
  export AGENT_ENV_ALLOW="GOOD_KEY"
  out="$(parse_env_file "$src" "$dst" 2>&1)"
  unset AGENT_ENV_ALLOW
  assert_eq "$(cat "$dst")" "GOOD_KEY=good_value" \
    "allowlist: з AGENT_ENV_ALLOW проходить лише ключ зі списку"
  assert_contains "$out" "не в AGENT_ENV_ALLOW" \
    "allowlist: warn про ключ поза allowlist"
}

# 33. list-models.sh: фолбек на vendor-снапшот — (а) офлайн без кешу;
#     (б) README отримано, але таблицю не розпарсити (зміна формату upstream).
test_list_models_snapshot_fallback() {
  local out rc err snap
  snap="$(cat "$ROOT/catalog/splash-models-snapshot.tsv")"

  # (а) Офлайн: mock-curl немає README-фікстури (rc 7), кеш відсутній.
  rm -f "$MOCK_DIR/curl_readme.md" "$TMPDIR/splash-models-cache.txt"
  err="$MOCK_DIR/lm-a.err"
  out="$(bash "$ROOT/catalog/list-models.sh" --format tsv 2>"$err")"; rc=$?
  assert_rc "$rc" 0 "list-models: офлайн без кешу -> фолбек на снапшот (rc 0)"
  assert_eq "$out" "$snap" "list-models: вивід == vendor-снапшот"
  assert_contains "$(cat "$err")" "снапшот" \
    "list-models: warn згадує vendor-снапшот"

  # (б) Псування формату: README є, секції Models немає -> parse порожній.
  printf '# Splash (зламаний зразок)\n\nТут немає таблиці моделей.\n' \
    > "$MOCK_DIR/curl_readme.md"
  rm -f "$TMPDIR/splash-models-cache.txt"
  err="$MOCK_DIR/lm-b.err"
  out="$(bash "$ROOT/catalog/list-models.sh" --refresh --format tsv 2>"$err")"; rc=$?
  assert_rc "$rc" 0 "list-models: таблицю не вдалося розпарсити -> фолбек на снапшот (rc 0)"
  assert_eq "$out" "$snap" "list-models: вивід == vendor-снапшот (зламана таблиця)"

  # Прибрати кеш за собою (фікстуру README відновить reset_state наступного тесту).
  rm -f "$TMPDIR/splash-models-cache.txt"
}

# 34. F1: splash_start запускає сервер у ОКРЕМІЙ процес-групу/сесію (perl
#     setsid) із проігнорованими INT/QUIT/TSTP/HUP і дефолтним TERM — Ctrl-C
#     чи закриття термінала більше не вбиває сервер (фікс інциденту 2026-12:
#     IDE-термінал послав TERM/INT на групу, splash лишився у ній і помер).
test_splash_start_detached() {
  local rc out dpid my_pgid stub_pgid sigign got i=0

  mkdir -p "$MOCK_DIR/detach-bin"
  cat > "$MOCK_DIR/detach-bin/splash" <<'STUB'
#!/usr/bin/env bash
# Стаб: фіксує власну pgrp + SigIgn (через /proc — у тестах є ps-СТАБ, який
# підтримує лише lstart=, тож ps тут недоречний) і ВЕСЬ argv, пише pid-файл,
# живе 30 с. Діагностика пишеться ОДНИМ записом у кінці (інакше тест може
# прочитати напівзаповнений файл — гонка).
# argv — ПЕРШИМ рядком: цикл розбору нижче зсуває $@.
printf '%s\n' "$@" > "$MOCK_DIR/detach-args.txt" 2>/dev/null
port=""
while [ $# -gt 0 ]; do
  case "$1" in
    --port) port="$2"; shift 2 ;;
    *) shift ;;
  esac
done
diag=""
if [ -r "/proc/$$/stat" ]; then
  diag="$(awk '{print $5}' "/proc/$$/stat" 2>/dev/null)"
fi
if [ -r "/proc/$$/status" ]; then
  sig="$(awk '/^SigIgn:/{print $2}' "/proc/$$/status" 2>/dev/null)"
  if [ -n "$diag" ]; then
    diag="$diag
$sig"
  else
    diag="$sig"
  fi
fi
printf '%s\n' "$diag" > "$MOCK_DIR/detach-diag.txt" 2>/dev/null
[ -n "$port" ] && printf '%s\n' "$$" > "$MOCK_DIR/splash-$port.pid"
sleep 30 &
wait
STUB
  chmod +x "$MOCK_DIR/detach-bin/splash"

  mock_set_health ok
  mock_set_ready yes
  out="$(
    PATH="$MOCK_DIR/detach-bin:$PATH"
    SPLASH_READY_TIMEOUT=10
    splash_start tiny-model 2>&1
  )"; rc=$?
  assert_rc "$rc" 0 "detached: splash_start успішний шлях (rc 0)"

  # Дочекатись діагностики стаба (пишеться одразу на старті).
  while [ ! -s "$MOCK_DIR/detach-diag.txt" ] && [ "$i" -lt 40 ]; do
    sleep 0.05; i=$((i + 1))
  done

  dpid="$(marker_get_field 8003 pid)"
  [ -n "$dpid" ]
  assert_rc $? 0 "detached: маркер містить pid стаба"

  # argv: три дефолтні прапорці SPLASH_DEFAULT_FLAGS — в кінці командного
  # рядка splash serve (у правильному порядку; flags каталогу порожні).
  i=0
  while [ ! -s "$MOCK_DIR/detach-args.txt" ] && [ "$i" -lt 40 ]; do
    sleep 0.05; i=$((i + 1))
  done
  got="$(tail -n 9 "$MOCK_DIR/detach-args.txt" 2>/dev/null | tr '\n' ' ')"
  got="${got% }"
  assert_eq "$got" \
    "--language-only --max-memory 25G --max-cache-disk 0 --state-format bf16 --max-concurrent-requests 3" \
    "detached: SPLASH_DEFAULT_FLAGS у командному рядку (5 прапорців, порядок)"

  # pgid + SigIgn — через /proc (у тестах ps-СТАБ, тож ps недоречний;
  # не-Linux: обидві перевірки пропускаються з нотаткою).
  if [ -r "/proc/$$/stat" ]; then
    my_pgid="$(awk '{print $5}' "/proc/$$/stat")"
    stub_pgid="$(head -n1 "$MOCK_DIR/detach-diag.txt" 2>/dev/null | tr -d ' ')"
    if command -v perl >/dev/null 2>&1; then
      if [ -n "$stub_pgid" ] && [ "$stub_pgid" != "$my_pgid" ]; then
        PASSED=$((PASSED + 1))
      else
        _assert_fail "${stub_pgid:-порожньо}" "!=$my_pgid" \
          "detached: splash у окремій процес-групі (perl setsid)"
      fi
    else
      printf '  ! pgid-перевірку пропущено: perl недоступний (фолбек без setsid)\n' >&2
    fi

    # SigIgn: біта INT (0x2) УСТАНОВЛЕНА, біта TERM (0x4000) ЗНЯТА.
    sigign="$(sed -n 2p "$MOCK_DIR/detach-diag.txt" 2>/dev/null | tr -d ' ')"
    if [ -n "$sigign" ]; then
      if [ $((0x$sigign & 0x2)) -ne 0 ]; then
        PASSED=$((PASSED + 1))
      else
        _assert_fail "$sigign" "INT ігнорується" \
          "detached: SIGINT ігнорується (успадковано крізь exec)"
      fi
      if [ $((0x$sigign & 0x4000)) -eq 0 ]; then
        PASSED=$((PASSED + 1))
      else
        _assert_fail "$sigign" "TERM не ігнорується" \
          "detached: SIGTERM лишився дефолтним (graceful-зупинка збережена)"
      fi
    else
      printf '  ! SigIgn-перевірку пропущено: немає другого рядка діагностики\n' >&2
    fi
  else
    printf '  ! pgid/SigIgn-перевірки пропущено: /proc недоступний (не Linux)\n' >&2
  fi

  # (Override) SPLASH_DEFAULT_FLAGS з env — саме він потрапляє в командний
  # рядок замість дефолтів.
  [ -n "$dpid" ] && kill -TERM "$dpid" 2>/dev/null
  rm -f "$MOCK_DIR/detach-args.txt" "$MOCK_DIR/detach-diag.txt"
  out="$(
    PATH="$MOCK_DIR/detach-bin:$PATH"
    SPLASH_READY_TIMEOUT=10
    SPLASH_DEFAULT_FLAGS="--custom-flag"
    splash_start tiny-model 2>&1
  )"; rc=$?
  assert_rc "$rc" 0 "detached-override: SPLASH_DEFAULT_FLAGS з env → rc 0"
  i=0
  while [ ! -s "$MOCK_DIR/detach-args.txt" ] && [ "$i" -lt 40 ]; do
    sleep 0.05; i=$((i + 1))
  done
  got="$(tail -n 1 "$MOCK_DIR/detach-args.txt" 2>/dev/null)"
  assert_eq "$got" "--custom-flag" \
    "detached-override: кастомні прапорці замість дефолтних"

  # (Resolution) порожнє значення env ВИМИКАЄ дефолти (${VAR-default} без
  # двокрапки: empty-but-set має перемагати дефолт).
  got="$(SPLASH_DEFAULT_FLAGS="" bash -c '. "$1"; printf "[%s]" "$SPLASH_DEFAULT_FLAGS"' _ "$ROOT/lib/common.sh")"
  assert_eq "$got" "[]" "flags: SPLASH_DEFAULT_FLAGS=\"\" деактивує дефолти"

  # Прибрати стаби і маркер за собою.
  dpid="$(marker_get_field 8003 pid)"
  [ -n "$dpid" ] && kill -TERM "$dpid" 2>/dev/null
  sleep 0.2
  marker_remove 8003
}

# 35. F2: pic.sh/pid.sh ловлять INT/HUP — лончер доживає до spawn_idle_timer
#     (інакше відривний сервер стає сиротою без таймера).
test_launcher_signal_traps() {
  grep -q "trap 'foreground_signal=1' INT HUP" "$ROOT/agents/claude/pic.sh"
  assert_rc $? 0 "pic.sh: INT/HUP-трап присутній"
  grep -q "trap 'foreground_signal=1' INT HUP" "$ROOT/agents/pi/pid.sh"
  assert_rc $? 0 "pid.sh: INT/HUP-трап присутній"
}

# 36. F3: splash-stack.log фіксує рішення життєвого циклу (вердикти таймера,
#     SIGTERM) — форензика «хто коли чому сервер зупинив».
test_stack_forensic_log() {
  local log sp_pid ts

  log="${TMPDIR:-/tmp}/splash-stack.log"

  # (а) timer_check з живою сесією → вердикт kept у лозі.
  mock_add_session qwen4
  timer_check qwen4 >/dev/null 2>&1
  grep -q "timer_check slug=qwen4: sessions=1" "$log" 2>/dev/null
  assert_rc $? 0 "forensic: timer_check логує вердикт (sessions=1, kept)"
  mock_clear_sessions

  # (б) шлях зупинки → «SIGTERM sent».
  sp_pid="$(start_mock_splash 8000)"
  ts="$(pid_start_ts "$sp_pid")"
  mock_write_marker 8000 "$sp_pid" "$ts" "mock-model:latest"
  timer_check qwen4 >/dev/null 2>&1
  wait_for_term 8000
  grep -q "SIGTERM sent" "$log" 2>/dev/null
  assert_rc $? 0 "forensic: stop_splash логує SIGTERM sent"
  wait "$sp_pid" 2>/dev/null || true

  # (в) без маркера → «зовнішній, не чіпаємо».
  timer_check qwen4 >/dev/null 2>&1
  grep -q "no marker — external server, untouched" "$log" 2>/dev/null
  assert_rc $? 0 "forensic: timer_check логує вердикт 'no marker'"
}

# 37. F4: veto-гейт — stop_splash із відмовляючою pre_kill_fn: rc 1, маркер
#     зберігається, SIGTERM нема; із дозволяючою — звичайна зупинка. Сам гейт
#     (_splash_stop_session_gate) відхиляє при живих сесіях і дозволяє без них.
_veto_deny()  { return 1; }
_veto_allow() { return 0; }

test_stop_splash_veto() {
  local sp_pid ts rc v

  sp_pid="$(start_mock_splash 8000)"
  ts="$(pid_start_ts "$sp_pid")"
  mock_write_marker 8000 "$sp_pid" "$ts" "mock-model:latest"

  # (а) відмовляючий гейт → зупинка заборонена, сервер і маркер цілі.
  stop_splash qwen4 _veto_deny >/dev/null 2>&1; rc=$?
  assert_rc "$rc" 1 "veto: відмовний гейт → rc 1"
  v="$(marker_get_field 8000 pid)"
  assert_eq "$v" "$sp_pid" "veto: маркер збережено"
  assert_eq "$(mock_kills_log)" "" "veto: SIGTERM не надсилався"

  # (б) дозволяючий гейт → звичайна зупинка.
  stop_splash qwen4 _veto_allow >/dev/null 2>&1; rc=$?
  assert_rc "$rc" 0 "veto: дозвільний гейт → rc 0"
  wait_for_term 8000
  grep -q "^TERM 8000 " "$MOCK_DIR/kills.log"
  assert_rc $? 0 "veto: SIGTERM надіслано з дозвільним гейтом"
  wait "$sp_pid" 2>/dev/null || true

  # (в) сам гейт: жива сесія → відхиляє; немає → дозволяє.
  mock_add_session qwen4
  _splash_stop_session_gate qwen4; rc=$?
  assert_rc "$rc" 1 "gate: жива сесія → вето"
  mock_clear_sessions
  _splash_stop_session_gate qwen4; rc=$?
  assert_rc "$rc" 0 "gate: без сесій → дозвіл"

  # (г) timer_check із живою сесією → сервер ніколи не зупиняється.
  : > "$MOCK_DIR/kills.log"   # прибрати TERM від підкейсу (б)
  sp_pid="$(start_mock_splash 8000)"
  ts="$(pid_start_ts "$sp_pid")"
  mock_write_marker 8000 "$sp_pid" "$ts" "mock-model:latest"
  mock_add_session qwen4
  timer_check qwen4 >/dev/null 2>&1; rc=$?
  assert_rc "$rc" 0 "gate: timer_check із сесією → rc 0"
  assert_eq "$(mock_kills_log)" "" "gate: timer_check із сесією → без SIGTERM"
  mock_clear_sessions
  wait "$sp_pid" 2>/dev/null || true
}

# 38. generate-models.sh: сідинг family kv-format для НОВИХ записів,
#     МІГРАЦІЯ збережених записів з ПОРОЖНІМИ flags і пріоритет курсуції
#     (явні flags — недоторканні).
test_generate_models_kv_seed() {
  local tsv prev out rc body
  tsv="$MOCK_DIR/kv.tsv"; prev="$MOCK_DIR/kv.prev.conf"; out="$MOCK_DIR/kv.conf"

  printf 'Qwen4\tunsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M\tmlx/a\n' > "$tsv"
  printf 'Muse Glimmer\tmeta-models/Muse-Glimmer-1.5-30B-GGUF:INT4-Q4_K\tmlx/b\n' >> "$tsv"
  printf 'Tiny Model\ttest/Tiny-GGUF:Q4\tmlx/c\n' >> "$tsv"

  # prev: qwen4 з ПОРОЖНІМИ flags (→ міграція засіє nvfp4);
  # tiny-model з ЯВНИМИ --kv-format int8 (→ курсуція, недоторканний).
  cat > "$prev" <<'PREVEOF'
MODELS_CATALOG=(
  "qwen4|unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M|8000||Qwen4"
  "tiny-model|test/Tiny-GGUF:Q4|8003|--kv-format int8|Tiny Model"
)
PREVEOF

  bash "$ROOT/catalog/generate-models.sh" --tsv "$tsv" --prev "$prev" --out "$out" \
    >"$MOCK_DIR/kv.log" 2>&1
  rc=$?
  assert_rc "$rc" 0 "kv-seed: rc 0"

  body="$(cat "$out")"
  # Міграція: збережений запис з порожніми flags + родина Qwen4 → nvfp4.
  assert_contains "$body" '"qwen4|unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M|8000|--kv-format nvfp4|Qwen4"' \
    "kv-seed: міграція — порожні flags + Qwen4 → --kv-format nvfp4"
  # Курсуція: явні flags збережено ЯК Є.
  assert_contains "$body" '"tiny-model|test/Tiny-GGUF:Q4|8003|--kv-format int8|Tiny Model"' \
    "kv-seed: курсуція — явні flags недоторкані"
  # Нова модель: Muse Glimmer → q4_gs32_zpf16 (порт: max(8000,8003)+1 = 8004).
  assert_contains "$body" '"muse-glimmer|meta-models/Muse-Glimmer-1.5-30B-GGUF:INT4-Q4_K|8004|--kv-format q4_gs32_zpf16|Muse Glimmer"' \
    "kv-seed: нова Muse Glimmer → --kv-format q4_gs32_zpf16"
}

# 39. context7_mcp_config_json: keyed-режим містить env-посилання на ключ і
#     exposure direct; anon-режим — БЕЗ Authorization headers; невідомий режим
#     відкидається (rc != 0).
test_context7_mcp_config() {
  local keyed anon rc

  keyed="$(context7_mcp_config_json keyed)"
  rc=$?
  assert_rc "$rc" 0 "context7: keyed-режим — rc 0"
  assert_contains "$keyed" '"url":"https://mcp.context7.com/mcp"' "context7: url сервера"
  assert_contains "$keyed" '"Authorization":"Bearer ${CONTEXT7_API_KEY}"' "context7: keyed — env-посилання, не literal-ключ"
  assert_contains "$keyed" '"exposure":"direct"' "context7: keyed — exposure direct"
  if printf '%s' "$keyed" | grep -q 'ctx7sk'; then
    _assert_fail "знайдено" "відсутній" "context7: keyed — жодних literal-ключів у конфізі"
  else
    PASSED=$((PASSED + 1))
  fi

  anon="$(context7_mcp_config_json anon)"
  rc=$?
  assert_rc "$rc" 0 "context7: anon-режим — rc 0"
  assert_contains "$anon" '"exposure":"direct"' "context7: anon — exposure direct"
  if printf '%s' "$anon" | grep -q 'Authorization'; then
    _assert_fail "знайдено" "відсутній" "context7: anon — без Authorization headers"
  else
    PASSED=$((PASSED + 1))
  fi

  context7_mcp_config_json bogus >/dev/null 2>&1
  rc=$?
  if [ "$rc" -ne 0 ]; then
    PASSED=$((PASSED + 1))
  else
    _assert_fail "0" "ненульовий" "context7: невідомий режим відкидається"
  fi
}

# --- Main ---------------------------------------------------------------------

main() {
  mock_setup
  trap 'mock_teardown' EXIT
  SPLASH_LOG="$MOCK_DIR/splash-serve.log"
  # Ізолюємо TMPDIR: кеш list-models.sh (який використовує генерація каталогу
  # в install.sh) не має чіпати реальний кеш користувача у /tmp.
  mkdir -p "$MOCK_DIR/tmp"
  TMPDIR="$MOCK_DIR/tmp"
  export TMPDIR
  # Мокований curl: README splash-репозиторію для generate-models.sh —
  # крок генерації каталогу в install.sh має відпрацювати офлайн.
  cp "$ROOT/tests/fixtures/splash-readme-sample.md" "$MOCK_DIR/curl_readme.md"

  local t
  for t in \
    test_catalog_get \
    test_catalog_validate \
    test_parse_env_file \
    test_env_file_flag \
    test_context7_mcp_config \
    test_marker_roundtrip \
    test_session_count \
    test_timer_check_no_stop \
    test_timer_check_stop \
    test_stop_splash_no_marker \
    test_stop_splash_pid_guard \
    test_wait_ready_bails_on_dead_pid \
    test_splash_gc \
    test_session_count_fail \
    test_timer_check_unknown_state_abort \
    test_gc_unknown_state_abort \
    test_helper_chown \
    test_install_uninstall_roundtrip \
    test_purge_scoping \
    test_marker_read_all \
    test_seed_dry_run \
    test_pi_packages_declaration \
    test_update_agent_stack \
    test_seed_claude_dry_run \
    test_generate_models_pure \
    test_generate_models_merge \
    test_generate_models_atomicity \
    test_generate_models_pi_sync \
    test_generate_models_kv_seed \
    test_model_picker \
    test_install_default_model \
    test_splash_start_race \
    test_launcher_conf_and_defaults \
    test_launcher_cli \
    test_other_model_sessions \
    test_parse_env_file_allowlist \
    test_list_models_snapshot_fallback \
    test_splash_start_detached \
    test_launcher_signal_traps \
    test_stack_forensic_log \
    test_stop_splash_veto
  do
    printf '▶ %s\n' "$t"
    reset_state
    "$t"
  done

  printf '\n'
  printf 'Пройдено %d/%d\n' "$PASSED" "$((PASSED + FAILED))"
  if [ "$FAILED" -ne 0 ]; then
    printf 'Провалено тести: %s\n' "$FAILED_NAMES"
    exit 1
  fi
  exit 0
}

main "$@"
