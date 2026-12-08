"""SQL Server 2022 integration test: python3 implementation/scripts/tests/test_flat_schema.py CONTAINER

Uses sqlcmd in the supplied SQL Server container (MSSQL_SA_PASSWORD in its environment).
Creates and drops a random test database; never selects or modifies an existing warehouse.
"""
import re
import subprocess
import sys
import uuid
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
UPGRADE = (SCRIPTS.parent / "etl/sql/29_upgrade_schema.sql").read_text()
FIXTURE = Path(__file__).with_name("flat_fixture.sql").read_text()

WIDE_VALUES = """
UPDATE dbo.CAR SET LicencePlate=REPLICATE('p',255), Brand=REPLICATE('b',255),
                   Model=REPLICATE('m',255), Color=REPLICATE('c',255);
UPDATE dbo.LOCATION SET LocationName=REPLICATE('l',255), City=REPLICATE('c',255),
                        District=REPLICATE('d',255), Street=REPLICATE('s',255);
UPDATE dbo.EMPLOYEE SET Name=REPLICATE('a',255), Surname=REPLICATE('b',255),
                        NameAndSurname=REPLICATE('a',255)+' '+REPLICATE('b',255);
UPDATE dbo.CLIENT SET Name=REPLICATE('c',50), Surname=REPLICATE('d',50),
                      NameAndSurname=REPLICATE('c',50)+' '+REPLICATE('d',50);
GO
"""

ASSERT_ROWS = """
IF (SELECT COUNT(*) FROM dbo.FLAT_TABLE) <> 7 OR (SELECT COUNT(*) FROM dbo.FlatTable) <> 7
    THROW 51000, 'Not one flat row per input fact', 1;
IF EXISTS (SELECT * FROM dbo.FlatTable EXCEPT SELECT * FROM dbo.FLAT_TABLE)
    THROW 51001, 'Flat rows differ from view', 1;
IF EXISTS (SELECT 1 FROM dbo.FLAT_TABLE WHERE
       MonthStartMileage <> CASE WHEN [Year]=2026 THEN 200000 WHEN MonthNo=2 THEN 90000 ELSE 50000 END
    OR MonthStartMileageCategory <> CASE WHEN [Year]=2026 THEN 'over 200 000 km' ELSE '50 000 to 100 000 km' END
    OR ServiceMileage <> CASE WHEN [Date]='20250101' THEN 49999 ELSE 0 END
    OR LateRent <> CASE WHEN [Date] IN ('20250102','20250109','20260103') THEN 1 ELSE 0 END
    OR DATALENGTH(LicencePlate)<>255 OR DATALENGTH(Brand)<>255 OR DATALENGTH(Model)<>255 OR DATALENGTH(Color)<>255
    OR DATALENGTH(CarLocationName)<>255 OR DATALENGTH(CarCity)<>255 OR DATALENGTH(CarDistrict)<>255
    OR DATALENGTH(CarStreet)<>255 OR DATALENGTH(EmployeeLocationName)<>255 OR DATALENGTH(EmployeeCity)<>255
    OR DATALENGTH(EmployeeNameAndSurname)<>511 OR DATALENGTH(ClientNameAndSurname)<>101)
    THROW 51002, 'Incorrect mileage, late-rental count or string width', 1;
GO
"""


def script(folder, pattern):
    return re.split(r"^-- =+ Test quer", next(folder.glob(pattern)).read_text(), flags=re.M)[0]


def legacy(text):
    # Simulate the old narrow columns before creating indexes, including the CCI.
    text = re.sub(r"VARCHAR\((?:255|511|101)\)", "VARCHAR(10)", text)
    return re.sub(r"( +(?:Name|Surname) +)VARCHAR\(50\)", r"\1VARCHAR(10)", text)


