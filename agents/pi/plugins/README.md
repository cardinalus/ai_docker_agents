# Плагіни pi-агента (портовано з cardinalus/pi_docker_agent)

Каталог переноситься в volume `pi-agent-state` (монтується у контейнер як
`/home/node/.pi`) скриптом `../seed-state.sh`. Хост-каталог лишається чистим.

## Цільова структура у PI_HOME (`/home/node/.pi`)

| Джерело (тут)       | Ціль у volume              |
|---------------------|----------------------------|
| `extensions/*.ts`   | `agent/extensions/`        |
| `skills/*/SKILL.md` | `agent/skills/`            |
| `AGENTS.md`         | `agent/AGENTS.md`          |
| `agents.txt`        | довідка (див. нижче)       |
| `packages.txt`      | довідка (див. нижче)       |

## Що робить кожний файл

### extensions/ (TypeScript-розширення pi)
- `project-agents.ts` — реєструє субагентів із `agent/agents/` як tool-и
  (`agent_name`, `task`), читатиме каталог агентів у PI_HOME.
- `safety-gate.ts` — перехоплює стан-змінюючі дії (bash, edit, write) і
  вимагає підтвердження згідно з правилами `AGENTS.md`.
- `speed-meter.ts` — показує швидкість генерації (токени/с) у відповідях.
- `webfetch.ts` — інструмент `web_fetch`: завантаження URL та перетворення
  HTML у текст. Потрібен мережевий доступ із контейнера.
- `websearch.ts` — інструмент `web_search`: пошук у вебі. Потребує ключа
  `BRAVE_API_KEY` або `WEBSEARCH_API_KEY` (провайдер Brave Search API);
  без ключа інструмент працює лише з DuckDuckGo-фолбеком (якщо підтримується).

### skills/ (профілі субагентів — SKILL.md для tool Agent)
- `architect/SKILL.md` — аналіз архітектури, залежності, план рефакторингу.
- `reviewer/SKILL.md` — суворе рев'ю Python-коду: баги, вразливості, prod.
- `tester/SKILL.md` — модульні/інтеграційні тести на pytest, крайові випадки.

### AGENTS.md
Глобальні правила оркестратора pi (план → підтвердження → виконання,
заборони git/стан-змінюючих дій без підтвердження). Копіюється у
`agent/AGENTS.md` при сідингу.

### agents.txt / packages.txt
Довідкові списки з референсного проєкту:
- `agents.txt` — реєстр субагентів (VoltAgent/awesome-claude-code-subagents),
  які install-agents.sh завантажував у `agent/agents/`. Тут не завантажуються
  автоматично; збережено як джерело правди.
- `packages.txt` — npm-пакети (`@tintinweb/pi-subagents`, `pi-smart-compact`),
  які реєструвались у `settings.json` → `packages`. У цьому стекі пакети
  встановлені в Docker-образ; список збережено для сумісності.

## Сідинг

```bash
./agents/pi/seed-state.sh          # реальний запуск
./agents/pi/seed-state.sh --dry-run # лише показати команди (CI)
```

Скріпт ідемпотентно копіює extensions/skills/AGENTS.md у volume та створює
дефолтні `agent/settings.json` + `agent/models.json` ЛИШЕ якщо вони відсутні
(користувацькі зміни не перезаписуються).
