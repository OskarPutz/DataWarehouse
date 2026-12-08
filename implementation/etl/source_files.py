"""Validate a generated snapshot without connecting to SQL Server (standard library).

RentMaster's input is headerless, pipe-delimited Windows-1250 with LF terminators.
The source databases use Polish_CI_AS VARCHAR on SQL Server for Linux: Excel text
is normalized to NFC and must be representable in Windows-1250, never replaced.
Errors identify cells/records, not their contents.
"""
import csv
import os
import posixpath
import re
import unicodedata
import xml.etree.ElementTree as ET
import zipfile
from datetime import date, datetime
from decimal import Decimal, InvalidOperation
from pathlib import Path


class SourceFileError(ValueError):
    """Malformed source; message is safe to show in the ETL log."""


CLIENT = ("first_name", "last_name", "PESEL", "age", "gender", "drivers_licence_number", "phone_number")
SURVEY = ("rent_id", "car_condition_rating", "experienced_issues", "likelihood_to_rent_again", "additional_comments")
_M = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
_R = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}"
_PKG = "{http://schemas.openxmlformats.org/package/2006/relationships}"
_CELL = re.compile(r"([A-Z]{1,3})([1-9][0-9]{0,6})\Z")


def _fail(where, why):
    raise SourceFileError(f"{where}: {why}") from None


def _string(item):
    # Rich text can have several runs and may also have phonetic guides (not values).
    return "".join(el.text or "" for el in item.findall(f"{_M}t") + item.findall(f"{_M}r/{_M}t"))


def _number(text, where):
    try:
        n = Decimal(text)
        if not n.is_finite() or (n and abs(n.adjusted()) > 308):
            _fail(where, "invalid Excel number")
        # Return exact integers for number cells written as 2.0 or 2E+0.
        return str(int(n)) if n == n.to_integral_value() else str(n)
    except (InvalidOperation, ValueError):
        _fail(where, "invalid Excel number")


def _sheet_rows(path, columns):
    """Yield (row number, cell values) from the first sheet. Absent optional cells are blank."""
    try:
        with zipfile.ZipFile(path) as book:
            wb = ET.fromstring(book.read("xl/workbook.xml"))
            first = wb.find(f"{_M}sheets/{_M}sheet")
            if first is None:
                _fail(path.name, "no worksheet")
            links = ET.fromstring(book.read("xl/_rels/workbook.xml.rels"))
            link = next((el for el in links.findall(f"{_PKG}Relationship")
                         if el.get("Id") == first.get(f"{_R}id")), None)
            if link is None or link.get("TargetMode") == "External" or not link.get("Target"):
                _fail(path.name, "missing local worksheet")
            target = posixpath.normpath(posixpath.join("xl", link.get("Target"))).lstrip("/")
            strings = []
            if "xl/sharedStrings.xml" in book.namelist():
                strings = [_string(el) for el in ET.fromstring(book.read("xl/sharedStrings.xml")).findall(f"{_M}si")]

            last_row = 0
            with book.open(target) as sheet:
                for _, row in ET.iterparse(sheet, events=("end",)):
                    if row.tag != f"{_M}row":
                        continue
                    rn = int(row.get("r", str(last_row + 1)))
                    where = f"{path.name} row {rn}"
                    if rn <= last_row or rn > 1048576 or (not last_row and rn != 1):
                        _fail(where, "invalid worksheet row ordering")
                    last_row = rn
                    values = [""] * len(columns)
                    used = set()
                    for cell in row.findall(f"{_M}c"):
                        ref = _CELL.fullmatch(cell.get("r", ""))
                        if not ref or int(ref[2]) != rn:
                            _fail(where, "invalid cell reference")
                        index = 0
                        for ch in ref[1]:
                            index = index * 26 + ord(ch) - ord("A") + 1
                        if index > len(columns) or index in used:
                            _fail(where, "extra or duplicate column")
                        used.add(index)
                        field = f"{where} column {columns[index - 1]}"
                        if cell.find(f"{_M}f") is not None:
                            _fail(field, "expected a value, not a formula")
                        kind = cell.get("t", "n")
                        v = cell.findtext(f"{_M}v", "")
                        if kind == "inlineStr":
                            inline = cell.find(f"{_M}is")
                            v = _string(inline) if inline is not None else ""
                        elif kind == "s":
                            if not re.fullmatch(r"[0-9]+", v) or int(v) >= len(strings):
                                _fail(field, "invalid shared string reference")
                            v = strings[int(v)]
                        elif kind == "n" and v:
                            v = _number(v, field)
                            # Numeric cells omit leading zeroes; PESEL has a fixed width.
                            if columns[index - 1] == "PESEL" and v.isascii() and v.isdigit():
                                v = v.zfill(11)
                        elif kind == "b":
                            if v not in ("0", "1") or columns[index - 1] != "experienced_issues":
                                _fail(field, "unexpected Excel boolean")
                            v = "yes" if v == "1" else "no"
                        elif kind not in ("str", "n"):
                            _fail(field, "unsupported Excel cell type")
                        values[index - 1] = v
                    yield rn, values
                    row.clear()
            if not last_row:
                _fail(path.name, "missing header")
    except SourceFileError:
        raise
    except (OSError, EOFError, zipfile.BadZipFile, ET.ParseError, KeyError, ValueError, RuntimeError):
        _fail(path.name, "unreadable or invalid XLSX")


