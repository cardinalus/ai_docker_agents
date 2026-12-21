#!/usr/bin/env bash
# tests/mock_docker.sh — sourceable mock framework for docker/splash/curl.
#
# Sourced, never executed directly. NO side effects at source time: all state
# is created by mock_setup and removed by mock_teardown.
#
# The mocks stand in for the real docker/splash/curl binaries (none of which
# are installed in the test environment). Stub scripts are written into
# $MOCK_DIR/bin and that directory is prepended to PATH.
#
# bash 3.2 compatible: no declare -A, no ${var,,}, no mapfile.

# --- Setup / teardown ---------------------------------------------------------

# mock_setup
# Creates MOCK_DIR with subdirs bin/ and shared/ (stands in for the contents
# of the agent-shared volume), initial state files, writes the stub
# executables and prepends bin/ to PATH (old PATH saved in MOCK_OLD_PATH).
mock_setup() {
  MOCK_DIR="$(mktemp -d)"
  MOCK_OLD_PATH="$PATH"

  mkdir -p "$MOCK_DIR/bin" "$MOCK_DIR/shared"

  # One slug per line == one live agent session container.
  : > "$MOCK_DIR/sessions.txt"
  # Health endpoint answer: "ok" -> curl /health exits 0, anything else -> 7.
  printf 'ok\n' > "$MOCK_DIR/curl_health.txt"
  # Body served by the mocked /v1/models endpoint.
  printf '{"object":"list","data":[{"id":"mock-model:latest","object":"model"}]}\n' \
    > "$MOCK_DIR/curl_models.txt"
  # SIGTERM log written by the mock splash stub.
  : > "$MOCK_DIR/kills.log"
  # Targets of `docker volume rm` and one line per `docker run` invocation.
  : > "$MOCK_DIR/volumes-rm.log"
  : > "$MOCK_DIR/run-count.log"
  # Volume registry for `docker volume create` / `docker volume ls`.
  : > "$MOCK_DIR/volumes.txt"

  export MOCK_DIR
  # Real date binary path — the mock `date` wrapper delegates to it
  # (captured before bin/ is prepended to PATH).
  MOCK_REAL_DATE="$(command -v date)"
  export MOCK_REAL_DATE

  _mock_write_stubs

  PATH="$MOCK_DIR/bin:$PATH"
  export PATH
}

# mock_teardown — restores PATH and removes MOCK_DIR.
mock_teardown() {
  PATH="$MOCK_OLD_PATH"
  export PATH
  rm -rf "$MOCK_DIR"
  MOCK_DIR=""
}

# _mock_write_stubs (internal) — writes docker/splash/curl stubs into bin/.
_mock_write_stubs() {
  cat > "$MOCK_DIR/bin/docker" <<'STUB'
#!/usr/bin/env bash
# mock docker — understands the exact call shapes used by lib/common.sh and
# lib/lifecycle.sh; anything else exits 127 so tests catch unmocked calls.
MOCK_DIR="${MOCK_DIR:?MOCK_DIR not set}"
MOUNT_TARGET="$MOCK_DIR/shared"

case "$1" in
  run)
    printf 'run\n' >> "$MOCK_DIR/run-count.log"
    shift
    cmd=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --rm)
          shift
          ;;
        -v)
          # Only the "agent-shared:/s" mount shape is supported.
          case "$2" in
            *:/s) MOUNT_TARGET="$MOCK_DIR/shared" ;;
            *)
              echo "mock-docker: unsupported mount: $2" >&2
              exit 127
              ;;
          esac
          shift 2
          ;;
        -c)
          cmd="$2"
          shift 2
          # Record --label args of this run (for label-filter introspection).
          # Rewritten /s/ commands execute below.
          _s="/s/"
          _d="$MOUNT_TARGET/"
          _newcmd="${cmd//$_s/$_d}"
          exec sh -c "$_newcmd" "$@"
          ;;
        --label)
          # Record label for container creation (real launchers attach
          # agent-session/agent-model/agent-project labels here).
          printf '%s\n' "$2" >> "$MOCK_DIR/run-labels.log"
          shift 2
          ;;
        *)
          shift
          ;;
      esac
    done
    echo "mock-docker: run: no sh -c command found" >&2
    exit 127
    ;;
  ps)
    shift
    if [ "${MOCK_DOCKER_PS_FAIL:-}" = "1" ]; then
      echo "Error response from daemon: Cannot connect to the Docker daemon" >&2
      exit 1
    fi
    flist=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --filter)
          flist="$flist$2"$'\n'
          shift 2
          ;;
        *)
          shift
          ;;
      esac
    done
    # Daemon-like filter validation (moby acceptedPsFilterTags): unknown
    # filter names are rejected, not silently ignored.
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      name="${f%%=*}"
      case "$name" in
        id|name|label|status|exited|ancestor|before|health|isolation|network|volume|publish|expose|since|is-task|annotation)
          ;;
        *)
          echo "Error response from daemon: invalid filter '$name'" >&2
          exit 1
          ;;
      esac
    done <<EOF_V
