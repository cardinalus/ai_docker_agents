---
name: python
description: Python engineering conventions: 3.12+, strict type hints, dataclasses/Pydantic as contracts, async patterns, no raw dumps of DataFrames, tensors or logs.
---

# Python Engineering

Rules:

1. Target Python 3.12+; use modern syntax (match statements, PEP 604 unions, built-in generics).
2. Strict type hints everywhere; no bare `Any` without justification; handle `None` explicitly.
3. Data contracts: `dataclasses` or Pydantic models at module boundaries; non-trivial functions accept and return contracts, not loose dicts.
4. Async: prefer `asyncio` tasks/gather for independent I/O; never block the event loop; no busy-wait polling.
5. Output hygiene: never print raw DataFrames, tensors, or full epoch logs — show `.shape`, `.dtype`, summaries, and metrics only.
6. Errors: raise specific exceptions with context; no bare `except:`.
7. Style: follow the project's formatter/linter when present; otherwise mainstream defaults (ruff/black).