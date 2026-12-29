---
name: documentation
description: Documentation writing: README, docstrings and API docs structure, examples, keeping docs in sync with code.
---

# Documentation

Rules:

1. README structure: what it is → architecture → installation → usage → configuration → development → limitations. Lead with a one-paragraph summary.
2. Document behavior and contracts, not implementation narration; every option, flag, and env var gets a one-line description with its default.
3. Docstrings: purpose first, then Args/Returns/Raises when non-obvious; keep them in sync when signatures change.
4. Examples must be runnable and copy-pasteable; verify commands before publishing them.
5. Tables for structured data (flags, volumes, ports); ASCII diagrams for architecture.
6. Record limitations and known races honestly — a documented limitation beats a discovered one.
7. When changing code, update the affected docs in the same change; stale docs are defects.