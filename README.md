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
splash serve --model <id> --port <port>     (detached-сесія: perl setsid +
  │                                         trap INT/HUP/QUIT/TSTP; лог → ${TMPDIR}/splash-serve.log)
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
- **Stateless таймер.** Detached-субшел без файлів і демонів. Рішення приймається ПРИ СПРАЦЮВАННІ: якщо за 180 с почалась нова сесія — вимкнення автоматично скасовується. Кілька таймерів для одного slug безпечно (кожен перепровіряє стан, перший зупиняє, решта бачать «немає маркера» і no-op). Таймер повністю незалежний від термінала (ігнорує SIGHUP + `disown`) — **термінал-хазяїн сервера тримати не потрібно**.
- **Відривний сервер.** splash запускається в окремій сесії/процес-групі (perl `POSIX::setsid`) з проігнорованими `INT/QUIT/TSTP/HUP` (SIG_IGN успадковується крізь exec) — Ctrl-C і навіть закриття термінала в IDE, який посилає TERM/INT на процес-групу (JetBrains/Android Studio; Terminal.app шле лише SIGHUP), не вбиває сервер. SIGTERM лишається дефолтним — це сигнал graceful-зупинки `stop_splash`. Без perl — фолбек: лише trapaми (TERM на групу все ще небезпечний; рідкісний випадок).
- **PID-reuse guard.** Перед SIGTERM `stop_splash` порівнює час старту процесу (`ps -o lstart`) із `start_ts` із маркера: якщо pid перезапускався — не вбиваємо (захист від reuse).
- **Veto-гейт + форензік-лог.** Безпосередньо перед SIGTERM `stop_splash` перераховує живі сесії (гейт від lifecycle): сесії є або Docker недоступний → зупинка ВІДХИЛЯЄТЬСЯ (fail-safe). Усі рішення (запуски, вердикти таймера/gc, SIGTERM, veto) дописуються в `${TMPDIR}/splash-stack.log` — після факту видно «хто, коли і чому зупинив сервер».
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
| Хост (часові файли) | `${TMPDIR}/splash-serve.log`, `${TMPDIR}/splash-models-cache.txt`, `${TMPDIR}/splash-stack.log` | лог splash; кеш `list-models.sh`; форензік-лог рішень зупинок стеку |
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

Що робить install.sh (10 кроків):

1. Перевіряє Docker (за потреби стартує OrbStack/Docker Desktop, чекає до `INSTALL_DOCKER_TIMEOUT_SEC` с, деф. 60 — корисно для CI / швидкого фолбеку без Docker; без Docker — лише `--skip-image-build`).
2. Копіює `lib/`, `catalog/`, `agents/` у `~/.local/share/claude-agent-stack/` **через staging**: спочатку копіює у temp-каталог (та сама ФС), там генерує і валідує `models.conf`, і лише потім атомарно замінює каталоги з бек-апом `.<name>.old` і rollback'ом у разі збою — стан «встановлено наполовину» неможливий.
3. Питає дефолтну модель (інтерактивний вибір зі списку каталогу; або `--default-model <slug>`; без TTY — зберігає наявну з `agent-stack.conf` або бере першу з каталогу) і записує її у `~/.local/share/claude-agent-stack/agent-stack.conf` (`DEFAULT_MODEL=<slug>`).
4. Створює томи (`agent-shared` + залежно від `--agent`).
5. Будує образи `claude-agent` / `pi-agent` (передає ЛИШЕ ARG `NPM_CACHE_BUST`; пропускається з `--skip-image-build`). Обидва Dockerfile ТАКОЖ приймають `--build-arg`-піни для відтворюваних збірок — `NODE_IMAGE`, `CLAUDE_CODE_VERSION` / `PI_VERSION`, `UV_IMAGE`, `DOCKER_CLI_IMAGE` (дефолти = latest) — але install.sh їх НЕ передає: піни для ручних `docker build`.
6. Сіє томи стану: `claude-agent-state` — дефолтними skills (`agents/claude/seed-claude-state.sh`), `pi-agent-state` — плагінами pi (`seed-state.sh`).
7. Встановлює лончери `~/.local/bin/pic`, `~/.local/bin/pid` (`.bak` старої версії; smoke-тест `--help`).
8. Налаштовує **Claude Code на хості**: (а) merge-копіює дефолтні skills у `~/.claude/skills/` (однакові імена перезаписуються, власні skills користувача ніколи не видаляються; маніфест `.agent-stack-skills` для surgical-uninstall); (б) statusLine (⚡ tok/s — хост-аналог pi-розширення `speed-meter`): обережний merge у `~/.claude/settings.json` через node (бек-ап `.bak-agent-stack`; ВЛАСНИЙ statusLine користувача ніколи не перезаписується — лише попередження; без node — інструкція вручну).
9. Додає запис PATH у `~/.zshrc` (пропускає, якщо `~/.local/bin` уже у PATH).
10. Створює `.env` з `.env.example` (chmod 600) і попереджає про старі аліаси `pic`/`pid`.

