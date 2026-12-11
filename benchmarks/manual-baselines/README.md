# Manual Baselines

This folder holds the "before" measurements: how long each task takes, and how many steps it needs, when done by hand. Every automation result in this project is compared against these numbers.

## Why baselines are measured first

- A claim like "90% faster" means nothing without an honest starting number.
- Baselines are measured **before** the matching automation is built. Once the automation exists, the operator knows the task too well, and manual runs get artificially fast.
- No historical data (ticket history, incident records) exists for this lab, so baselines are measured directly using a written runbook.

## Rules

1. **Runbooks come from official vendor documentation** (AWS, Microsoft, Frigate). Steps are not invented or padded.
2. **Equivalence:** the manual task does exactly the same work as the automated task. Same scope, same end state, same verification checks.
3. **Definitions are fixed before measuring** (see below) and applied the same way to manual and automated runs.
4. **Three runs per baseline.** The median is reported. All raw runs are kept in [`results.csv`](results.csv), including slow runs and runs with mistakes.
5. **Operator:** the project author, following the runbook. Skill level is recorded with the results.

## Measurement definitions

| Measure | Definition |
|---|---|
| **Wall-clock time** | From the first action until the final verification check passes. Includes waiting (for example, an instance booting), because automated runs include waiting too. |
| **Hands-on (touch) time** | Wall-clock time minus waiting periods longer than 30 seconds during which the operator does nothing. |
| **Step** | One distinct operator action that changes something or supplies information: a click that changes state, a value typed or selected, a command run. Navigation (opening a menu, scrolling, switching tabs) is **not** a step. |
| **Error** | A mistake that has to be noticed and redone. Counted, not hidden. |

## How to time a run

1. Start a stopwatch at the first action and leave it running until the final verification passes.
2. Whenever you start waiting with nothing to do for more than 30 seconds, write down the stopwatch time. Write it down again when you resume. Touch time = wall-clock time minus these gaps.
3. Tick off each step in the runbook as you do it.
4. Record the run in `results.csv` immediately after finishing.

## Baseline plan

| ID | Task | Feeds metric | When it is measured |
|---|---|---|---|
| [BL-01](BL-01-windows-server-provisioning.md) | Provision one Windows Server 2022 Core instance and apply the security baseline | Provisioning time, manual admin steps, configuration compliance | Now, before Part 6 |
| [BL-02](BL-02-camera-onboarding.md) | Onboard one camera into Frigate | Camera onboarding steps (16 manual steps; not timed, by decision: the comparison is reported as steps, and the automated time is reported on its own) | Runbook written before Part 4 |
| BL-03 | Detect and recover a failed service | Mean time to recovery, manual interventions | **Skipped by decision (2026-12-11).** Self-healing is reported as absolute figures (automated recovery time, incidents resolved without a human), with no percent-reduction claim. |
| BL-04 | Deploy a configuration change to the security stack | Manual admin steps, failed-deployment recovery | Before Part 9 |
