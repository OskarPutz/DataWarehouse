# Survey Excel source (survey.xlsx): results of the post-rental survey, one row per answered rent.
# Written next to the already generated snapshots (output/T1, output/T2) from their rent.bulk and service.bulk;
# the other generated files are not changed. Columns as in the requirements specification:
# A rent_id, B car_condition_rating (1-5), C experienced_issues (yes/no), D likelihood_to_rent_again (1-5), E additional_comments.
# Response sampling is seeded by rent_id. Answers also depend on follow-up services visible in this snapshot:
# the same closed rent can acquire a different answer when a subsequent malfunction or accident becomes known.
# An open rental has no post-return answer yet.
# Usage: python survey.py   (after generator.py)

import random
from datetime import date, datetime, timedelta
from pathlib import Path

from openpyxl import Workbook

OUT = Path(__file__).resolve().parent / "output"
ANSWER_RATE = 0.65   # share of rents with an answered survey
COMMENTS = {"good": ["Clean and comfortable car.", "Very smooth pick-up.", "Friendly staff.", ""],
            "bad": ["Warning light on the dashboard.", "Strange noise from the brakes.", "The car was dirty inside.", ""]}


def read_bulk(path):
    with open(path, encoding="cp1250") as f:
        return [line.rstrip("\n").split("|") for line in f if line.strip()]


def survey(folder):
    # a malfunction or an accident service that starts right after the rent means the client had problems with the car
    failures = {(s[1], date.fromisoformat(s[2])) for s in read_bulk(folder / "service.bulk") if s[6] in ("malfunction", "accident")}
    wb = Workbook(write_only=True)
    ws = wb.create_sheet("Sheet 1")
    ws.append(["rent_id", "car_condition_rating", "experienced_issues", "likelihood_to_rent_again", "additional_comments"])
    answered = 0
    for rent in read_bulk(folder / "rent.bulk"):
        if not rent[6].strip():  # SQL NULL actual return is an empty field in rent.bulk
            continue
        rent_id, plate, returned = int(rent[0]), rent[2], datetime.fromisoformat(rent[6]).date()
        rnd = random.Random(rent_id)
        if rnd.random() >= ANSWER_RATE:
            continue
        failed = any((plate, returned + timedelta(days=d)) in failures for d in (0, 1))
        issues = failed or rnd.random() < 0.05
        rating = rnd.choice([1, 2, 2, 3]) if issues else rnd.choice([3, 4, 4, 5, 5, 5])
        again = max(1, min(5, rating + rnd.choice([-1, 0, 0, 1])))
        ws.append([rent_id, rating, "yes" if issues else "no", again, rnd.choice(COMMENTS["bad" if issues else "good"])])
        answered += 1
    wb.save(folder / "survey.xlsx")
    return answered


if __name__ == "__main__":
    for snapshot in ("T1", "T2"):
        print(f"{snapshot}: {survey(OUT / snapshot)} answered surveys")
