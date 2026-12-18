# claude-agent-stack

Мультиагентний Docker-стек: Claude Code (`pic`) та pi (`pid`) працюють в ефемерних контейнерах (`docker run --rm`) поруч із локальним LLM-сервером splash. Splash нативно підтримує Anthropic Messages API — для `pic` проксі не потрібен; `pid` підключає pi через OpenAI-completions (`models.json` у томі). Моделі піднімаються за запитом і вимикаються автоматично за бездіяльністю.

## Архітектура

```
Термінал
  │  pic | pid [--model <slug>] [аргументи агента...]
  ▼
ensure_splash <slug>                        (lib/splash.sh)
  │  порт уже слухає (/health)?
  │    ├─ так, модель збігається → користуємось як є (маркер НЕ пишемо: сервер не наш)
  │    ├─ так, інша модель       → помилка (не втручаємось у чужий сервер)
  │    └─ ні ↓
  ▼
splash serve --model <id> --port <port>     (nohup; лог → ${TMPDIR}/splash-serve.log)
  │  wait_ready: /health + /ready, опитування кожні 5 с (≤ SPLASH_READY_TIMEOUT=600 с)
  ▼
маркер власності splash-<port>.owner → том agent-shared
  │    поля: pid=, start_ts=, port=, model=
  ▼
docker run -it --rm --net=host              мітки: agent-session=true,
  │                                         agent-model=<slug>,
  │                                         agent-project=<name>
  ▼
контейнер вийшов (--rm)
  │
  ▼
spawn_idle_timer <slug>                     (lib/lifecycle.sh)
  │    detached-субшел: sleep IDLE_SHUTDOWN_SEC (180) + timer_check
  ▼
timer_check <slug> (при спрацюванні):
  │  • живі сесії (docker ps за мітками) > 0 → нічого не робимо
  │  • маркера немає → сервер зовнішній, не чіпаємо
  │  • PID-reuse guard: ps lstart vs start_ts із маркера
  ▼
SIGTERM splash (graceful drain) + видалення маркера
```

Ключові принципи:

- **Мітки = база даних сесій.** Кожен контейнер несе `agent-session=true`, `agent-model=<slug>`, `agent-project=<name>`. Жодного реєстру на хості: контейнер помер (`--rm`) — запис зник сам. Self-healing: будь-яка перевірка запитує Docker у момент рішення.
- **Маркери власності.** Splash, піднятий стеком, пише `splash-<port>.owner` (pid/start_ts/port/model) у томі `agent-shared`. Гасимо SIGTERM лише те, що підняли самі; ручний `splash serve` (без маркера) — ніколи.
- **Stateless таймер.** Detached-субшел без файлів і демонів. Рішення приймається ПРИ СПРАЦЮВАННІ: якщо за 180 с почалась нова сесія — вимкнення автоматично скасовується. Кілька таймерів для одного slug безпечно (кожен перепровіряє стан, перший зупиняє, решта бачать «немає маркера» і no-op).
- **PID-reuse guard.** Перед SIGTERM `stop_splash` порівнює час старту процесу (`ps -o lstart`) із `start_ts` із маркера: якщо pid перезапускався — не вбиваємо (захист від reuse).
- **Graceful SIGTERM.** Splash отримує SIGTERM і робить drain; жодного SIGKILL зі сторони стеку.

## Слід на хості

| Де | Що | Примітки |
|---|---|---|
| Хост | `~/.local/bin/pic`, `~/.local/bin/pid` | лончери (install.sh; попередня версія лишається як `.bak`) |
| Хост | `~/.claude/settings.json` | запис `statusLine` (⚡ tok/s; бек-ап `.bak-agent-stack`; чужий statusLine не чіпається) |
| Хост | `~/.claude/skills/` | дефолтні skills стеку + маніфест `.agent-stack-skills`; власні skills користувача не чіпаються |
| Хост | `~/.local/share/claude-agent-stack/` | копія `lib/`, `catalog/`, `agents/`, `.env.example` |
| Хост | один запис PATH у `~/.zshrc` | маркер `# agent-stack PATH` + рядок export |
| Хост (опційно) | `.env` | у каталозі проєкту (`$PWD/.env`, має пріоритет) або в корені стеку |
| Хост (часові файли) | `${TMPDIR}/splash-serve.log`, `${TMPDIR}/splash-models-cache.txt` | лог splash; кеш `list-models.sh` |
| Docker (диск VM) | образи `claude-agent`, `pi-agent` | будуються install.sh |
| Docker (диск VM) | томи `claude-agent-state`, `pi-agent-state`, `agent-shared` | живуть у диску Docker VM, невидимі для хост-ФС |
| Ефемерне | idle-таймери | detached-субшели; зникають після перевірки |
| Поза Docker | процеси `splash serve` | звичайні хост-процеси (nohup); стан — лише в маркерах тома |

