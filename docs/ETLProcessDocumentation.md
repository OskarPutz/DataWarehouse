---
title: "Task 5: SigmaPol Data Warehouse — ETL development process"
---

**Authors:** Oskar Putz, Łukasz Gajkowski

## Environment and models

| Item | Used |
|---|---|
| IDE / OS | Cursor on macOS (Apple Silicon) |
| Implementation LLM | Cursor agent (Composer) |
| Review / correction LLM | GPT Astra 6.2 |
| Runtime | Docker: SQL Server 2022 (`rentmaster`), Cube (`cube`, :4000); Python 3.13; T-SQL via `sqlcmd` |
| Reference | Course example ETL (*john-book*) |

## Prompts by iteration

1. **Scope.** *“Next task is ETL… generators → DB/Excel → warehouse.”* Clarified that the warehouse variant is chosen by `--variant` / which `scripts/` are run.
2. **Task.** Pasted Part I goal and subtasks (architecture, Python+T-SQL, docs, verify, process). Agent followed *john-book* shape; Survey Excel was missing → we chose a separate `generator/survey.py`.
3. **Implement.** Same task thread: sources `00`–`12`, prepare `30`–`31`, SCD2 dims `32`, facts `33`, verify `40`, runner; then T1→T2 on both variants.
4. **Document.** Same task thread: `ETLDocumentation` + this process note → PDF.
5. **Review (GPT Astra 6.2).** Separate chat to review and correct the ETL (secrets/env, safer publish/reset, flat-table mileage semantics, tests/hardening). Fixes merged; operational description left in `ETLDocumentation.md`.

## Additional verification (beyond step 4 / `40_verify`)

- Both variants after T1+T2: same per-year fact fingerprint (`41_fact_fingerprint`).
- Incremental T1→T2 vs initial T2-only: same business-key fact rows (after fixing survey answers that change between snapshots).
- DATE 2025–2026 vs Task 4 `DATE.csv`: no attribute diffs.
- Spot-check via Cube REST on the loaded warehouse (yearly rentals/revenue; location SCD2 in 2026).