$flist
EOF_V
    # Match sessions.txt lines "<slug> key=value key=value" against all
    # label= filters (AND). Non-label filters: accepted, not applied.
    count=0
    if [ -f "$MOCK_DIR/sessions.txt" ]; then
      while read -r cline; do
        [ -n "$cline" ] || continue
        ok=1
        while IFS= read -r f; do
          case "$f" in
            label=*)
              expr="${f#label=}"
              key="${expr%%=*}"
              if [ "$expr" = "$key" ]; then
                case " $cline " in
                  *" $key="*) ;;
                  *) ok=0 ;;
                esac
              else
                val="${expr#*=}"
                case " $cline " in
                  *" $key=$val "*) ;;
                  *) ok=0 ;;
                esac
              fi
              ;;
          esac
        done <<EOF_F
$flist
EOF_F
        [ "$ok" -eq 1 ] && count=$((count + 1))
      done < "$MOCK_DIR/sessions.txt"
    fi
    i=1
    while [ "$i" -le "$count" ]; do
      printf 'aaaaaaaa-1111-4111-8111-%012d\n' "$i"
      i=$((i + 1))
    done
    exit 0
    ;;
  volume)
    shift
    case "$1" in
      create)
        name="$2"
        [ -f "$MOCK_DIR/volumes.txt" ] || : > "$MOCK_DIR/volumes.txt"
        grep -qxF "$name" "$MOCK_DIR/volumes.txt" 2>/dev/null \
          || printf '%s\n' "$name" >> "$MOCK_DIR/volumes.txt"
        exit 0
        ;;
      ls)
        [ -f "$MOCK_DIR/volumes.txt" ] && cat "$MOCK_DIR/volumes.txt"
        exit 0
        ;;
      rm)
        name="$2"
        printf '%s\n' "$name" >> "$MOCK_DIR/volumes-rm.log"
        if [ -f "$MOCK_DIR/volumes.txt" ]; then
          grep -vxF "$name" "$MOCK_DIR/volumes.txt" \
            > "$MOCK_DIR/volumes.txt.tmp" || :
          mv "$MOCK_DIR/volumes.txt.tmp" "$MOCK_DIR/volumes.txt"
        fi
        exit 0
        ;;
    esac
    echo "mock-docker: unhandled: $*" >&2
    exit 127
    ;;
  info)
    # MOCK_DOCKER_NO_DAEMON=1 simulates a down daemon (silent, rc 1);
    # otherwise the daemon is considered up (rc 0, no output needed).
    if [ "${MOCK_DOCKER_NO_DAEMON:-}" = "1" ]; then
      exit 1
    fi
    exit 0
    ;;
  *)
    echo "mock-docker: unhandled: $*" >&2
    exit 127
    ;;
esac
STUB

  cat > "$MOCK_DIR/bin/splash" <<'STUB'
#!/usr/bin/env bash
# mock splash — `splash serve --model <m> --port <p> [flags...]` runs a real
# background process (sleep) so kill -TERM works; TERM is trapped, logged to
# kills.log and the process exits 0. `splash --version` prints a version.
MOCK_DIR="${MOCK_DIR:?MOCK_DIR not set}"

if [ "$1" = "--version" ]; then
  echo "mock-splash 0.0"
  exit 0
fi

if [ "$1" = "serve" ]; then
  shift
  port=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --port)
        port="$2"
        shift 2
        ;;
      *)
        shift
        ;;
    esac
  done
  if [ -z "$port" ]; then
    echo "mock-splash: serve: missing --port" >&2
    exit 127
  fi
  printf '%s\n' "$$" > "$MOCK_DIR/splash-$port.pid"
  : > "$MOCK_DIR/serve-$port.log"
  sleep 300 &
  sleep_pid=$!
  trap 'echo "TERM $port $(date +%s)" >> "$MOCK_DIR/kills.log"; kill "$sleep_pid" 2>/dev/null; exit 0' TERM
  wait "$sleep_pid"
  exit 0
fi

echo "mock-splash: unhandled: $*" >&2
exit 127
STUB

  cat > "$MOCK_DIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
