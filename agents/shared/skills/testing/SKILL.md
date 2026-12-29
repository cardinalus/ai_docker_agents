---
name: testing
description: Test design and automation: framework choice, edge cases (empty, None, boundaries, network errors), fixtures and mocks, tests independent of external APIs.
---

# Testing

Rules:

1. Cover edge cases explicitly: empty collections, None/null, boundary values, invalid types, network/IO errors, off-by-one.
2. Tests must not depend on external APIs, real databases, or the network — use fixtures and mocks/stubs.
3. Prefer the project's existing framework and conventions; when choosing fresh, pick the mainstream option (e.g., pytest for Python) and stay consistent.
4. Each test verifies one behavior; name it after the behavior, not the mechanism.
5. Assert on outcomes and contracts, not implementation details; brittle tests are worse than none.
6. Mock at boundaries (I/O, time, randomness); keep the logic under test real.
7. Run the full suite after changes; report what was added, what was covered, and the actual result — never claim green without running.