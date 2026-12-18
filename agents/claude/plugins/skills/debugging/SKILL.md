---
name: debugging
description: Systematic root-cause debugging: hypothesis → verification loop, stack-trace and log analysis; fix the cause, not the symptom.
---

# Systematic Debugging

Rules:

1. Reproduce first: no fix without a reliable reproduction or a precisely understood trigger.
2. Read the actual error: full stack trace, exit code, and surrounding logs before forming hypotheses.
3. Hypothesis → verification loop: state one hypothesis, design the cheapest check that can falsify it, then act. One variable at a time.
4. Bisect when the failure onset is unknown (git bisect, binary search over inputs/config).
5. Fix the cause, not the symptom: guard clauses that swallow errors, retries that mask failures, and try/except around unknown bugs are prohibited as "fixes".
6. After the fix: add a regression test that fails on the old code; re-run the original reproduction.
7. If stuck after 2–3 falsified hypotheses, escalate: summarize what was ruled out and ask for the missing context instead of making random changes.