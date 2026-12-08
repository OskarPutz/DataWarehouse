---
title: "Task 5: SigmaPol Data Warehouse — ETL"
---

**Authors:** Oskar Putz, Łukasz Gajkowski

## Running the pipeline

Use SQL Server 2022 and Python 3. The source generators additionally require `openpyxl`.
For a new Compose installation, set `MSSQL_SA_PASSWORD` in the environment or an untracked
`.env` file. With an existing SQL data volume, use its existing password; changing an environment
variable does not rotate a SQL Server login. Configure `CUBEJS_API_SECRET` for clients using signed
Cube tokens. The runner does not accept a password on the command line.

```sh
python3 generator/generator.py
python3 generator/survey.py
python3 implementation/etl/run_etl.py --variant with_partitions --phase initial
python3 implementation/etl/run_etl.py --variant with_partitions --phase increment --snapshot T2
python3 implementation/etl/run_etl.py --variant with_partitions --phase verify
```

`without_partitions` uses the same business rules. `--phase all` publishes T1 and T2 in
sequence, as two separate transactions. Initial loading refuses to replace populated targets.
`--phase reset` is a separate, destructive operation: it disconnects users and drops SigmaPolDW,
RentMaster, CEO and Survey. It is not part of initial loading or error recovery.

## Inputs and publication

Each `generator/output/<id>/` directory contains five RentMaster pipe-separated files, `clients.xlsx`,
`survey.xlsx` and `snapshot.json`. The manifest supplies `data_from` and `as_of` as ISO dates.
They describe fleet coverage, **including idle days**, not the dates of the first and last transactions.
Pre-manifest generator snapshots T1 and T2 have known date windows; other snapshot IDs require a
manifest. Inputs are full snapshots, including corrections and removals, not streams of new rows.
Do not modify a snapshot while it is being loaded.

Python validates the input and exports the workbook data in a per-run temporary directory.
The SQL Server copy is private to the import process's OS user. Temporary exports are removed
when the command finishes, including on SQL errors. An unrepresentable source value is not
silently replaced with a question mark.

The runner takes a SQL Server session lock before writing. RentMaster, CEO, Survey and SigmaPolDW
are on the same SQL Server instance. A single `sqlcmd` connection and cross-database transaction
cover source replacement, dimensions, facts, index creation where necessary, flat-table
publication, and verification. SQL batches separated by `GO` stay on that connection.
An error disconnects the session and rolls back its open transaction. Readers may block on
schema locks during publication; an empty or half-rebuilt flat table is not committed.
Creating empty database shells on the first run is outside that transaction, as SQL Server
requires. Failed initial loads can be retried against the empty shells.

The next load number is allocated under the lock. A failed increment does not publish its
`LoadWindow` row or the new source labels; retry the same snapshot after correcting the input.
An already published snapshot is rejected. `etl.LoadLog` contains step statistics, not an
independently committed failure journal. A failing command reports the SQL error to its caller.

## Transformations

- **Reference dimensions.** `31_etl_reference_dimensions.sql` builds the calendar, the 24 issue
  hours plus “no rent”, and the 960 junk-dimension combinations. The calendar uses civil dates,
  Polish public holidays and published school-calendar data rather than estimating every winter
  break from one weekday rule.
- **Locations and versions.** `32_etl_load_dimensions.sql` loads rental points, cars, employees,
  and clients. Location status and designated SCD1 attributes represent the latest known state.
  Car location/price band and employee location have separate surrogate versions. A snapshot only
  establishes that a change occurred between observations: absent an effective timestamp, the new
  assignment starts the day after the preceding snapshot's cutoff. Historical facts look up the
  version for their own calendar day. A T2-only build cannot recover T1 assignments.
- **Clients.** A rental day links to the client's age band on that day, using the date of birth
  encoded in PESEL. A birthday can require two versions during one rental. The nonrented special
  client and employee are distinct from a missing lookup.
- **Facts.** `33_etl_load_facts.sql` produces one row per fleet car and day within the coverage
  period, no earlier than January 1 of its production year. A returned rental covers
  `[issue date, return date)`, with a minimum of one day for same-day returns. An open rental
  occupies days through the inclusive snapshot cutoff; missing return outcomes are not treated
  as completed rentals. Workshop visits include both service dates. A conflicting car-day is
  rejected rather than counting a car twice.
- **Measures.** Costs and survey values belong to the start row, not every covered day. Lateness
  uses the return timestamps, including same-day late returns. Distributed distance reconciles to
  the rental's odometer delta; intermediate daily readings are estimates, not telemetry. Service
  mileage comes from the workshop's recorded reading. Car age bands use calendar anniversaries.
- **Incremental corrections.** Old dates are not immutable. Corrected or removed events, newly
  observed cars, and rentals closed since the previous snapshot can change old car-days. Historical
  dimension assignments still resolve by date when those facts are recomputed.
- **Serving layer.** Both `05_*` scripts define `dbo.FlatTable`. Month-start mileage is the opening
  odometer of the first rental **issued in the month**, with a first-car-day fallback in a month
  with no issue. `dbo.FLAT_TABLE` is a materialized copy. Cube currently queries **the view**;
  building the physical copy does not switch Cube to it.

## Verification

`40_verify.sql` runs before publication and is also available as `--phase verify`. It checks
source attribution, event measures, calendar coverage, temporal lookups, physical structure and
the flat output. A failed check rejects the publication. `--phase fingerprint` is useful for
comparing two builds with the **same snapshot history**; a digest is not a substitute for checking
an expected business value against its source.

`python3 implementation/etl/tests/integration.py` exercises both warehouse variants on disposable,
uniquely named databases on the project's SQL Server container. It tests a successful initial
publication, rollback on a conflicting increment, a corrected retry, analytical values, and
standalone verification. It does not reset or reload the configured SigmaPol databases.
