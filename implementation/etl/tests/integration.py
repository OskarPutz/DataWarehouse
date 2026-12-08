"""SQL Server regression test. Uses only randomly named test DBs and snapshots.

Run: python3 implementation/etl/tests/integration.py [with_partitions|without_partitions]
Requires the project's SQL Server container, its /generator bind mount and openpyxl.
"""
import contextlib
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import uuid

from openpyxl import Workbook

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import run_etl as etl


class FixtureRunner(etl.Runner):
    def __init__(self, variant):
        super().__init__(variant, "rentmaster")
        self.tag = "EtlTest" + uuid.uuid4().hex[:12]

    def execute(self, script):
        # Never pass a product DB identifier to sqlcmd. All production code and
        # :r-free SQL scripts otherwise execute unchanged, on the same SQL engine.
        mapped = re.sub(r"\b(SigmaPolDW|RentMaster|CEO|Survey)\b", lambda m: self.tag + m[1], script)
        super().execute(mapped)

    def assert_sql(self, predicate, message):
        self.execute(etl.batch("USE SigmaPolDW;", f"IF NOT ({predicate}) THROW 50990, '{message}', 1;"))


def pesel(digits):
    return digits + str((-sum(int(d) * w for d, w in zip(digits, (1, 3, 7, 9, 1, 3, 7, 9, 1, 3)))) % 10)


PID = pesel("8001011231")
PID2 = pesel("7502011231")


def workbook(path, rows):
    wb = Workbook()
    for row in rows:
        wb.active.append(row)
    wb.save(path)


def fixture(folder, second, *, conflict=False):
    folder.joinpath("snapshot.json").write_text(
        '{"data_from":"2020-12-26","as_of":"2021-01-12"}' if second else
        '{"data_from":"2020-12-27","as_of":"2021-01-05"}')
    def bulk(name, rows):
        folder.joinpath(name + ".bulk").write_bytes(
            "".join("|".join(map(str, row)) + "\n" for row in rows).encode("cp1250"))
    bulk("location", [(1, "Gdansk", "First Street", "SigmaPol Gdansk Coast"),
                      (2, "Poznan", "Main Street", "SigmaPol Poznan Centre")])
    bulk("employee", [(1, "Jan", "Nowak", 2 if second else 1), (2, "Adam", "Kowal", 1)])
    cars = [("A1", 2 if second else 1, "Toyota", "Corolla", "red", 140, 320 if second else 120, 2020, "petrol", "sedan"),
            ("B2", 1, "Ford", "Focus", "blue", 920, 199, 2019, "diesel", "combi")]
    if second:
        cars.append(("C3", 1, "Kia", "Rio", "black", 10, 170, 2018, "petrol", "sedan"))
    bulk("car", cars)
    rents = [
        (1, PID2 if second else PID, "A1", 2 if second else 1, "2020-12-31T08:00:00", "2021-01-02T08:00:00",
         "2021-01-02T08:00:00", "400.00", 100, 105),
        (2, PID, "A1", 1, "2021-01-03T08:00:00", "2021-01-03T10:00:00", "2021-01-03T12:00:00", "100.00", 105, 106),
        (3, PID, "A1", 1, "2021-01-04T08:00:00", "2021-01-08T08:00:00",
         "2021-01-07T08:00:00" if second else "", "300.00", 106, 135 if second else ""),
    ]
    if not second:
        rents.append((4, PID2, "B2", 2, "2020-12-28T08:00:00", "2020-12-29T08:00:00",
                      "2020-12-29T08:00:00", "100.00", 800, 850))
    bulk("rent", rents)
    bulk("service", [(1, "A1" if conflict else "B2", "2021-01-01" if not second or conflict else "2021-01-08",
                      "2021-01-01" if not second or conflict else "2021-01-08", 900, "230.00",
                      "accident" if second else "routine", "inspection")])
    workbook(folder / "clients.xlsx", [
        ("first_name", "last_name", "PESEL", "age", "gender", "drivers_licence_number", "phone_number"),
        ("Jan", "Nowak", PID, 41, "male", "11111/11/1111", "555111222"),
        ("Adam", "Kowal", PID2, 45, "male", "22222/22/2222", "555222111")])
    workbook(folder / "survey.xlsx", [
        ("rent_id", "car_condition_rating", "experienced_issues", "likelihood_to_rent_again", "additional_comments"),
        (1, 2 if second else 5, "yes" if second else "no", 4, 'Text, with "quotes"')])


