# Плагіни pi-агента (портовано з cardinalus/pi_docker_agent)

Каталог переноситься в volume `pi-agent-state` (монтується у контейнер як
`/home/node/.pi`) скриптом `../seed-state.sh`. Хост-каталог лишається чистим.

## Цільова структура у PI_HOME (`/home/node/.pi`)

| Джерело (тут)       | Ціль у volume              |
|---------------------|----------------------------|
| `extensions/*.ts`   | `agent/extensions/`        |
| `../../shared/skills/*/SKILL.md` | `agent/skills/` (спільні з claude) |
| `AGENTS.md`         | `agent/AGENTS.md`          |
| `agents.txt`        | довідка (див. нижче)       |
| `packages.txt`      | ЖИВЕ джерело для `packages` у settings.json (див. нижче) |

## Що робить кожний файл

### extensions/ (TypeScript-розширення pi)
- `project-agents.ts` — встановлює project-агентів із каталогу VoltAgent у
  `<cwd>/.pi/agents/*.md` (команди `/project-agents list|add|remove`). Сам
  інструмент `Agent`, який їх виконує, реєструє пакет `@tintinweb/pi-subagents`
  з `packages.txt` — розширення лише керує дефініціями.
- `safety-gate.ts` — перехоплює стан-змінюючі дії (bash, edit, write) і
  вимагає підтвердження згідно з правилами `AGENTS.md`.
- `speed-meter.ts` — показує швидкість генерації (токени/с) у відповідях.
- `webfetch.ts` — інструмент `web_fetch`: завантаження URL та перетворення
  HTML у текст. Потрібен мережевий доступ із контейнера.
- `websearch.ts` — інструмент `web_search`: пошук у вебі. Потребує ключа
  `BRAVE_API_KEY` або `WEBSEARCH_API_KEY` (провайдер Brave Search API);
  без ключа інструмент працює лише з DuckDuckGo-фолбеком (якщо підтримується).

### skills/ (спільно з claude — `agents/shared/skills/`)
- `architect/SKILL.md` — аналіз архітектури, залежності, план рефакторингу.
- `review_python/SKILL.md` — суворе рев'ю Python-коду: баги, вразливості, prod.
- `testing_python/SKILL.md` — модульні/інтеграційні тести на pytest, крайові випадки.
- Плюс generic-скіли: `review`, `testing`, `planning`, `python`, `debugging`, `docker`, `documentation`, `refactoring`, `codebase-search`.

### AGENTS.md
Глобальні правила pi: гібридна схема skills + субагенти (план → підтвердження
→ виконання, заборони git/стан-змінюючих дій без підтвердження; делегування
через `Agent` — лише якщо інструмент присутній у сесії). Копіюється у
`agent/AGENTS.md` при сідингу.

### agents.txt / packages.txt
- `agents.txt` — реєстр субагентів (VoltAgent/awesome-claude-code-subagents)
  для `/project-agents add`. Тут не завантажуються автоматично; збережено як
  джерело правди. Дефініції читає пакет `@tintinweb/pi-subagents` з
  `<cwd>/.pi/agents/*.md` (найвищий пріоритет, перечитування при кожному
  виклику `Agent`).
- `packages.txt` — ЖИВЕ джерело для поля `packages` у `settings.json`: один
  запис на рядок, версії піниться точно (`npm:@tintinweb/pi-subagents@0.27.0`).
  Парсять його `seed-state.sh` (дефолтний `settings.json` при першому сідингу)
  і `pid.sh` (перезаписує `settings.json` при кожному запуску). Пакети
  встановлює сам pi у `<agentDir>/npm` на старті; в Docker-образ не запекаються
  (volume `pi-agent-state` прикриває `/home/node/.pi` в образі, а глобальний
  `npm install -g` pi не бачить).

## Сідинг

```bash
./agents/pi/seed-state.sh          # реальний запуск
./agents/pi/seed-state.sh --dry-run # лише показати команди (CI)
```

Скріпт ідемпотентно копіює extensions/AGENTS.md (з plugins) і skills (зі shared) у volume та створює
дефолтні `agent/settings.json` + `agent/models.json` ЛИШЕ якщо вони відсутні
(користувацькі зміни не перезаписуються).