def run(container):
    db = "DW_FlatTest_" + uuid.uuid4().hex

    def sql(text):
        subprocess.run(["docker", "exec", "-i", container, "sh", "-c",
                        'export SQLCMDPASSWORD="${MSSQL_SA_PASSWORD:?}"; '
                        'exec /opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -C -b -I -d master'],
                       input=text.replace("SigmaPolDW", db), text=True, check=True)

    sql(f"CREATE DATABASE {db} COLLATE Polish_CI_AS;")
    try:
        for variant in ("without_partitions", "with_partitions"):
            part = variant == "with_partitions"
            folder = SCRIPTS / variant
            setup = script(folder, "00_*.sql") if part else ""
            tables = script(folder, "*create_tables.sql")
            indexes = script(folder, "*dimensions_constraints_and_indexes.sql")
            view = script(folder, "05_*.sql")
            flat = script(folder, "06_*.sql")
            fixture = FIXTURE.replace("/*partition-column*/", "[Date]," if part else "")
            fixture = fixture.replace("/*partition-value*/", "d.[Date]," if part else "")
            for old in (False, True):
                print(f"{variant}: {'legacy upgrade' if old else 'fresh schema'}", flush=True)
                # The DB exists already; strip CREATE DATABASE, which cannot run in an explicit transaction.
                base = re.sub(r"(?is)^.*?(?=USE SigmaPolDW;)", "", setup) if part else ""
                base += re.sub(r"(?is)^.*?(?=USE SigmaPolDW;)", "", legacy(tables) if old else tables)
                body = base + script(folder, "02_*.sql") + indexes + fixture + "\nGO\n"
                if old:
                    body += (view + legacy(flat) + """
CREATE SCHEMA etl;
GO
CREATE TABLE etl.CarVersion (Id_Car int PRIMARY KEY, LicencePlate varchar(10) NOT NULL);
INSERT etl.CarVersion SELECT Id_Car, LicencePlate FROM dbo.CAR;
GO
""" + UPGRADE + UPGRADE + view + """
IF (SELECT COUNT(*) FROM dbo.FLAT_TABLE WHERE LicencePlate='same-plate')<>7
    OR (SELECT COUNT(*) FROM etl.CarVersion WHERE LicencePlate='same-plate')<>2
    OR COL_LENGTH('etl.CarVersion','LicencePlate')<>255
    THROW 51003, 'Legacy rows or version history missing after upgrade', 1;
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID('dbo.LOCATION')
               AND name='UX_LOCATION_LocationName' AND is_unique=1 AND is_disabled=0)
    OR NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id=OBJECT_ID('dbo.CAR')
                   AND name='IX_CAR_LicencePlate' AND is_disabled=0)
    THROW 51004, 'Business key index lost on upgrade', 1;
GO
""" + WIDE_VALUES + "TRUNCATE TABLE dbo.FLAT_TABLE;\nINSERT dbo.FLAT_TABLE SELECT * FROM dbo.FlatTable;\nGO\n")
                else:
                    body += WIDE_VALUES + view + flat
                body += f"""
IF NOT EXISTS (SELECT 1 FROM sys.indexes i JOIN sys.data_spaces ds ON ds.data_space_id=i.data_space_id
               JOIN sys.index_columns ic ON i.object_id=ic.object_id AND i.index_id=ic.index_id
               WHERE i.object_id=OBJECT_ID('dbo.FLAT_TABLE') AND i.type=5 AND i.name='CCI_FLAT_TABLE'
               AND ic.column_store_order_ordinal=1 AND COL_NAME(ic.object_id,ic.column_id)='Date'
               AND ds.name='{"PS_CAR_DAY_Date" if part else "PRIMARY"}')
    THROW 51005, 'Ordered CCI or partition scheme missing', 1;
GO
"""
                sql(f"USE {db};\nGO\nSET NOCOUNT ON; SET XACT_ABORT ON; BEGIN TRAN;\nGO\n"
                    + body + ASSERT_ROWS + "ROLLBACK;\nGO\n")
    finally:
        sql(f"DROP DATABASE {db};")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    run(sys.argv[1])