def _text(v, width, where, *, optional=False, strip=True):
    v = unicodedata.normalize("NFC", v)
    if not v.strip():
        if optional:
            return ""
        _fail(where, "required value is blank")
    if strip:
        v = v.strip()
    try:
        size = len(v.encode("cp1250"))
    except UnicodeEncodeError:
        _fail(where, "text is not representable in Windows-1250 (Polish source VARCHAR)")
    if size > width or "\x00" in v:
        _fail(where, f"invalid text for VARCHAR({width})")
    return v


def _integer(v, lo, hi, where):
    if not re.fullmatch(r"[0-9]{1,11}", v.strip()) or not lo <= int(v) <= hi:
        _fail(where, f"expected integer {lo}..{hi}")
    return int(v)


def _pesel(v, gender, where):
    if not re.fullmatch(r"[0-9]{11}", v):
        _fail(where, "expected an 11-digit PESEL")
    digits = list(map(int, v))
    if sum(d*w for d, w in zip(digits, (1, 3, 7, 9, 1, 3, 7, 9, 1, 3, 1))) % 10:
        _fail(where, "invalid PESEL checksum")
    century, month = divmod(int(v[2:4]), 20)
    try:
        birthday = date((1900, 2000, 2100, 2200, 1800)[century] + int(v[:2]), month, int(v[4:6]))
    except ValueError:
        _fail(where, "invalid PESEL birth date")
    if gender != ("male" if digits[9] % 2 else "female"):
        _fail(where, "PESEL and gender disagree")
    return birthday


def _unique(key, index, where):
    if key in index:
        _fail(where, "duplicate key")
    index.add(key)


def _export(path, out, clients, rents):
    is_client = path.stem == "clients"
    columns = CLIENT if is_client else SURVEY
    writer = csv.writer(out, lineterminator="\n", quoting=csv.QUOTE_ALL)
    seen = set()
    count = 0
    for rn, row in _sheet_rows(path, columns):
        if rn == 1:
            if tuple(row) != columns:
                _fail(path.name, "unexpected header; expected " + ", ".join(columns))
            writer.writerow(columns)
            continue
        where = f"{path.name} row {rn}"
        if is_client:
            first, last, pid, age, gender, licence, phone = row
            first = _text(first, 50, f"{where} first_name")
            last = _text(last, 50, f"{where} last_name")
            pid = pid.strip()
            gender = gender.strip().lower()
            birthday = _pesel(pid, gender, f"{where} PESEL/gender")
            if pid in clients:
                _fail(where, "duplicate client key")
            clients[pid] = birthday
            age = _integer(age, 0, 32767, f"{where} age") if age.strip() else ""
            row = (first, last, pid, age, gender, _text(licence, 20, f"{where} drivers_licence_number", optional=True, strip=False),
                   _text(phone, 20, f"{where} phone_number", optional=True, strip=False))
        else:
            rent, rating, issues, again, comments = row
            rent = _integer(rent, 1, 2147483647, f"{where} rent_id")
            if rent not in rents:
                _fail(where, "survey references a missing rental")
            _unique(rent, seen, where)
            rating = _integer(rating, 1, 5, f"{where} car_condition_rating")
            again = _integer(again, 1, 5, f"{where} likelihood_to_rent_again")
            issues = {"yes": "yes", "true": "yes", "1": "yes", "no": "no", "false": "no", "0": "no"}.get(issues.strip().lower())
            if issues is None:
                _fail(f"{where} experienced_issues", "expected yes/no or a boolean")
            row = (rent, rating, issues, again, _text(comments, 200, f"{where} additional_comments", optional=True, strip=False))
        writer.writerow(row)
        count += 1
    return str(count)


# Column order and SQL nullability from schemas/rentmaster.sql. Validate the RAW
# file itself: unlike Excel, a bulk row is not rewritten or normalized.
_BULK = {
    "location": (4, ()), "employee": (4, ()), "car": (10, ()),
    "service": (8, (7,)), "rent": (10, (6, 9)),
}


def _instant(v, where):
    try:
        value = datetime.fromisoformat(v)
        if value.tzinfo is None and value.year >= 1753:
            return value
    except ValueError:
        pass
    _fail(where, "invalid SQL DATETIME")


