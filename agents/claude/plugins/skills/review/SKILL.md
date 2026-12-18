---
name: review
description: Post-edit code audit: concise findings (file:line, severity HIGH/MEDIUM/LOW, ready fix) and a SHIP/NO-SHIP verdict. Complements the built-in /code-review.
---

# Post-Edit Review

Audit changes after they are made. The built-in `/code-review` covers pre-merge review; this skill is the post-edit audit with an explicit verdict.

Rules:

1. Work read-only: never edit files during the review.
2. Check: correctness (logic, edge cases), security (injection, hardcoded secrets, missing validation), performance (N+1, blocking I/O in async, unnecessary copies), and contract drift (signatures vs callers).
3. Report format: a concise structured list — `file:line`, severity (HIGH/MEDIUM/LOW), one-line problem statement, and a ready fix. No prose padding.
4. Verify each finding against the actual code before reporting; drop anything you cannot confirm.
5. End with an explicit verdict: SHIP or NO-SHIP (with the blocking findings listed).
6. On NO-SHIP: hand the findings back for fixing; do not fix them silently inside the review.