---
name: refactoring
description: Safe large-scale refactoring in four phases: impact mapping (read-only) → baseline verification → atomic waves (2–3 files) → audit gate. No behavior drift.
---

# Safe Refactoring

Never rewrite everything at once. Four phases:

1. **Dependency & impact mapping (read-only):** map imports, callers, and data contracts touching the refactor scope; produce a step-by-step migration plan with no circular dependencies and no unaddressed breaking changes.
2. **Baseline verification:** run the existing test suite; add characterization tests before changing behavior when coverage is missing. The baseline must be green (or explicitly documented as broken).
3. **Atomic wave execution:** batches of at most 2–3 files; sequential when there are dependencies (data contracts → implementations → callers), parallel only for independent files. Keep data contracts (typed interfaces/schemas) intact across waves.
4. **Audit gate:** after each wave, run tests and review the diff; proceed to the next wave only when the gate passes.

Rules:

- Preserve public signatures unless the plan explicitly updates every caller within the same wave.
- No lazy placeholders: every delivered change must be complete and runnable.
- After repeated gate failures (2–3 iterations), stop and report: what failed, how many attempts, recommendation. Never loop silently.