`.env`:

- створюється автоматично; вручну: `cp .env.example .env && chmod 600 .env`;
- `ANTHROPIC_AUTH_TOKEN=dummy` працює локально (splash не вимагає справжнього токена);
- опційні ключі інструментів (напр. `BRAVE_API_KEY` для `web_search` у pi);
- файл парситься ЯК ДАНІ (по черзі кожен рядок у форматі `KEY=VALUE`), ніколи не source/eval: deny-list (`PATH`, `HOME`, `LD_*`, `DYLD_*` тощо) відкидається, вивід — файл chmod 600, передається docker через `--env-file` (значення не світяться у `ps`);
- опційний allowlist `AGENT_ENV_ALLOW=KEY1,KEY2` (кома, пробіли ігноруються): якщо задано — у контейнер потрапляють ЛИШЕ перелічені ключі (deny-list лишається вищим за пріоритетом);
- прозорість: після парсингу лончер друкує info-рядок з іменами ін'єктованих KEY (**ніколи значень**) — що саме `.env` додав у середовище контейнера;
- значення `ANTHROPIC_*` передаються через тимчасовий `--env-file` (chmod 600), який видаляється після виходу — у `ps` хоста вони не з'являються; значення проєктного `.env` об'єднуються зі змінними лончера, пріоритет — у змінних лончера.

## Використання

```bash
pic                        # Claude Code, дефолтна модель
pic --model                # інтерактивний вибір моделі зі списку каталогу
pic --model <slug>         # конкретна модель із каталогу (без меню)
pic gc                     # зупинити splash-сервери без живих сесій
pic --continue             # будь-які інші аргументи йдуть у claude без змін
pic --help

pid                        # pi, та сама модель за замовчуванням
pid --model
pid --model <slug>
pid gc
pid --help
```

**Дефолтна модель** задається під час встановлення: install.sh показує список моделей каталогу і записує вибір у `~/.local/share/claude-agent-stack/agent-stack.conf` (`DEFAULT_MODEL=<slug>`); або неінтерактивно — `./install.sh --default-model <slug>`. Пріоритет при запуску: `--model <slug>` → `--model` (меню) → `PIC_DEFAULT_MODEL` / `PID_DEFAULT_MODEL` → `DEFAULT_MODEL` з `agent-stack.conf` → `qwen4` → перший запис каталогу.

