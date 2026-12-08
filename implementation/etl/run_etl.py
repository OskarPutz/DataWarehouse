#!/usr/bin/env python3
"""Publish SigmaPol snapshots on SQL Server 2022. Only --phase reset drops databases."""
import argparse
import contextlib
from datetime import date
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

from source_files import prepare_snapshot

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
SOURCES = REPO / "generator" / "output"
SQL = HERE / "sql"
VARIANTS = ("with_partitions", "without_partitions")
SQLCMD = "/opt/mssql-tools18/bin/sqlcmd"
LEGACY_WINDOWS = {"T1": ("2020-01-01", "2025-12-31"), "T2": ("2020-01-01", "2026-10-25")}
DATABASES = ("SigmaPolDW", "RentMaster", "CEO", "Survey")


class EtlError(Exception):
    pass


def snapshot_name(value):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,9}", value):
        raise ValueError("Snapshot IDs must be 1–10 ASCII letters, digits, underscores or hyphens.")
    return value


def window(folder):
    path = folder / "snapshot.json"
    if path.exists():
        data = json.loads(path.read_text(encoding="utf-8"))
        start, end = data["data_from"], data["as_of"]
    elif folder.name in LEGACY_WINDOWS:
        start, end = LEGACY_WINDOWS[folder.name]
    else:
        raise ValueError(f"{path}: missing snapshot coverage dates (data_from and as_of)")
    first, last = date.fromisoformat(start), date.fromisoformat(end)
    if first > last:
        raise ValueError(f"{path}: data_from is later than as_of")
    return {"SnapshotFrom": first.isoformat(), "SnapshotTo": last.isoformat()}


def sql_text(path):
    return path.read_text(encoding="utf-8-sig")


def section(path, start=None, end=None):
    text = sql_text(path)
    def marker(name):
        m = re.search(r"^-- =+ " + re.escape(name), text, flags=re.MULTILINE)
        if not m:
            raise EtlError(f"{path}: missing section {name!r}")
        return m.start()
    return text[marker(start) if start else 0:marker(end) if end else len(text)]


def batch(*parts):
    return "\nGO\n".join(parts) + "\nGO\n"


LOCK = """USE master;
DECLARE @rc int;
EXEC @rc = sys.sp_getapplock @Resource=N'SigmaPolDW.ETL', @LockMode='Exclusive',
     @LockOwner='Session', @LockTimeout=0;
IF @rc < 0 THROW 50100, 'Another ETL session owns the warehouse.', 1;
SET NOCOUNT ON;
SET XACT_ABORT ON;"""


