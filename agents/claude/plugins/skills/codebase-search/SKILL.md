---
name: codebase-search
description: Advanced codebase search and exploration: ripgrep/fd patterns, excerpt-first reading, multi-source retrieval strategies. Use when locating code across a repository before reading or editing.
---

# Codebase Search

Goal: find the right code with minimal context burned.

Rules:

1. Prefer `rg` over `grep -r`; use `fd` over `find` for file discovery.
2. Search before reading: locate candidate files/lines with targeted patterns, then read only the relevant ranges — never whole large files blindly.
3. For broad exploration of large codebases, delegate to a search subagent and consume its summary, not raw output.
4. Combine signals: symbol names + call sites + tests + docs; one pattern is rarely enough.
5. Use literal matching (`rg -F`) for patterns containing regex metacharacters.
6. When a search yields nothing, broaden in stages (symbol → file type → directory), not all at once.
7. Record what was ruled out — negative results guide the next search.