Змінні середовища лончерів: `PIC_DEFAULT_MODEL` / `PID_DEFAULT_MODEL` (дефолтна модель; перевизначають `agent-stack.conf`), `PIC_IMAGE` (деф. `claude-agent`), `PID_IMAGE` (деф. `pi-agent`), `PI_STATE_IMAGE` (деф. `alpine`), `PID_DOOD` (деф. `0` — docker.sock у контейнер pi НЕ монтується; `1` увімкнути DooD: сокет = повний доступ до Docker-демона = втеча з піску, лончер попереджає), `AGENT_ENV_ALLOW` (allowlist KEY-ів з `.env`: якщо задано — ін'єктується лише перелічені), `AGENT_STACK_HOME` (корінь стеку), `IDLE_SHUTDOWN_SEC` (деф. 180), `SPLASH_READY_TIMEOUT` (деф. 600), `SPLASH_FOREIGN_READY_TIMEOUT` (деф. 60 — скільки чекати на зовнішній splash-сервер, що ще завантажує ваги; збільшуйте для великих моделей), `SPLASH_DEFAULT_FLAGS` (ГЛОБАЛЬні flags `splash serve` для КОЖНОГО сервера — лише модель-незалежні; деф. `--language-only --max-memory 25G --max-cache-disk 0 --state-format bf16 --max-concurrent-requests 3` — наслідки в «Обмеженнях»; порожнє значення вимикає, довільне — перевизначає; ПЕР-МОДЕЛЬні flags (поле 4 запису каталогу, зокрема родинний `--kv-format`) дописуються ПІСЛЯ дефолтів).

`pid` під час кожного запуску переписує `settings.json`/`models.json`/`mcp.json` у томі `pi-agent-state` (конфігурація моделі — у томі, хост лишається чистим). Якщо в томі лишились живі сесії ІНШИХ моделей, `pid` попереджає перед перезаписом (last-writer-wins: після завершення цих сесій їхні подальші запити підуть до нової моделі).

**Context7 MCP** (актуальна документація бібліотек для `pic`): кожна сесія `pic` автоматично отримує hosted MCP-сервер Context7 (`https://mcp.context7.com/mcp`) через `--mcp-config` з тимчасового файла, який монтується в контейнер лише для читання. Якщо у `.env` задано `CONTEXT7_API_KEY=<ключ>` — запити йдуть з Bearer-заголовком (вищі ліміти); без ключа MCP працює **анонімно** (низькі ліміти). Ключ ніколи не з'являється в аргументах docker і видаляється разом із тимчасовим файлом після завершення сесії. Ключі створюються в [Context7 dashboard](https://context7.com/dashboard).

Для `pid` Context7 реєструється як user-level MCP-сервер: лончер при кожному запуску переписує `mcp.json` у томі `pi-agent-state` (у контейнері pi бачить його як `/home/node/.pi/agent/mcp.json`). Якщо `CONTEXT7_API_KEY` є в `.env` — у конфізі зберігається лише посилання `Bearer ${CONTEXT7_API_KEY}` (pi розв'язує змінну на конекті; ключ не осідає в томі), інакше — анонімний конфіг без headers (низькі ліміти). Додали або прибрали ключ — перезапустіть `pid`, і режим підхопиться автоматично. Верифікація: `pi mcp list` у контейнері або `/mcp` у сесії. Увага: `pic`, `pid` і хостовий pi спільно витрачають квоту одного ключа (безкоштовно — 1000 викликів/міс).

Після встановлення statusLine Claude Code показує швидкість генерації останньої відповіді: `⚡ 42.3 tok/s · модель · каталог · ctx %` — хост-аналог pi-розширення `speed-meter`. Оновлюється після завершення кожної відповіді (live-оновлення під час стрімінгу недоступне платформно); швидкість рахується як Δ output-токенів / Δ часу API між двома викликами, стан — у tmpdir.

Перший запуск моделі = завантаження ваг та draft + warmup — може зайняти кілька хвилин. Лончер друкує статус і чекає `/ready` (до `SPLASH_READY_TIMEOUT`); детальний прогрес завантаження — у файлі логу:

```bash
tail -f "${TMPDIR:-/tmp}/splash-serve.log"
```

Список усіх моделей, які взагалі підтримує splash upstream. Ланцюжок джерел:
кеш 24 год → мережа → застарілий кеш → **vendor-снапшот**
`catalog/splash-models-snapshot.tsv` (закомічений TSV без парсингу — стійкий
до зміни формату таблиці upstream і до повної відсутності мережі):

```bash
catalog/list-models.sh                      # таблиця: модель | GGUF ID | MLX ID
catalog/list-models.sh --format ids         # лише GGUF ID
catalog/list-models.sh --format tsv|json
catalog/list-models.sh --refresh            # ігнорувати кеш
```

Увага: це upstream-список з README incoai/splash. Локальний каталог стеку
(`catalog/models.conf`) генерується з цього списку під час install.sh —
див. «Каталог моделей» нижче.

## Каталог моделей

`catalog/models.conf` — **генерований** файл (у `.gitignore`): install.sh
будує його з upstream-списку Splash (`catalog/list-models.sh`; ланцюжок
джерел — кеш 24 год → мережа → застарілий кеш → vendor-снапшот
`catalog/splash-models-snapshot.tsv`) під час кожного
встановлення/оновлення через `catalog/generate-models.sh`, merge-ючи з
попередньою копією:

- записи моделей, які є в upstream, **зберігаються** (slug, порт, flags,
  note — ручна curation недоторканна); виняток: якщо flags ПОРОЖНІ (= не
  курсовані) і родина моделі має відомий 4-bit KV, генератор сіє відповідний
  токен (міграція; явні значення, включно з `--kv-format`, завжди перемагають);
- нові моделі отримують slug, похідний від назви (напр. `Qwen4-35B-A3B` →
  `qwen4-35b-a3b`; групи на кшталт `(including ...)` відкидаються),
  наступний вільний порт (старт від 8000), flags — родинний 4-bit KV
  (`--kv-format nvfp4` для Qwen4-35B-A3B, `q4_gs32_zpf16` для Muse Glimmer;
  інші родини — порожньо = дефолтний int8 Splash), note = upstream-назва;
- моделі, яких уже немає в upstream, з каталогу **прибираються** (генератор
  згадує їх у виводі);
- `agents/pi/pi-models.conf` **доповнюється** (append-only) tuning-записами
  для нових slug (дефолти: контекст 128K); наявні записи (уключині
  curated-значення) не чіпаються.

Формат запису: `slug|model_id|port|flags|note` (slug — `[a-z0-9-]+`, slug
і порти унікальні; перевіряє `catalog_validate`). Не редагуйте
`models.conf` вручну: правки буде перезаписано наступним
встановленням/оновленням. Моделі поза upstream у каталог не потрапляють —
джерел моделей є лише upstream Splash.

Перегенерувати каталог вручну (напр. щоб переглянути майбутні зміни):

```bash
catalog/generate-models.sh                                      # upstream -> stdout
catalog/generate-models.sh --prev <old.conf> --out <new.conf>   # з merge
```

Опції: `--out FILE` (куди записати), `--pi-conf FILE` (доповнити pi-tuning),
`--prev FILE` (merge-база), `--tsv FILE` (готовий список `назва<TAB>GGUF<TAB>MLX`
замість запитів до upstream — для тестів/офлайну).

Не перевизначайте без потреби те, що splash налаштовує для сімейства сам
(`--activations`, draft DFlash2); `--kv-format` стек задає свідомо ПЕР-МОДЕЛЬНО
через flags записів каталогу (сідинг за родиною в generate-models.sh;
див. «Обмеження» — 4-bit KV splash відхиляє для інших родин).

## Життєвий цикл моделі

1. **Grace-період**: `IDLE_SHUTDOWN_SEC=180` (перевизначається з env). Після виходу контейнера `spawn_idle_timer` ставить detached-таймер — він переживає і вихід лончера, і закриття термінала (термінал-хазяїн тримати не потрібно).
2. **При спрацюванні** таймер питає Docker про живі сесії цієї моделі: `docker ps --filter agent-session=true --filter agent-model=<slug>`. Хоча б один живий контейнер — інстанс іншого проєкту чи іншого агента на тій самій моделі — вимкнення скасовується.
3. Немає сесій і немає маркера → сервер зовнішній (хтось запустив `splash serve` вручну) → не чіпаємо.
4. Є маркер → `stop_splash`: `kill -0` (pid живий?), PID-reuse guard (`ps lstart` vs `start_ts`), **veto-гейт (останній перерахунок сесій перед SIGTERM; сесії є або Docker недоступний → відмова)**, SIGTERM (splash робить drain), видалення маркера. SIGTERM лише за наявності маркера — тобто лише тому серверу, який підняв стек. Кожне рішення дописується в `${TMPDIR}/splash-stack.log`.
5. **Останній рубіж** — власний механізм splash: `--idle-release` (деф. `10m`, див. атрибуцію нижче): без запитів протягом цього часу рушій звільняє пам'ять ваг і prefix-cache, навіть якщо наш маркер втрачено. Ручний варіант — `POST /v1/memory/release`.

## Обмеження

- **SIGKILL лончера** (наприклад, `kill -9` під час сесії) → idle-таймер не поставлено → сервер висить, доки не спрацює інший таймер для цієї ж моделі (він перевірить сесії) або доки ви не виконаєте `pic gc` / `pid gc`.
- **`--net=host`** на macOS вимагає свіжого Docker Desktop / OrbStack (стара версія Docker Desktop host-networking не підтримує).
- **Ручний splash на каталожному порту** ніколи не зупиняється автоматично — свідомо: без маркера не чіпаємо чуже. Зупиняйте вручну: `pkill -f "splash serve.*--port <порт>"`.
- **Томи не видаляються деінсталером** без `--purge-volumes` (дані сесій зберігаються).
- Якщо порт каталогу вже обслуговує ІНШУ модель, `pic`/`pid` відмовляються стартувати («не втручаємось у чужий сервер»).
- **Тайм-аут старту splash**: якщо `wait_ready` не встиг, а процес ЖИВИЙ (повільне завантаження) — лончер пише маркер власності, і повільно-завантажений сервер автоматично прибере `pic gc` / idle-таймер, щойно стане бездіяльним; стан перевірте: `pic gc`. Якщо процес ПОМЕР: порт обслуговує інший сервер (раса лончерів) — вважаймо зовнішнім, маркер не пишемо; ніхто не слухає — помилка з покажчиком на лог.
- **Потрібен TTY**: лончери використовують `docker run -it` — у CI/скриптованому використанні без TTY буде помилка «input device is not a TTY».
- **Проєктний `.env` ін'єктується цілком** (якщо не задано `AGENT_ENV_ALLOW`): `.env` у поточному каталозі потрапляє в середовище контейнера повністю — не запускайте агентів у репозиторіях, де `.env` містить продакшн-секрети (агент може прочитати їх через env); для захисту використовуйте allowlist `AGENT_ENV_ALLOW` або чистьте `.env` перед сесією.
- **Гонка idle-таймера (вузьке вікно)**: теоретично таймер може спрацювати між підтвердженням готовності сервера та фактичним стартом контейнера агента (затримка pull/старту образу); veto-гейт (перерахунок сесій безпосередньо перед SIGTERM) звужує це вікно до затримки самого kill, drain splash переважно маскує й решток. Якщо все ж почне турбувати — збільшьте `IDLE_SHUTDOWN_SEC`.
- **Термінали IDE та закриття термінала**: JetBrains-подібні IDE (Android Studio) при закритті вкладки термінала можуть слати TERM/INT на процес-групу (Terminal.app — лише SIGHUP). Раніше splash наслідок за цим помира разом із сервером інших сесій (інцидент 2026-12); тепер splash відривний (власна сесія + ігнорування INT/QUIT/TSTP/HUP) і переживає будь-яке закриття термінала. Решток: без perl у PATH фолбек лише на trapaми — TERM на групу все ще небезпечний.
- **Голод ресурсів хоста**: під важким паралельним навантаженням (збірки/gradle + кілька сесій + велика модель на одному Mac) splash може деградувати — повільні або порожні генерації, тайм-аути запитів, підвисання контейнерів. Стек цього не пом'якшує (це рівень splash/ОС): стежте за RAM хоста та VM, не запускайте важкі збірки паралельно з важкими сесіями.
- **Дефолтні flags splash (`SPLASH_DEFAULT_FLAGS`)**: стек підіймає сервери з модель-незалежних флагів `--language-only --max-memory 25G --max-cache-disk 0 --state-format bf16 --max-concurrent-requests 3`. Наслідки (за докай splash): `--language-only` — візі-башта не завантажується, **зображення/PDF-вхід відхиляється** (скріншот у pic не спрацює); `--max-cache-disk 0` — **SSD-кеш KV вимкнено**: довгі запити втрачають KV-staging на SSD, немає warm-кешу між перезапусками (заті: жодних ~32 GiB у `/var/folders` і нульовий SSD-знос); `--max-memory 25G` — жорстка стеля Metal-бюджету: доступний контекст може зменшитись (бюджет мусить вмістити ваги+контекст), план/кеш-лиміти splash логує на старті (`${TMPDIR}/splash-serve.log`); `--state-format bf16` — рекурентний стан удвічі менший (fp32→bf16); `--max-concurrent-requests 3` — 3 lanes замість дефолтних 4 (менше пам'яті на старт, кожен запит швидший; узгоджено з стелею 25G). Родинний `--kv-format` свідомо НЕ в дефолтах — він живе у flags запису моделі в каталозі (сідинг за родиною в generate-models.sh: Qwen4-35B-A3B → `nvfp4`, ~1.7× контексту в тій самій пам'яті KV; Muse Glimmer → `q4_gs32_zpf16`; інші родини — дефолтний int8, бо 4-bit splash для них відхиляє). Правило: flags, який змінюєте по моделях (напр. `--max-memory`), тримайте ЛИШЕ у flags цієї моделі, не в глобальних дефолтах (дублікати докай splash не описує). Усе змінюється через env (напр. `SPLASH_DEFAULT_FLAGS="--language-only"`).
- **Конфіг pi — last-writer-wins**: `settings.json`/`models.json` у томі `pi-agent-state` спільні для всіх pi-сесій; паралельні сесії РІЗНИХ моделей працюватимуть з конфігом останнього запущеного `pid` (лончер попереджає перед перезаписом). Повна ізоляція (per-session bind-mount конфігів) не реалізована.
- **macOS-only + CI лише на моках**: скрипти писані під macOS (bash 3.2+, `brew` splash); тести та CI не вживають реального Docker/splash/мережі — усе через `tests/mock_docker.sh`. Реальний end-to-end сценарій перевіряється вручну.
- **Маркери через helper-контейнер — свідомий дизайн**: запис/читання маркерів власності виконується ефемерним `docker run --rm -v agent-shared:/s alpine` (без постійних контейнерів і host-агентів); ціна — ~1 с на кожну marker-операцію.

## Розробка

Структура каталогу:

```
.
├── install.sh / uninstall.sh
├── .env.example
├── lib/
│   ├── common.sh        # константи, .env-парсер (deny-list + allowlist), маркери
│   ├── splash.sh        # ensure_splash / wait_ready / stop_splash (PID-reuse guard)
│   ├── launcher.sh      # спільний фронт-енд pic/pid: конфіг (як дані), CLI, slug
│   └── lifecycle.sh     # session_count, other_model_sessions, timer_check,
│                        # spawn_idle_timer, splash_gc
├── catalog/
│   ├── models.conf.tmpl   # шаблон каталогу (для generate-models.sh)
│   ├── generate-models.sh # генерація models.conf з upstream (install.sh)
│   ├── list-models.sh     # upstream-список моделей splash (кеш 24 год + снапшот)
│   ├── splash-models-snapshot.tsv # vendor-снапшот upstream-списку (комітиться)
│   └── models.conf        # ЗГЕНЕРОВАНИЙ (.gitignore; не редагувати)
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
    ├── mock_docker.sh   # моки docker/splash/curl (curl — і README-фікстури)
    └── fixtures/        # зразки upstream-списків для тестів генерації
```

Тести (без реального Docker, splash і мережі — усе через моки `tests/mock_docker.sh`):

```bash
bash tests/run.sh        # з кореня репозиторію; 38 тест-функцій, 199 асерцій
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