# mock curl — routes on the URL argument:
#   /health     -> rc 0 iff curl_health.txt == "ok", else rc 7
#   /ready      -> rc 0 iff READY file exists, else rc 7
#   /v1/models  -> prints curl_models.txt, rc 0
#   raw.githubusercontent.com -> prints curl_readme.md (splash README for
#                                generate-models.sh/list-models.sh), rc 0
#                                iff the file exists, else rc 7
#   anything else -> rc 7
MOCK_DIR="${MOCK_DIR:?MOCK_DIR not set}"

url=""
for a in "$@"; do
  case "$a" in
    http*) url="$a" ;;
  esac
done

case "$url" in
  */health*)
    if [ "$(cat "$MOCK_DIR/curl_health.txt" 2>/dev/null)" = "ok" ]; then
      exit 0
    fi
    exit 7
    ;;
  */ready*)
    [ -f "$MOCK_DIR/READY" ] && exit 0
    exit 7
    ;;
  */v1/models*)
    cat "$MOCK_DIR/curl_models.txt" 2>/dev/null
    exit 0
    ;;
  *raw.githubusercontent.com*)
    if [ -f "$MOCK_DIR/curl_readme.md" ]; then
      cat "$MOCK_DIR/curl_readme.md"
      exit 0
    fi
    exit 7
    ;;
  *)
    exit 7
    ;;
esac
STUB

  cat > "$MOCK_DIR/bin/ps" <<'STUB'
#!/usr/bin/env bash
# mock ps — supports only `ps -o lstart= -p <pid>` (the PID-reuse-guard
# query in stop_splash). Reports the current time as the process start
# time; the guard's tolerance window absorbs the drift. Anything else: rc 1.
MOCK_DIR="${MOCK_DIR:?MOCK_DIR not set}"
if [ "$1" = "-o" ] && [ "$2" = "lstart=" ] && [ "$3" = "-p" ] && [ -n "$4" ]; then
  kill -0 "$4" 2>/dev/null || exit 1
  date '+%a %b %e %T %Y'
  exit 0
fi
exit 1
STUB

  cat > "$MOCK_DIR/bin/date" <<'STUB'
#!/usr/bin/env bash
# mock date — delegates to the real date, except the BSD-style
# `date -j -f <fmt> <str> ...` parse form used by the PID-reuse guard,
# which is translated to `<real date> -d <str> ...` (GNU coreutils).
if [ "$1" = "-j" ]; then
  shift
  [ "$1" = "-f" ] || exit 2
  shift
  _fmt="$1"; shift
  _str="$1"; shift
  exec "${MOCK_REAL_DATE:?}" -d "$_str" "$@"
fi
exec "${MOCK_REAL_DATE:?}" "$@"
STUB

  chmod +x "$MOCK_DIR/bin/docker" "$MOCK_DIR/bin/splash" "$MOCK_DIR/bin/curl" \
    "$MOCK_DIR/bin/ps" "$MOCK_DIR/bin/date"
}

# --- Scenario helpers ---------------------------------------------------------

# mock_add_session <slug> — registers one live session container for <slug>,
# carrying the same labels the real launcher attaches (agent-session=true,
# agent-model=<slug>) so `docker ps --filter label=...` matching works.
mock_add_session() {
  printf '%s agent-session=true agent-model=%s\n' "$1" "$1" >> "$MOCK_DIR/sessions.txt"
}

# mock_clear_sessions — removes all live sessions.
mock_clear_sessions() {
  : > "$MOCK_DIR/sessions.txt"
}

# mock_set_health ok|down — controls the mocked /health answer.
mock_set_health() {
  printf '%s\n' "$1" > "$MOCK_DIR/curl_health.txt"
}

# mock_set_ready yes|no — creates/removes the READY file (/ready endpoint).
mock_set_ready() {
  if [ "$1" = "yes" ]; then
    : > "$MOCK_DIR/READY"
  else
    rm -f "$MOCK_DIR/READY"
  fi
}

# mock_write_marker <port> <pid> <start_ts> <model>
# Writes the marker directly into the mocked shared volume, in the exact
# format lib/common.sh marker_write produces (file name per marker_file).
mock_write_marker() {
  printf 'pid=%s\nstart_ts=%s\nport=%s\nmodel=%s\n' "$2" "$3" "$1" "$4" \
    > "$MOCK_DIR/shared/splash-$1.owner"
}

# mock_kills_log — prints the SIGTERM log of the mock splash stubs.
mock_kills_log() {
  cat "$MOCK_DIR/kills.log"
}
