"""Calendar and dimension integration test (SQL Server 2022):
TEST_SQL_CONTAINER=<container> python3 -m unittest discover -s implementation/etl/tests -p test_calendar_dimensions.py

Uses one disposable database, never the live warehouse or source databases.
"""
import os
import subprocess
import unittest
import uuid
from pathlib import Path

ETL = Path(__file__).resolve().parents[1]


@unittest.skipUnless(os.environ.get("TEST_SQL_CONTAINER"), "set TEST_SQL_CONTAINER for SQL Server integration")
class CalendarDimensionTest(unittest.TestCase):
    def sql(self, text, *, error=None):
        text = text.replace("SigmaPolDW", self.db).replace("RentMaster.dbo.", "src.").replace("CEO.dbo.", "src.")
        cmd = ["docker", "exec", "-i", os.environ["TEST_SQL_CONTAINER"], "sh", "-c",
               'export SQLCMDPASSWORD="${MSSQL_SA_PASSWORD:?}"; '
               'exec /opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -C -b -I -d master']
        run = subprocess.run(cmd, input=text, text=True, capture_output=True)
        if error is None:
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        else:
            self.assertNotEqual(run.returncode, 0)
            self.assertIn(f"Msg {error},", run.stdout + run.stderr)

    def setUp(self):
        self.db = "DW_CalendarTest_" + uuid.uuid4().hex
        self.sql(f"CREATE DATABASE {self.db} COLLATE Polish_CI_AS;")
        self.addCleanup(self.sql, f"DROP DATABASE {self.db};")
        tables = (ETL.parent / "scripts/without_partitions/01_create_tables.sql").read_text()
        self.sql(tables[tables.index("USE SigmaPolDW;"):] + """
CREATE SCHEMA src;
GO
CREATE TABLE src.Location (location_id int, Name varchar(255), City varchar(255), Street varchar(255));
CREATE TABLE src.Car (licence_plate varchar(255), location_id int, Brand varchar(255), Model varchar(255),
    type varchar(255), fuel_type varchar(255), Color varchar(255), car_year smallint,
    Price_per_day decimal(12,2), Mileage_current int);
CREATE TABLE src.Employee (employee_id int, location_id int, Name varchar(255), Surname varchar(255));
CREATE TABLE src.Client (PESEL char(11), FirstName varchar(50), LastName varchar(50), Gender varchar(10));
CREATE TABLE src.Rent (client_PESEL char(11), date_issued datetime, date_returned_planned datetime, date_returned_actual datetime);
CREATE TABLE src.Service (start_date date, end_date date);
INSERT src.Location VALUES (1, REPLICATE('N',255), 'City', REPLICATE('S',255));
INSERT src.Car VALUES (REPLICATE('P',255), 1, REPLICATE('B',255), 'Model', 'suv','diesel','black',2020,100,10);
INSERT src.Employee VALUES (1, 1, REPLICATE('A',255), REPLICATE('B',255));
INSERT src.Client VALUES ('96020100006', REPLICATE('A',50), REPLICATE('B',50), 'male');
GO
""" + self.script(30))

    @staticmethod
    def script(number):
        return next((ETL / "sql").glob(f"{number}_*.sql")).read_text() + "\n"

    @staticmethod
    def window(start, end, number):
        return (f':setvar SnapshotFrom "{start}"\n:setvar SnapshotTo "{end}"\n'
                f':setvar LoadNo "{number}"\n:setvar Snapshot "T{number}"\n')

    def test_calendar_age_backfill_and_failures(self):
        self.sql(self.window("2021-01-01", "2021-01-15", 1) + self.script(31) + self.script(32))
        # Late-arriving earlier history, quiet tail, a birthday during an open rental, and legacy bad calendar data.
        self.sql("USE SigmaPolDW;\n" + """
UPDATE dbo.[DATE] SET Vacation='non-holiday' WHERE [Date]='20210105';
INSERT src.Client VALUES ('86012800003', 'C', 'D', 'female');
INSERT src.Rent VALUES ('86012800003','20210125','20210228',NULL);
""")
        self.sql(self.window("2020-06-01", "2021-02-05", 2) + self.script(31) + self.script(32) + """
IF NOT EXISTS (SELECT 1 FROM etl.LoadWindow WHERE LoadNo=2 AND DataFrom='20200601' AND DataTo='20210205' AND VersionsFrom='20210116')
    THROW 51000, 'Declared start/cutoff/history not respected.', 1;
IF EXISTS (SELECT * FROM (VALUES (CONVERT(date,'20210103'),'non-holiday'),('20210105','winter holiday'),
    ('20210117','winter holiday'),('20210118','non-holiday'),('20210220','non-holiday'),
    ('20200626','non-holiday'),('20200627','summer holiday'),('20201222','non-holiday'),
    ('20201223','winter holiday')) AS expected(d,category) EXCEPT SELECT [Date],Vacation FROM dbo.[DATE])
    THROW 51001, 'Official school-calendar dates do not match.', 1;
IF (SELECT COUNT(*) FROM dbo.JUNK)<>1024 OR (SELECT COUNT(*) FROM dbo.JUNK WHERE ReturnStatus='open' AND RentalLength='open')<>64
    THROW 51002, 'Open rental JUNK members missing.', 1;
IF NOT EXISTS (SELECT 1 FROM etl.LoadLog WHERE LoadNo=2 AND Step='CLIENT: current versions set' AND RowsAffected=1)
   OR (SELECT COUNT(*) FROM dbo.CLIENT WHERE PID='86012800003' AND
       ((AgeCategory='25-34' AND IsCurrent=0) OR (AgeCategory='35-44' AND IsCurrent=1)))<>2
    THROW 51003, 'Birthday/flag logging or open rental band resolution failed.', 1;
IF NOT EXISTS (SELECT 1 FROM dbo.EMPLOYEE WHERE LEN(NameAndSurname)=511)
   OR NOT EXISTS (SELECT 1 FROM dbo.CLIENT WHERE LEN(NameAndSurname)=101)
   OR NOT EXISTS (SELECT 1 FROM etl.CarVersion WHERE LEN(LicencePlate)=255)
    THROW 51004, 'Valid source text lost.', 1;
""")
        self.sql(self.window("2020-01-01", "2021-02-05", 3) + self.script(32), error=50021)
        self.sql(self.window("2019-01-01", "2021-02-06", 3) + self.script(31), error=50023)
        self.sql("USE SigmaPolDW; INSERT src.Service VALUES ('20210206','20210207');")
        self.sql(self.window("2020-01-01", "2021-02-06", 3) + self.script(32), error=50022)
        # Old enough at snapshot cutoff, but not on the day the car was issued.
        self.sql("USE SigmaPolDW; DELETE src.Service; INSERT src.Client VALUES ('03221000005','C','D','female');"
                 " INSERT src.Rent VALUES ('03221000005','20210209','20210211','20210211');")
        self.sql(self.window("2020-01-01", "2021-02-11", 3) + self.script(32), error=50034)