def _day(v, where):
    try:
        return date.fromisoformat(v)
    except ValueError:
        _fail(where, "invalid SQL DATE")


def _amount(v, where):
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]{1,2})?", v) or Decimal(v) >= 10**10:
        _fail(where, "invalid nonnegative DECIMAL(12,2)")


def _bulk(folder, name, keys, clients):
    width, nullable = _BULK[name]
    path = folder / f"{name}.bulk"
    count = 0
    with path.open("rb") as f:
        for count, raw in enumerate(f, 1):
            where = f"{path.name} row {count}"
            if not raw.endswith(b"\n") or b"\r" in raw or b"\0" in raw:
                _fail(where, "expected LF-terminated Windows-1250 bulk row")
            try:
                row = raw[:-1].decode("cp1250").split("|")
            except UnicodeDecodeError:
                _fail(where, "invalid Windows-1250")
            if len(row) != width:
                _fail(where, f"expected {width} fields")
            for i, v in enumerate(row):
                if (not v.strip() and (i not in nullable or v != "")) or len(v) > 255:
                    _fail(f"{where} column {i + 1}", "required value missing or field too long")

            def id_at(i, low=1):
                return _integer(row[i], low, 2147483647, f"{where} column {i + 1}")

            # SQL business keys use Polish_CI_AS, which ignores case and trailing spaces.
            def plate(i):
                return row[i].rstrip(" ").lower()

            def ref(value, table):
                if value not in keys[table]:
                    _fail(where, f"missing {table} reference")

            _unique(plate(0) if name == "car" else id_at(0), keys[name], where)
            if name == "employee":
                ref(id_at(3), "location")
            elif name == "car":
                ref(id_at(1), "location")
                id_at(5, 0)
                _amount(row[6], where)
                _integer(row[7], 1950, 2100, where)
                if row[8].lower() not in ("petrol", "diesel", "lpg", "electric", "hybrid") or row[9].lower() not in (
                    "suv", "van", "combi", "sedan", "coupe", "sport"
                ):
                    _fail(where, "invalid fuel or car type")
            elif name == "service":
                ref(plate(1), "car")
                if _day(row[3], where) < _day(row[2], where):
                    _fail(where, "service ends before its start")
                id_at(4, 0)
                _amount(row[5], where)
                if row[6].lower() not in ("routine", "accident", "malfunction"):
                    _fail(where, "invalid service type")
            elif name == "rent":
                ref(plate(2), "car")
                ref(id_at(3), "employee")
                if row[1] not in clients:
                    _fail(where, "missing CEO client reference")
                issued = _instant(row[4], where)
                dob = clients[row[1]]
                # Match DATEADD(YEAR, 18, BirthDate), including leap-day birthdays.
                try:
                    adult_from = dob.replace(year=dob.year + 18)
                except ValueError:
                    adult_from = dob.replace(year=dob.year + 18, day=28)
                if issued.date() < adult_from:
                    _fail(where, "client younger than 18 at issue")
                if _instant(row[5], where) < issued or (row[6] and _instant(row[6], where) < issued):
                    _fail(where, "return precedes issue")
                _amount(row[7], where)
                before = id_at(8, 0)
                if row[9] and id_at(9, 0) < before:
                    _fail(where, "mileage decreases")
    return str(count)


def prepare_snapshot(folder: Path, workdir: Path) -> dict[str, str]:
    """Validate all seven inputs; return sqlcmd row counts (decimal strings).

    The caller owns an existing fresh private per-run directory, its handoff to
    SQL Server and its cleanup on *every* exit. Create clients.csv and survey.csv
    exclusively; do not overwrite, log, or leave partially exported source data.
    The runner supplies the container WorkDir and Snapshot variables separately.
    """
    counts = {}
    clients = {}
    keys = {name: set() for name in _BULK}
    created = []

    def workbook(name):
        target = workdir / f"{name}.csv"
        fd = os.open(target, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        created.append(target)
        with os.fdopen(fd, "w", newline="", encoding="cp1250") as out:
            return _export(folder / f"{name}.xlsx", out, clients, keys["rent"])

    try:
        for filename in [*(f"{name}.bulk" for name in _BULK), "clients.xlsx", "survey.xlsx"]:
            if not (folder / filename).is_file():
                _fail(filename, "missing snapshot file")
        counts["ClientRows"] = workbook("clients")
        for name in _BULK:
            counts[name.capitalize() + "Rows"] = _bulk(folder, name, keys, clients)
        counts["SurveyRows"] = workbook("survey")
    except BaseException as exc:
        for path in created:
            path.unlink(missing_ok=True)
        if isinstance(exc, OSError):
            _fail("snapshot", "failed to read inputs or create new private CSV files")
        raise
    return counts
