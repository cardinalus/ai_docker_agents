---
name: planning
description: Task decomposition and implementation planning: ordered steps, file-level change maps, dependency and breaking-change analysis before any state-changing work.
---

# Planning

Produce a plan before state-changing work; execute only after it is agreed.

Rules:

1. Map first: which files will be created/modified/deleted, in which order, and which steps depend on which.
2. Identify breaking changes and their consumers: search for callers/imports before proposing edits.
3. Number the steps; each step must be independently verifiable (test, grep, or observable behavior).
4. Separate read-only investigation from state-changing actions; investigation is never gated by plan approval.
5. Flag unknowns explicitly instead of assuming; ask one clarifying question rather than guessing on ambiguous goals.
6. Keep the plan minimal: no steps "just in case".
7. If new steps become necessary mid-execution, stop and confirm them separately before proceeding.