ЖОДНИХ launchd-агентів, PID-файлів, реєстр-контейнерів чи state-JSON на хості немає.

## Томи

| Том | Куди монтується | Призначення |
|---|---|---|
| `claude-agent-state` | `/home/node/.claude` (`CLAUDE_CONFIG_DIR`) | settings, історія, todos Claude Code + засіяні дефолтні skills (`skills/`) + глобальні правила (`CLAUDE.md`) |
| `pi-agent-state` | `/home/node/.pi` (PI_HOME) | `agent/settings.json`, `agent/models.json`, extensions, skills, `AGENTS.md` + рантайм-дані pi (сесії) |
| `agent-shared` | `/s` у helper-контейнері alpine | маркери власності splash `splash-<port>.owner` |

Томи спільні для всіх проєктів (сесії розрізняються міткою `agent-project`). Backup/інспекція:

```bash
docker run --rm -v claude-agent-state:/data alpine sh   # далі: ls /data, tar…
```

У томі `pi-agent-state` також містяться плагіни pi (сіє `seed-state.sh`), зокрема розширення **safety-gate**: перед `docker run`, `docker exec` та `docker build` воно питає підтвердження — це вектори втечі з контейнера, коли змонтовано Docker socket.

**Глобальні правила Claude Code** (`pic`): стек постачає `agents/claude/plugins/AGENTS.md` — план → підтвердження → виконання; git-команди (крім `git status`) та SQL/БД лише з підтвердженням. Сідинг кладе його в том `claude-agent-state` як `CLAUDE.md` — user-level файл, який Claude Code читає щосесії в кожному проєкті.

