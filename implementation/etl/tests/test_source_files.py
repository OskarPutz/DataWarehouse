import csv
import io
import os
import re
import sys
import tempfile
import unittest
import zipfile
from contextlib import redirect_stdout
from pathlib import Path
from xml.etree import ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from source_files import CLIENT, SURVEY, SourceFileError, prepare_snapshot


def pesel(prefix):
    """Make synthetic identifiers for tests: prefix is the 10 non-check digits."""
    return prefix + str(-sum(int(d) * w for d, w in zip(prefix, (1, 3, 7, 9, 1, 3, 7, 9, 1, 3))) % 10)


PID = pesel("0022291231")  # leap day, year 2000, male, two leading zeroes
PERSON = ["  Łukasz", "Z\u0307ak", PID, "23", " MaLe ", '001/04,"7"', "+48 001-099"]
ANSWER = ["1", "4", " YeS ", "5", 'Miło, "tak".\nDziękuję.']
RENT = f"1|{PID}|WA 101|2|2023-02-28T08:00:00|2023-03-01T10:00:00|2023-03-01T10:00:00|99.50|10|20\n"


def xlsx(path, rows):
    """Tiny OOXML workbook; (type, value) tuples represent typed cells."""
    main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    rel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    pkg = "http://schemas.openxmlformats.org/package/2006/relationships"
    sheet = ET.Element("worksheet", xmlns=main)
    data = ET.SubElement(sheet, "sheetData")
    for rn, values in enumerate(rows, 1):
        row = ET.SubElement(data, "row", r=str(rn))
        for cn, item in enumerate(values):
            if item is None:
                continue  # Excel omits unset cells
            kind, value = item if isinstance(item, tuple) else ("inlineStr", item)
            cell = ET.SubElement(row, "c", r=f"{chr(65 + cn)}{rn}", t=kind)
            if kind == "inlineStr":
                ET.SubElement(ET.SubElement(cell, "is"), "t").text = value
            elif kind == "formula":
                ET.SubElement(cell, "f").text = value
            else:
                ET.SubElement(cell, "v").text = value
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("xl/workbook.xml", f'<workbook xmlns="{main}" xmlns:r="{rel}"><sheets><sheet r:id="r1"/></sheets></workbook>')
        z.writestr("xl/_rels/workbook.xml.rels", f'<Relationships xmlns="{pkg}"><Relationship Id="r1" Target="/xl/worksheets/first.xml"/></Relationships>')
        z.writestr("xl/sharedStrings.xml", f'<sst xmlns="{main}"><si><r><t>Łu</t></r><r><t>kasz</t></r><rPh><t>ignored</t></rPh></si></sst>')
        z.writestr("xl/worksheets/first.xml", ET.tostring(sheet, encoding="utf-8"))


class PrepareSnapshotTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.work = self.folder / "work"
        self.work.mkdir(mode=0o700)
        for name, data in {
            "location": "3|Łódź|Łódzka 1|SigmaPol Łódź Centrum\n",
            "employee": "2|Łucja|Nowak|3\n",
            "car": "WA 101|3|Marka|Model|blue|10|99.50|2020|LPG|combi\n",
            "service": "1|WA 101|2023-03-02|2023-03-03|20|2.50|routine|\n",
            "rent": RENT,
        }.items():
            (self.folder / f"{name}.bulk").write_bytes(data.encode("cp1250"))
        self.clients(PERSON)
        self.answers(ANSWER)

    def clients(self, *rows):
        xlsx(self.folder / "clients.xlsx", (CLIENT, *rows))

    def answers(self, *rows):
        xlsx(self.folder / "survey.xlsx", (SURVEY, *rows))

    def exported(self, name):
        with (self.work / (name + ".csv")).open(encoding="cp1250", newline="") as out:
            return list(csv.reader(out))

    def reject(self, pattern):
        with self.assertRaisesRegex(SourceFileError, pattern) as e:
            prepare_snapshot(self.folder, self.work)
        for value in (PID, PERSON[-1], PERSON[-2]):
            self.assertNotIn(value, str(e.exception))
        self.assertEqual(list(self.work.iterdir()), [], "partial personal data left after failure")

    def test_roundtrip_csv_counts_privacy_and_unicode_normalization(self):
        log = io.StringIO()
        with redirect_stdout(log):
            counts = prepare_snapshot(self.folder, self.work)
        self.assertEqual(counts, {k: "1" for k in ("LocationRows", "EmployeeRows", "CarRows", "ServiceRows", "RentRows", "ClientRows", "SurveyRows")})
        self.assertEqual(log.getvalue(), "")
        self.assertEqual(self.exported("clients"), [list(CLIENT), ["Łukasz", "Żak", PID, "23", "male", *PERSON[-2:]]])
        self.assertEqual(self.exported("survey"), [list(SURVEY), ["1", "4", "yes", "5", ANSWER[-1]]])
        if os.name == "posix":
            self.assertEqual((self.work / "clients.csv").stat().st_mode & 0o077, 0)
        sql = "".join((Path(__file__).resolve().parents[1] / "sql" / n).read_text() for n in
                      ("11_load_source_rentmaster.sql", "12_load_source_excel.sql"))
        self.assertEqual(set(re.findall(r"\$\((\w+Rows)\)", sql)), set(counts))

    def test_shared_rich_text_numeric_pesel_and_sparse_optional_columns(self):
        self.clients([("s", "0"), "Nowak", ("n", f"{int(PID)}.0"), None, "male"])
        self.answers([("n", "1.0"), ("n", "4E+0"), ("b", "0"), ("n", "1")])
        prepare_snapshot(self.folder, self.work)
        self.assertEqual(self.exported("clients")[1], ["Łukasz", "Nowak", PID, "", "male", "", ""])
        self.assertEqual(self.exported("survey")[1], ["1", "4", "no", "1", ""])

    def test_true_and_empty_workbooks(self):
        self.answers(["1", "1", ("b", "1"), "2"])
        with tempfile.TemporaryDirectory() as work:
            prepare_snapshot(self.folder, Path(work))
            self.assertIn('"yes"', (Path(work) / "survey.csv").read_text())
        self.answers()
        self.assertEqual(prepare_snapshot(self.folder, self.work)["SurveyRows"], "0")

    def test_headers_are_exact(self):
        for header in (CLIENT[:-1], (*CLIENT, "surprise"), (*CLIENT[:1], CLIENT[0], *CLIENT[2:]), CLIENT[::-1]):
            with self.subTest(header=header):
                xlsx(self.folder / "clients.xlsx", (header, PERSON))
                self.reject("unexpected header|extra or duplicate column")

    def test_no_truncation_or_skipping_blank_keys_or_rows(self):
        for row in ([], ["Anna"], [*PERSON[:2], " ", *PERSON[3:]], [*PERSON, "lost"]):
            with self.subTest(shape=len(row)):
                self.clients(row)
                self.reject("clients.xlsx row 2")
        self.clients(PERSON)
        for row in ([None, *ANSWER[1:]], [*ANSWER[:1], "", *ANSWER[2:]], [*ANSWER, "lost"]):
            self.answers(row)
            self.reject("survey.xlsx row 2")

    def test_peSEL_invalid_without_logging_value(self):
        for pid, gender in ((PID[:-1] + str((int(PID[-1]) + 1) % 10), "male"), (PID, "female"),
                            (pesel("0122291231"), "male"), (pesel("0133291231"), "male"), (PID[1:], "male")):
            self.clients([*PERSON[:2], pid, PERSON[3], gender, *PERSON[-2:]])
            self.reject("PESEL")

    def test_bad_optional_age_formula_typed_error_or_overlong_text(self):
        for index, value in ((3, "unknown"), (3, "-1"), (2, ("formula", "1+1")), (0, ("e", "#NAME?")),
                             (0, ("s", "-1")), (1, "A" * 51), (5, "L" * 21), (6, "8" * 21)):
            row = PERSON.copy()
            row[index] = value
            self.clients(row)
            self.reject("clients.xlsx row 2")

    def test_unrepresentable_text_and_malformed_raw_bytes_are_not_replaced(self):
        self.answers([*ANSWER[:-1], "Żółć 😃"])
        self.reject("not representable in Windows-1250")
        self.answers(ANSWER)
        (self.folder / "location.bulk").write_bytes(b"3|\x81|a|x\n")
        self.reject("location.bulk row 1: invalid Windows-1250")

    def test_invalid_ratings_boolean_duplicate_and_orphan_surveys(self):
        for row in (["2", *ANSWER[1:]], ["1", "-1", *ANSWER[2:]], ["1", "4", "2", *ANSWER[3:]], [*ANSWER[:3], "6"]):
            self.answers(row)
            self.reject("survey.xlsx row 2")
        self.answers(ANSWER, ANSWER)
        self.reject("duplicate key")
        self.clients(PERSON, PERSON)
        self.reject("duplicate client key")

    def test_bulk_schema_dates_references_identity_and_optional_fields(self):
        path = self.folder / "rent.bulk"
        for data in (RENT + "\n", RENT.replace("1|", "|", 1), RENT * 2, RENT.replace("WA 101", "XYZ"),
                     RENT.replace("2023-", "2017-"), RENT.replace("99.50", "oops"), RENT.replace("|10|20", "|30|20"),
                     RENT.replace("|10|20", "|10|20|"), RENT[:-1], RENT.replace("\n", "\r\n")):
            path.write_bytes(data.encode())
            self.reject("rent.bulk")
        path.write_text(RENT.replace("|2023-03-01T10:00:00|99.50|10|20", "||99.50|10|"))
        self.assertEqual(prepare_snapshot(self.folder, self.work)["RentRows"], "1")

    def test_missing_and_damaged_sources_fail_without_exports(self):
        (self.folder / "survey.xlsx").write_bytes(b"not an xlsx")
        self.reject("survey.xlsx: unreadable or invalid XLSX")
        (self.folder / "survey.xlsx").unlink()
        self.reject("missing snapshot file")

    def test_output_is_exclusive_and_not_overwritten(self):
        occupied = self.work / "survey.csv"
        occupied.write_text("keep")
        with self.assertRaises(SourceFileError):
            prepare_snapshot(self.folder, self.work)
        self.assertEqual(list(self.work.iterdir()), [occupied])
        self.assertEqual(occupied.read_text(), "keep")


if __name__ == "__main__":
    unittest.main()
