---
title: "Task 5: SigmaPol Data Warehouse - ETL development process"
---

**Authors:** Oskar Putz, Łukasz Gajkowski

This is the development record of the original implementation. The checks, timings, prompts and
row counts in sections 1–4 describe that implementation, not acceptance results for the revised
pipeline. The current operational contract is in `ETLDocumentation.md`.

# 1. Environment and model

| Item | Used |
|---|---|
| Development environment | Cursor IDE (agent mode) on macOS 26.3, Apple Silicon (arm64) |
| LLM | Claude Opus 5.5 (Anthropic), the agent of Cursor; one model for all iterations |
| Database | Microsoft SQL Server 2022 (RTM-CU28, 16.0.4325.4) in Docker 29.6.1 (docker-compose service `rentmaster`) |
| Semantic layer | Cube (docker-compose service `cube`, port 4000) |
| Scripts | Python 3.13.1 (standard library only), T-SQL executed with sqlcmd 18 inside the container |
| Documents | Markdown, pandoc 3.9 and Google Chrome (headless) to PDF |
| Reference | the example ETL of the course (repository *john-book*, folder `etl/`) |

The agent could read and edit the repository, run commands in the terminal (Docker, sqlcmd, Python) and query the
Cube REST API, so every iteration ended with the scripts executed on the generated data.

# 2. Iterations and prompts

The prompts are quoted as they were written to the agent (the task text is shortened where marked).

**Iteration 1 - understanding the process.** Prompts:

- *"next task is implementation of ETL process, so I guess the whole process wil go like this: generating data with
  generators -> storing in db and excel -> ETL from these sources into warehouse"*
- *"how do you pick if partitioned or non partitioned version is being loaded to warehouse?"*,
  *"so where in the code you specify which to load?"*, *"now you are out of ask mode, check which version is being
  loaded and tell me why (partitioned or non partitioned)"*

Result: confirmed the data flow and found that the variant of the warehouse is decided only by the scripts that are
run (`CAR_DAY.[Date]` exists only in the partitioned variant) - the ETL had to support both, with a `--variant`
switch.

**Iteration 2 - the task.** Prompt: *"lets move on to the next exercise - ETL Implementation"* followed by the task
description: *"Goal: The goal of the task is to implement an ETL process (initial and incremental version) …
1. implement a proper architecture, 2. implement python scripts running proper T-SQL scripts, 3. document the
solution: architecture, steps for generating DATE and JUNK, steps for loading other dimensions (special focus on
SCD2), steps for loading facts, steps for loading flat tables with the appropriate measures, 4. verify the solution
on the previously generated source data, 5. describe the ETL development process …"* (shortened).

The agent analysed the example ETL of the course (runner, numbered scripts 00-40, cutting of the 04_ scripts by
banners) and the generated snapshots. It found that the Survey Excel source required by the specification had not
been generated in Task 2 and asked how to proceed.

**Iteration 3 - missing source.** Answer chosen by us: *"Add a separate small script (generator/survey.py) that writes
survey.xlsx into output/T1 and output/T2 for the existing rents; the existing generated files stay unchanged."*

Result: `generator/survey.py` (65% of the rents answered, deterministic per rent; issues reported when a malfunction
or accident service follows the return).

**Iteration 4 - implementation.** Continuation of the task prompt (no new prompt). The agent proposed the design and
wrote the scripts in this order: sources (00, 10, 11, 12, 20, 21), the etl schema and reference dimensions (30, 31),
dimensions with SCD2 (32), facts (33), verification (40) and the runner `run_etl.py`. Design decisions made in this
iteration: history of SCD2 built from snapshot to snapshot with validity tables, versions of CLIENT by age category,
reload of the car days of a car from the first day of a late-arriving rent, rebuild of FLAT_TABLE after each load.

**Iteration 5 - execution and correction.** The agent ran the ETL: initial T1 and incremental T2 for
without_partitions, then for with_partitions. All checks of script 40 passed at the first run. The additional
comparison described in section 3 found a difference in 5 car days of December 2025; the cause (survey answers of
already loaded rents changed between T1 and T2) was fixed in script 33 and all runs were repeated.

**Iteration 6 - documentation.** Continuation of the task prompt: the two reports were written in Markdown from the
scripts and the logs of the runs and converted to PDF in the same way as the reports of Tasks 3 and 4.

# 3. Verification beyond the checks of the ETL

Besides script 40 (section 6 of the ETL documentation), these checks were done:

1. **Both variants give the same facts.** Script 41 computes per year the number of car days, a checksum of every
   car day described by business keys (licence plate, date, rent and service numbers, all measures, employee number,
   PESEL, age category, hour, junk attributes) and two sums. Without_partitions and with_partitions after T1 + T2:
   identical for all years 2020-2026.
2. **Comparison of selected fact fields, not equality of warehouses.** The warehouse was also loaded by an initial
   load of T2 only (no history) and compared with T1 followed by T2. The original checksum omitted the location
   and price-band history. The first comparison differed in the checksum of 2025; a row-by-row comparison of
   the 189,435 car days of 2025 showed 5 rents of late December 2025 whose survey answer changed in T2 (the follow-up
   service that makes the client report an issue appears only in T2). Script 33 was changed to reload also the rents
   and services whose values changed in the source. After the fix the 2025 rows are identical row by row and the
   fingerprints of all years are equal.
3. **DATE = DATE of Task 4.** The 730 days of 2025-2026 generated by script 31 were compared with `DATE.csv` of the
   sample data (Task 4, generated in Python by a different implementation): 0 differences in all 12 attributes,
   including movable holidays and school holidays.
4. **Physical structure.** Partitions of CAR_DAY and FLAT_TABLE hold one year each (with_partitions); all columnstore
   rowgroups are compressed after the incremental load; no disabled index and no untrusted constraint remains.
5. **Semantic layer.** The Cube model of Task 4 was queried through its REST API on the ETL-loaded warehouse (rentals,
   revenue and utilization rate by year; cars and utilization by rental point in 2025 and 2026). The yearly revenues
   add up to the total cost of the rents in RentMaster (190,661,800); Bydgoszcz Fordon has 33 cars in 2025 (status
   closed) and none in 2026, while Bydgoszcz Śródmieście has 84 cars in 2026 after taking over Fordon's fleet - the
   SCD2 versions work in the analyses.

# 4. Observations

- The agent reused the example ETL closely (structure of the runner, numbering of the scripts, cutting of the 04_
  sections), which kept the solution consistent with the course; the data-specific parts (car days, mileage carried
  forward, SCD2 validity) had to be designed from our requirements.
- The checks inside the ETL (counts, sums) were not enough to detect the changed survey answers - totals were equal.
  The comparison of an incremental load with a full load of the same data was the decisive test.
- The rebuild of FLAT_TABLE (the view computes MonthStartMileage with a correlated lookup) takes most of the run time
  (2-3 minutes for about 1 million rows); the fact load itself takes about 10 seconds.

# 5. Corrective review

Independent checks against the original T2 warehouse found problems despite its 30 passing
checks. In particular, 21,573 of 33,020 car-months with a rental had the wrong opening mileage
under the requirements definition. The 2021 winter calendar disagreed with the published
nationwide dates, and leap years moved car-age band boundaries. Comparing two implementations
of the same approximation did not test the underlying business definition.

The revised process separates source preflight from SQL publication, verifies the input/output
relationship inside the transaction, and tests a deliberately failed increment followed by a
corrected retry. Comparisons across variants must use the same snapshot history and include
the historical attributes, not just event IDs and fleet-wide sums.