Крім тексту, діють і **жорсткі hooks** (дзеркало host-налаштувань `~/.claude/settings.json`): `agents/claude/plugins/hooks/git-ask.js` та `sql-ask.js` сіються у том `hooks/`, а `agent-stack-settings.json` (permissions.ask для БД-клієнтів/MCP + PreToolUse hooks) — у корінь config-dir; лончер `pic` передає його через `--settings` (session-рівень ПОверх user/project settings — власні налаштування контейнера не чіпаються). Увага: за workspace-trust Claude Code ховає hooks із settings-файлів, доки не підтверджено довіру до теки проєкту (діалог з'являється один раз на теку) — так само, як на хості.

Уся сідинг-логіка для правил/hooks — **copy-if-absent**: немає файлу в томі — береться з пакету; є (ваші правки або після перевстановлення) — залишається та, що є. (Skills, як і раніше, перезаписуються при оновленні.)

## Встановлення

Вимоги:

- macOS (усі скрипти — bash 3.2+: без `declare -A`, `${var,,}`, `mapfile`);
- Docker: OrbStack або Docker Desktop (свіжі версії — потрібен `--net=host`);
- splash: `brew install incoai/tap/splash`.

```bash
./install.sh                              # обидва агенти (замовчування)
./install.sh --agent claude               # лише pic
./install.sh --agent pi --skip-image-build  # лише файли, без побудови образів
```

Що робить install.sh (9 кроків):

1. Перевіряє Docker (за потреби стартує OrbStack/Docker Desktop, чекає до `INSTALL_DOCKER_TIMEOUT_SEC` с, деф. 60 — корисно для CI / швидкого фолбеку без Docker; без Docker — лише `--skip-image-build`).
2. Копіює `lib/`, `catalog/`, `agents/` у `~/.local/share/claude-agent-stack/`.
3. Створює томи (`agent-shared` + залежно від `--agent`).
4. Будує образи `claude-agent` / `pi-agent` (ARG `NPM_CACHE_BUST`; пропускається з `--skip-image-build`). Обидва Dockerfile приймають `--build-arg`-піни для відтворюваних збірок: `NODE_IMAGE`, `CLAUDE_CODE_VERSION` / `PI_VERSION`, `UV_IMAGE`, `DOCKER_CLI_IMAGE` (дефолти = latest, поточна поведінка).
5. Сіє томи стану: `claude-agent-state` — дефолтними skills (`agents/claude/seed-claude-state.sh`), `pi-agent-state` — плагінами pi (`seed-state.sh`).
6. Встановлює лончери `~/.local/bin/pic`, `~/.local/bin/pid` (`.bak` старої версії; smoke-тест `--help`).
7. Налаштовує **Claude Code на хості**: (а) merge-копіює дефолтні skills у `~/.claude/skills/` (однакові імена перезаписуються, власні skills користувача ніколи не видаляються; маніфест `.agent-stack-skills` для surgical-uninstall); (б) statusLine (⚡ tok/s — хост-аналог pi-розширення `speed-meter`): обережний merge у `~/.claude/settings.json` через node (бек-ап `.bak-agent-stack`; ВЛАСНИЙ statusLine користувача ніколи не перезаписується — лише попередження; без node — інструкція вручну).
8. Додає запис PATH у `~/.zshrc` (пропускає, якщо `~/.local/bin` уже у PATH).
9. Створює `.env` з `.env.example` (chmod 600) і попереджає про старі аліаси `pic`/`pid`.

`.env`:

- створюється автоматично; вручну: `cp .env.example .env && chmod 600 .env`;
- `ANTHROPIC_AUTH_TOKEN=dummy` працює локально (splash не вимагає справжнього токена);
- опційні ключі інструментів (напр. `BRAVE_API_KEY` для `web_search` у pi);
- файл парситься ЯК ДАНІ (по черзі кожен рядок у форматі `KEY=VALUE`), ніколи не source/eval: deny-list (`PATH`, `HOME`, `LD_*`, `DYLD_*` тощо) відкидається, вивід — файл chmod 600, передається docker через `--env-file` (значення не світяться у `ps`);
- значення `ANTHROPIC_*` передаються через тимчасовий `--env-file` (chmod 600), який видаляється після виходу — у `ps` хоста вони не з'являються; значення проєктного `.env` об'єднуються зі змінними лончера, пріоритет — у змінних лончера.

## Використання

```bash
pic                        # Claude Code, модель за замовчуванням (qwen4)
pic --model flash          # інша модель з каталогу
pic gc                     # зупинити splash-сервери без живих сесій
pic --continue             # будь-які інші аргументи йдуть у claude без змін
pic --help

pid                        # pi, та сама модель за замовчуванням
pid --model qwen36
pid gc
pid --help
```

Змінні середовища лончерів: `PIC_DEFAULT_MODEL` / `PID_DEFAULT_MODEL` (дефолтна модель), `PIC_IMAGE` (деф. `claude-agent`), `PID_IMAGE` (деф. `pi-agent`), `PI_STATE_IMAGE` (деф. `alpine`), `AGENT_STACK_HOME` (корінь стеку), `IDLE_SHUTDOWN_SEC` (деф. 180), `SPLASH_READY_TIMEOUT` (деф. 600), `SPLASH_FOREIGN_READY_TIMEOUT` (деф. 60 — скільки чекати на зовнішній splash-сервер, що ще завантажує ваги; збільшуйте для великих моделей).

`pid` під час кожного запуску переписує `settings.json`/`models.json` у томі `pi-agent-state` (конфігурація моделі — у томі, хост лишається чистим).

**Context7 MCP** (актуальна документація бібліотек для `pic`): кожна сесія `pic` автоматично отримує hosted MCP-сервер Context7 (`https://mcp.context7.com/mcp`) через `--mcp-config` з тимчасового файла, який монтується в контейнер лише для читання. Якщо у `.env` задано `CONTEXT7_API_KEY=<ключ>` — запити йдуть з Bearer-заголовком (вищі ліміти); без ключа MCP працює **анонімно** (низькі ліміти). Ключ ніколи не з'являється в аргументах docker і видаляється разом із тимчасовим файлом після завершення сесії. Ключі створюються в [Context7 dashboard](https://context7.com/dashboard).

Після встановлення statusLine Claude Code показує швидкість генерації останньої відповіді: `⚡ 42.3 tok/s · модель · каталог · ctx %` — хост-аналог pi-розширення `speed-meter`. Оновлюється після завершення кожної відповіді (live-оновлення під час стрімінгу недоступне платформно); швидкість рахується як Δ output-токенів / Δ часу API між двома викликами, стан — у tmpdir.

Перший запуск моделі = завантаження ваг та draft + warmup — може зайняти кілька хвилин. Лончер друкує статус і чекає `/ready` (до `SPLASH_READY_TIMEOUT`); детальний прогрес завантаження — у файлі логу:

```bash
tail -f "${TMPDIR:-/tmp}/splash-serve.log"
```

Список усіх моделей, які взагалі підтримує splash upstream (кеш 24 год):

```bash
catalog/list-models.sh                      # таблиця: модель | GGUF ID | MLX ID
catalog/list-models.sh --format ids         # лише GGUF ID
catalog/list-models.sh --format tsv|json
catalog/list-models.sh --refresh            # ігнорувати кеш
```

Увага: це upstream-список з README incoai/splash; локальний каталог стеку — `catalog/models.conf`.

## Каталог моделей

`catalog/models.conf` (формат запису: `slug|model_id|port|flags|note`):

| slug | model_id | порт | flags | нотатка |
|---|---|---|---|---|
| `qwen4` | `unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M` | 8000 | `--activations bf16` | дефолтна модель |
| `qwen36` | `unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M` | 8001 | `--activations auto` | найшвидша: 175 tok/s на M5 Pro |
| `qwen38` | `unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M` | 8002 | `--activations auto` | контекст auto: планувальник пам'яті |
| `inkling` | `unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M` | 8003 | `--activations bf16` | легка: 68–79 tok/s |
| `flash` | `ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF:Q2_0` | 8004 | `--activations auto` | експериментальний квант Q2_0 |
| `flint` | `unsloth/flint-GGUF:UD-Q4_K_XL` | 8005 | `--activations auto` | без YaRN: нативне вікно = максимум |
| `ornith` | `unsloth/Ornith-1.5-122B-GGUF:UD-Q4_K_XL` | 8006 | — | 122B: ~80 ГБ ОЗП, не для 48 ГБ |

Як додати модель:

1. `catalog/models.conf` — запис `slug|model_id|port|flags|note` (slug — `[a-z0-9-]+`, унікальні slug і порти; перевіряє `catalog_validate`).
2. `agents/pi/pi-models.conf` — tuning для pi: `slug|context_window|max_tokens|reserve_tokens|keep_recent_tokens|model_name` (обов'язково, інакше `pid` відмовиться для цього slug).
3. Перевірити: `bash tests/run.sh`.

Не перевизначайте без потреби те, що splash налаштовує для сімейства сам (`--activations`, `--kv-format`, draft DFlash2).

## Життєвий цикл моделі

1. **Grace-період**: `IDLE_SHUTDOWN_SEC=180` (перевизначається з env). Після виходу контейнера `spawn_idle_timer` ставить detached-таймер.
2. **При спрацюванні** таймер питає Docker про живі сесії цієї моделі: `docker ps --filter agent-session=true --filter agent-model=<slug>`. Хоча б один живий контейнер — інстанс іншого проєкту чи іншого агента на тій самій моделі — вимкнення скасовується.
3. Немає сесій і немає маркера → сервер зовнішній (хтось запустив `splash serve` вручну) → не чіпаємо.
4. Є маркер → `stop_splash`: `kill -0` (pid живий?), PID-reuse guard (`ps lstart` vs `start_ts`), SIGTERM (splash робить drain), видалення маркера. SIGTERM лише за наявності маркера — тобто лише тому серверу, який підняв стек.
5. **Останній рубіж** — власний механізм splash: `--idle-release` (деф. `10m`, див. атрибуцію нижче): без запитів протягом цього часу рушій звільняє пам'ять ваг і prefix-cache, навіть якщо наш маркер втрачено. Ручний варіант — `POST /v1/memory/release`.

## Обмеження

- **SIGKILL лончера** (наприклад, `kill -9` під час сесії) → idle-таймер не поставлено → сервер висить, доки не спрацює інший таймер для цієї ж моделі (він перевірить сесії) або доки ви не виконаєте `pic gc` / `pid gc`.
- **`--net=host`** на macOS вимагає свіжого Docker Desktop / OrbStack (стара версія Docker Desktop host-networking не підтримує).
- **Ручний splash на каталожному порту** ніколи не зупиняється автоматично — свідомо: без маркера не чіпаємо чуже. Зупиняйте вручну: `pkill -f "splash serve.*--port <порт>"`.
- **Томи не видаляються деінсталером** без `--purge-volumes` (дані сесій зберігаються).
- Якщо порт каталогу вже обслуговує ІНШУ модель, `pic`/`pid` відмовляються стартувати («не втручаємось у чужий сервер»).
- **Тайм-аут старту splash**: якщо `wait_ready` не встиг, лончер все одно пише маркер власності — повільно-завантажений сервер автоматично прибере `pic gc` / idle-таймер, щойно стане бездіяльним; стан перевірте: `pic gc`.
- **Потрібен TTY**: лончери використовують `docker run -it` — у CI/скриптованому використанні без TTY буде помилка «input device is not a TTY».
- **Проєктний `.env` ін'єктується цілком**: `.env` у поточному каталозі потрапляє в середовище контейнера повністю — не запускайте агентів у репозиторіях, де `.env` містить продакшн-секрети (агент може прочитати їх через env).
- **Гонка idle-таймера (вузьке вікно)**: теоретично таймер може спрацювати між підтвердженням готовності сервера та фактичним стартом контейнера агента (затримка pull/старту образу); drain splash переважно це маскує. Якщо все ж почне турбувати — збільшьте `IDLE_SHUTDOWN_SEC`.

## Розробка

Структура каталогу:

```
.
├── install.sh / uninstall.sh
├── .env.example
├── lib/
│   ├── common.sh        # константи, .env-парсер, маркери, лончер-хелпери
│   ├── splash.sh        # ensure_splash / wait_ready / stop_splash (PID-reuse guard)
│   └── lifecycle.sh     # session_count, timer_check, spawn_idle_timer, splash_gc
├── catalog/
│   ├── models.conf      # каталог моделей (source як дані, bash 3.2)
│   └── list-models.sh   # upstream-список моделей splash (кеш 24 год)
├── agents/
│   ├── claude/
│   │   ├── pic.sh       # лончер pic
│   │   ├── seed-claude-state.sh  # сідинг дефолтних skills у claude-agent-state
│   │   ├── plugins/
│   │   │   ├── skills/  # дефолтні skills Claude Code (codebase-search, planning,
│   │   │   │            # refactoring, python, docker, debugging, testing,
│   │   │   │            # review, documentation)
│   │   │   └── speed-statusline.js  # statusLine для Claude Code: ⚡ tok/s (host-side)
│   │   └── Dockerfile   # образ claude-agent (@anthropic-ai/claude-code)
│   └── pi/
│       ├── pid.sh       # лончер pid
│       ├── pi-models.conf  # pi-tuning на slug
│       ├── seed-state.sh   # сідинг плагінів у pi-agent-state
│       ├── Dockerfile   # образ pi-agent (@earendil-works/pi-coding-agent)
│       └── plugins/     # extensions/, skills/, AGENTS.md (+ README.md, довідкові txt)
└── tests/
    ├── run.sh           # офлайн-тести
    └── mock_docker.sh   # моки docker/splash/curl
```

Тести (без реального Docker, splash і мережі — усе через моки `tests/mock_docker.sh`):

```bash
bash tests/run.sh        # з кореня репозиторію; 21 тест-функція, 91 асерція
```

Рекомендація: проганяйте `shellcheck` перед комітами — скрипти вже містять точкові директиви (`# shellcheck disable=…`) для свідомо unquoted-змінних аргументів.

## Деінсталяція

```bash
./uninstall.sh                           # лончери + PATH + встановлена копія
./uninstall.sh --agent pi                # лише pid
./uninstall.sh --purge-images            # + образи claude-agent/pi-agent
./uninstall.sh --purge-volumes --yes     # + томи (безпосередньо, без запиту)
```

Що чистить:

- `~/.local/bin/pic`, `~/.local/bin/pid` (і `.bak`);
- запис PATH з `~/.zshrc` (резервна копія: `~/.zshrc.bak-agent-stack`);
- запис `statusLine` з `~/.claude/settings.json` — ЛИШЕ якщо він вказує на наш `speed-statusline.js` (сurgical-видалення ключа, бек-ап `.bak-agent-stack`; чужий statusLine не чіпається);
- дефолтні skills з `~/.claude/skills/` — ЛИШЕ ті, що в маніфесті `.agent-stack-skills` (власні skills користувача не чіпаються; без маніфесту — нічого не видаляється);
- `~/.local/share/claude-agent-stack/`;
- за прапорцями: образи (`--purge-images`) та томи (`--purge-volumes`; в інтерактивному режимі питає підтвердження, у неінтерактивному — вимагає `--yes`). `--purge-volumes` поважає `--agent`: `claude` — лише `claude-agent-state`, `pi` — лише `pi-agent-state`, обидва — усі три, включно з `agent-shared` (маркери власності; видаляється лише разом з обома).

Постійних контейнерів не лишається (лончери запускають все з `--rm`). Зовнішній сервер splash uninstall НЕ зачіпає — перевірте: `pgrep -fl "splash serve"`.

## Подяки / атрибуція

- Плагіни pi (`agents/pi/plugins/`: extensions, skills, `AGENTS.md`) перенесено з **cardinalus/pi_docker_agent**, commit `c799506b291097cd4709261ab1b312beba111eb6` (2026-12-12).
- Документація splash — **incoai/splash**: `docs/server.md` (у т.ч. `--idle-release`), `docs/api.md` (у т.ч. `POST /v1/memory/release`).
- Патерни `.env`-парсингу (hard-parser, chmod-before-mv, deny-list) та лончерів — pi_docker_agent.