def exercise(variant):
    r = FixtureRunner(variant)
    with contextlib.ExitStack() as stack:
        folders = []
        for _ in range(2):
            folder = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=etl.SOURCES, prefix="X")))
            folders.append(folder)
        a, b = folders
        fixture(a, False)
        fixture(b, True, conflict=True)
        try:
            r.load(a.name, True)
            r.assert_sql("EXISTS (SELECT 1 FROM dbo.FLAT_TABLE WHERE RentNo=3 AND [Date]='20210105' AND RentedDay=1 AND IdleDay=0)", "open rental lost")
            r.assert_sql("EXISTS (SELECT 1 FROM dbo.FLAT_TABLE WHERE RentNo=2 AND RentalDays=1 AND LateRent=1)", "same-day return incorrect")
            r.assert_sql("EXISTS (SELECT 1 FROM dbo.FLAT_TABLE WHERE ServiceNo=1 AND ServiceMileage=900)", "workshop reading lost")
            r.assert_sql("NOT EXISTS (SELECT 1 FROM dbo.FLAT_TABLE WHERE LicencePlate='A1' AND [MonthNo]=1 AND MonthStartMileage<>105)", "wrong monthly mileage")
            try:
                r.load(b.name, False)
            except subprocess.CalledProcessError:
                pass
            else:
                raise AssertionError("Overlapping service and rent unexpectedly published")
            r.assert_sql(f"(SELECT COUNT(*) FROM etl.LoadWindow)=1 AND NOT EXISTS (SELECT 1 FROM CEO.dbo.SourceLoad WHERE Snapshot<>'{a.name}') AND EXISTS (SELECT 1 FROM dbo.FLAT_TABLE WHERE RentNo=4)", "failed publication leaked")
            fixture(b, True)
            r.load(b.name, False)
            r.assert_sql("NOT EXISTS (SELECT 1 FROM dbo.FLAT_TABLE WHERE RentNo=4) AND NOT EXISTS (SELECT 1 FROM dbo.FLAT_TABLE WHERE RentNo=1 AND EmployeeNo<>2)", "event correction lost")
            r.assert_sql("EXISTS (SELECT 1 FROM dbo.FLAT_TABLE WHERE LicencePlate='C3' AND [Date]='20201226' AND IdleDay=1)", "new car missing idle history")
            r.assert_sql("EXISTS (SELECT 1 FROM dbo.FLAT_TABLE WHERE LicencePlate='A1' AND [Date]='20210101' AND CarAgeCategory='up to 1 year' AND PriceCategory='economy') AND EXISTS (SELECT 1 FROM dbo.FLAT_TABLE WHERE LicencePlate='A1' AND [Date]='20210112' AND PriceCategory='premium')", "SCD or anniversary incorrect")
            r.assert_sql("(SELECT SUM(KmDriven) FROM dbo.CAR_DAY WHERE RentNo=3)=29 AND EXISTS (SELECT 1 FROM dbo.[DATE] WHERE [Date]='20210105' AND Vacation='winter holiday')", "distance or calendar incorrect")
            r.inspect("verify")
            r.inspect("fingerprint")
        finally:
            r.inspect("reset")  # FixtureRunner maps all four names, including in the reset script.
    print(f"PASS {variant}: initial, failed increment rollback, corrected retry, verify, fingerprint")


if __name__ == "__main__":
    for v in sys.argv[1:] or etl.VARIANTS:
        if v not in etl.VARIANTS:
            raise SystemExit("Unknown warehouse variant")
        exercise(v)