class Runner:
    def __init__(self, variant, container, snapshots=SOURCES):
        self.container, self.variant, self.snapshots = container, variant, snapshots
        self.scripts = REPO / "implementation" / "scripts" / variant
        self.partitioned = variant == "with_partitions"

    def docker(self, *args, **kwargs):
        return subprocess.run(["docker", *args], check=True, **kwargs)

    def execute(self, script):
        # Docker forwards an environment variable by name; the secret never goes in argv or SQL.
        use_host = bool(os.environ.get("MSSQL_SA_PASSWORD"))
        args = ["exec", "-i", *(["-e", "MSSQL_SA_PASSWORD"] if use_host else []), self.container,
                "sh", "-ec", 'export SQLCMDPASSWORD="${MSSQL_SA_PASSWORD:?SQL password not configured}"; exec "$@"',
                "etl", SQLCMD, "-S", "localhost", "-U", "sa", "-C", "-b", "-I", "-V", "11",
                "-f", "65001", "-W", "-i", "/dev/stdin"]
        self.docker(*args, input=script.encode("utf-8"))

    def init_container(self):
        running = self.docker("ps", "--format", "{{.Names}}", capture_output=True, text=True).stdout.splitlines()
        if self.container not in running:
            if self.container != "rentmaster":
                raise EtlError(f"Container {self.container!r} is not running.")
            self.docker("compose", "up", "-d", "rentmaster", cwd=REPO)
        for _ in range(60):
            try:
                # The password used for readiness is the same one used for the load.
                self.docker("exec", *(["-e", "MSSQL_SA_PASSWORD"] if os.environ.get("MSSQL_SA_PASSWORD") else []),
                            self.container, "sh", "-ec",
                            'export SQLCMDPASSWORD="${MSSQL_SA_PASSWORD:?}"; exec "$@"', "etl",
                            SQLCMD, "-S", "localhost", "-U", "sa", "-C", "-b", "-l", "2", "-Q", "SELECT 1",
                            capture_output=True)
                return
            except subprocess.CalledProcessError:
                time.sleep(2)
        raise EtlError("SQL Server is not ready or rejected the configured credentials.")

    @contextlib.contextmanager
    def csv_files(self, work):
        remote = self.docker("exec", self.container, "mktemp", "-d", "/tmp/sigmapol.XXXXXXXX",
                             capture_output=True, text=True).stdout.strip()
        if not re.fullmatch(r"/tmp/sigmapol\.[A-Za-z0-9]+", remote):
            raise EtlError("Could not allocate a private SQL Server import directory.")
        try:
            for name in ("clients.csv", "survey.csv"):
                with (work / name).open("rb") as f:
                    self.docker("exec", "-i", self.container, "sh", "-ec",
                                'umask 077; cat > "$1"', "etl", f"{remote}/{name}", stdin=f)
            yield remote
        finally:
            self.docker("exec", self.container, "rm", "-rf", "--", remote)

    def stages(self, initial):
        s = self.scripts
        prefix = "0_" if self.partitioned else ""
        dims = s / f"04_{prefix}dimensions_constraints_and_indexes.sql"
        facts = s / f"04_{prefix}facts_constraints_and_indexes.sql"
        stages = []
        if initial:
            if self.partitioned:
                stages.append(sql_text(s / "00_prepare_partitions.sql"))
            stages += [sql_text(s / f"01_{prefix}create_tables.sql"),
                       sql_text(s / f"02_{prefix}extended_properties.sql")]
        stages.append(sql_text(SQL / "30_etl_prepare.sql"))
        if not initial:
            stages.append(sql_text(SQL / "29_upgrade_schema.sql"))
        if initial:
            stages.append(sql_text(SQL / "20_disable_dimension_constraints.sql"))
        stages += [sql_text(SQL / "31_etl_reference_dimensions.sql"), sql_text(SQL / "32_etl_load_dimensions.sql")]
        if initial:
            stages += [section(dims, "Dimension primary keys", "Foreign keys"),
                       section(dims, "Business key indexes", "Disable CHECK"),
                       section(dims, "Foreign keys", "Business key indexes"),
                       sql_text(SQL / "21_enable_dimension_constraints.sql")]
        stages.append(sql_text(SQL / "33_etl_load_facts.sql"))
        if initial:
            if self.partitioned:
                stages.append(sql_text(s / "01_01_fact_CCI_partitioned.sql"))
            stages.append(section(facts, "Facts indexes", "Disable CAR_DAY"))
        stages.append(section(s / f"05_{prefix}flat_table_view.sql", end="Test query"))
        # Build the entire heap, then its columnstore once. The sample scripts split
        # the insert around the index for a two-year demo; the ETL publishes all years.
        flat = section(s / f"06_{prefix}flat_table.sql", end="Test query")
        first = flat.index("INSERT INTO dbo.FLAT_TABLE")
        where = flat.index("WHERE [Date] BETWEEN", first)
        cci = flat.index("CREATE CLUSTERED COLUMNSTORE INDEX", where)
        cci_end = flat.index(";", cci) + 1
        stages += [flat[:where].rstrip() + ";\nGO\n" + flat[cci:cci_end], sql_text(SQL / "40_verify.sql")]
        return stages

    def publish_sql(self, name, initial, variables):
        parts = [":on error exit\n" + LOCK]
        if initial:
            # CREATE DATABASE cannot be transactional. Failed first loads may leave
            # empty shells, but never overwrite an existing warehouse or source data.
            parts.extend(f"IF DB_ID(N'{db}') IS NULL EXEC(N'CREATE DATABASE [{db}] COLLATE Polish_CI_AS');"
                         for db in DATABASES)
        parts += ["USE SigmaPolDW;", "BEGIN TRANSACTION;"]
        if initial:
            parts += ["""IF EXISTS (SELECT 1 FROM sys.tables)
    OR EXISTS (SELECT 1 FROM CEO.sys.tables) OR EXISTS (SELECT 1 FROM Survey.sys.tables)
    OR EXISTS (SELECT 1 FROM RentMaster.sys.partitions p JOIN RentMaster.sys.tables t ON t.object_id=p.object_id
               WHERE p.index_id IN (0,1) AND p.rows>0)
    THROW 50101, 'Initial load refused: a target is populated. Use increment for an existing warehouse.', 1;""",
                      sql_text(REPO / "schemas" / "rentmaster.sql"), sql_text(SQL / "10_create_source_excel.sql")]
        else:
            parts.append(f"""IF OBJECT_ID('etl.LoadWindow') IS NULL OR NOT EXISTS (SELECT 1 FROM etl.LoadWindow)
    THROW 50102, 'No initial load.', 1;
IF (CASE WHEN COL_LENGTH('dbo.CAR_DAY','Date') IS NULL THEN 0 ELSE 1 END) <> {int(self.partitioned)}
    THROW 50103, 'Warehouse variant mismatch.', 1;
IF EXISTS (SELECT 1 FROM etl.LoadWindow WHERE Snapshot='{name}')
    THROW 50104, 'Snapshot already published.', 1;
IF EXISTS (SELECT 1 FROM etl.LoadWindow w WHERE NOT EXISTS
    (SELECT 1 FROM etl.LoadLog l WHERE l.LoadNo=w.LoadNo AND l.Step LIKE 'FACT CAR_DAY: rows inserted%'))
    THROW 50105, 'Previous load has no completed fact stage.', 1;""")
        parts += ["USE SigmaPolDW;",
                  "CREATE TABLE #ThisLoad (LoadNo int NOT NULL); INSERT #ThisLoad VALUES (1);" if initial else
                  "SELECT MAX(LoadNo)+1 AS LoadNo INTO #ThisLoad FROM etl.LoadWindow;",
                  sql_text(SQL / "11_load_source_rentmaster.sql"), sql_text(SQL / "12_load_source_excel.sql"),
                  *self.stages(initial),
                  """IF @@TRANCOUNT <> 1 THROW 50106, 'Unbalanced ETL transaction.', 1;
COMMIT TRANSACTION;
PRINT 'Snapshot published.';"""]
        values = {**variables, "LoadNo": "(SELECT LoadNo FROM #ThisLoad)", "Snapshot": name}
        script = batch(*parts)
        return re.sub(r"\$\((\w+)\)", lambda m: str(values[m[1]]), script)

    def load(self, name, initial):
        folder = self.snapshots / snapshot_name(name)
        dates = window(folder)
        # Complete file/header/encoding preflight before connecting or creating any DB.
        with tempfile.TemporaryDirectory(prefix="sigmapol-") as directory:
            work = Path(directory)
            variables = prepare_snapshot(folder, work)
            self.init_container()
            with self.csv_files(work) as remote:
                self.execute(self.publish_sql(name, initial, {**variables, **dates, "WorkDir": remote}))

    def inspect(self, phase):
        self.init_container()
        path = {"verify": "40_verify.sql", "fingerprint": "41_fact_fingerprint.sql",
                "reset": "00_reset_databases.sql"}[phase]
        self.execute(batch(":on error exit\n" + LOCK, sql_text(SQL / path)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--variant", choices=VARIANTS, required=True)
    parser.add_argument("--phase", choices=("all", "initial", "increment", "verify", "fingerprint", "reset"), default="all")
    parser.add_argument("--initial-snapshot", type=snapshot_name, default="T1")
    parser.add_argument("--snapshot", type=snapshot_name, default="T2")
    parser.add_argument("--container", default="rentmaster")
    args = parser.parse_args()
    runner = Runner(args.variant, args.container)
    try:
        if args.phase in ("initial", "all"):
            runner.load(args.initial_snapshot, True)
        if args.phase in ("increment", "all"):
            runner.load(args.snapshot, False)
        if args.phase in ("reset", "verify", "fingerprint"):
            runner.inspect(args.phase)
    except (OSError, ValueError, KeyError, EtlError, subprocess.CalledProcessError) as e:
        sys.exit(f"ETL failed: {e}")


if __name__ == "__main__":
    main()
