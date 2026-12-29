# Shared skills

Single source of truth for default agent skills, shared by both agents
(`pi` and `claude`). All skills are English, follow the same template
(frontmatter `name`/`description`, `# Title`, intro, numbered `Rules:`),
and are seeded by default into each agent's state volume:

- `agents/claude/seed-claude-state.sh` → `claude-agent-state` (`/home/node/.claude/skills/`)
- `agents/pi/seed-state.sh` → `pi-agent-state` (`/home/node/.pi/agent/skills/`)

No host copies are installed: skills live only inside the containers.

## Skills

| Skill | Scope |
|---|---|
| `architect` | Architecture analysis, dependency mapping, refactor plans |
| `codebase-search` | ripgrep/fd search strategies, excerpt-first reading |
| `debugging` | Hypothesis → verification root-cause debugging |
| `docker` | Docker image best practices |
| `documentation` | README / docstring / API documentation |
| `planning` | Task decomposition, file-level change maps |
| `python` | Python 3.12+ engineering conventions |
| `refactoring` | Safe refactoring in atomic waves |
| `review` | Generic post-edit audit, SHIP/NO-SHIP verdict |
| `review_python` | Python-specific code review (security, ORM, typing) |
| `testing` | Generic test design and edge cases |
| `testing_python` | pytest / pytest-asyncio automation |
