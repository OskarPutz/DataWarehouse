-- ETL step 31: reference dimensions that are "generated prior to ETL": DATE, TIME and JUNK.
--   DATE : whole calendar years of the declared fleet window, including inactive days.
--          Public holidays include Easter-based dates and Christmas Eve from 2025.
--          Vacation represents the national union of the published winter, Christmas and summer breaks.
--          DATE has no region or spring-break category. Local school closures are not holidays here.
--          Legacy heuristic Vacation values are corrected in place (the fact keys do not change).
--   TIME : the 24 hours of a day + the special tuple "no rent" (Hour NULL).
--   JUNK : the original 960 combinations plus the 'open'/'open' pair (64 combinations).
USE SigmaPolDW;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @SnapshotFrom DATE = CONVERT(DATE, '$(SnapshotFrom)', 23), @SnapshotTo DATE = CONVERT(DATE, '$(SnapshotTo)', 23);
DECLARE @From DATE, @To DATE = DATEFROMPARTS(YEAR(@SnapshotTo), 12, 31);
EXEC etl.ResolveSnapshotWindow @SnapshotFrom, @SnapshotTo, @From OUTPUT;
SET @From = DATEFROMPARTS(YEAR(@From), 1, 1);
DECLARE @LoadNo INT = (SELECT ISNULL(MAX(LoadNo), 0) + 1 FROM etl.LoadWindow);

-- ---------------------------------------------------------------- holidays and school holidays
DROP TABLE IF EXISTS #Holiday, #Vacation, #SchoolYear;
CREATE TABLE #Holiday  (HDate DATE NOT NULL PRIMARY KEY, Name VARCHAR(50) COLLATE DATABASE_DEFAULT NOT NULL);
CREATE TABLE #Vacation (VFrom DATE NOT NULL PRIMARY KEY, VTo DATE NOT NULL, Name VARCHAR(20) COLLATE DATABASE_DEFAULT NOT NULL);

-- Inclusive national union of the overlapping/contiguous regional winter terms (NOT six weeks by rule).
-- The academic calendar spans two calendar years; December comes from the following academic calendar.
-- Ministry of Education, "Kalendarz roku szkolnego", including the amended 2021 nationwide COVID break:
-- https://www.gov.pl/web/edukacja/kalendarz-roku-szkolnego-20182019  (page title: 2019/2020)
-- https://www.gov.pl/web/edukacja/kalendarz-roku-szkolnego-2020-21
-- https://www.gov.pl/web/edukacja/kalendarz-roku-szkolnego-20212022
-- https://www.gov.pl/web/edukacja/kalendarz-roku-szkolnego-20222023
-- https://www.gov.pl/web/edukacja/kalendarz-roku-szkolnego-2023-2024
-- https://www.gov.pl/web/edukacja/kalendarz-roku-szkolnego-20242025
-- https://www.gov.pl/web/edukacja/kalendarz-roku-szkolnego-20252026
-- https://www.gov.pl/web/edukacja/ministerstwo-edukacji-narodowej-oglosilo-kalendarz-roku-szkolnego-20262027
CREATE TABLE #SchoolYear (Y INT PRIMARY KEY, WinterStart DATE NOT NULL, WinterEnd DATE NOT NULL,
                          SummerStart DATE NOT NULL, ChristmasStart DATE NOT NULL);
INSERT #SchoolYear VALUES
    (2020, '20200113', '20200223', '20200627', '20201223'),
    (2021, '20210104', '20210117', '20210626', '20211223'),
    (2022, '20220117', '20220227', '20220625', '20221223'),
    (2023, '20230116', '20230226', '20230624', '20231223'),
    (2024, '20240115', '20240225', '20240622', '20241223'),
    (2025, '20250120', '20250302', '20250628', '20251222'),
    (2026, '20260119', '20260301', '20260627', '20261223');

IF EXISTS (SELECT value FROM GENERATE_SERIES(YEAR(@From), YEAR(@To), 1) EXCEPT SELECT Y FROM #SchoolYear)
    THROW 50023, 'Unsupported school calendar year: extend the official Polish school-break reference before loading.', 1;
INSERT #Vacation (VFrom, VTo, Name)
SELECT WinterStart, WinterEnd, 'winter holiday' FROM #SchoolYear
UNION ALL SELECT SummerStart, DATEFROMPARTS(Y, 8, 31), 'summer holiday' FROM #SchoolYear
UNION ALL SELECT ChristmasStart, DATEFROMPARTS(Y, 12, 31), 'winter holiday' FROM #SchoolYear;

;WITH Years AS (   -- one year more, so the last day of the range knows the holiday of the next day
    SELECT value AS Y FROM GENERATE_SERIES(YEAR(@From), YEAR(@To) + 1, 1)
),
Easter AS (        -- Easter Sunday (Gregorian calendar, Meeus/Jones/Butcher algorithm)
    SELECT y.Y, DATEFROMPARTS(y.Y, s5.mo, (s4.h + s4.l - 7 * s4.m + 33 * s5.mo + 19) % 32) AS EasterSunday
    FROM Years AS y
    CROSS APPLY (SELECT a = y.Y % 19, b = y.Y / 100, c = y.Y % 100)                                       AS s1
    CROSS APPLY (SELECT d = s1.b / 4, e = s1.b % 4, g = (8 * s1.b + 13) / 25, i = s1.c / 4, k = s1.c % 4)   AS s2
    CROSS APPLY (SELECT h = (19 * s1.a + s1.b - s2.d - s2.g + 15) % 30)                                   AS s3
    CROSS APPLY (SELECT h = s3.h, l = (32 + 2 * s2.e + 2 * s2.i - s3.h - s2.k) % 7,
                        m = (s1.a + 11 * s3.h + 19 * ((32 + 2 * s2.e + 2 * s2.i - s3.h - s2.k) % 7)) / 433) AS s4
    CROSS APPLY (SELECT mo = (s4.h + s4.l - 7 * s4.m + 90) / 25)                                          AS s5
)
INSERT #Holiday (HDate, Name)
SELECT DATEFROMPARTS(y.Y, f.M, f.D), f.Name
FROM Years AS y
CROSS JOIN (VALUES (1, 1, 'New Year', 0), (1, 6, 'Epiphany', 0), (5, 1, 'Labour Day', 0), (5, 3, 'Constitution Day', 0),
                   (8, 15, 'Assumption Day', 0), (11, 1, 'All Saints'' Day', 0), (11, 11, 'Independence Day', 0),
                   (12, 24, 'Christmas Eve', 2025), (12, 25, 'Christmas', 0), (12, 26, 'Second Day of Christmas', 0)
           ) AS f (M, D, Name, PublicFromYear)
WHERE y.Y >= f.PublicFromYear
UNION ALL
SELECT DATEADD(DAY, f.Offset, e.EasterSunday), f.Name
FROM Easter AS e
CROSS JOIN (VALUES (0, 'Easter'), (1, 'Easter Monday'), (49, 'Pentecost'), (60, 'Corpus Christi')) AS f (Offset, Name);

-- ---------------------------------------------------------------- DATE
DECLARE @DateRows INT, @DateCorrections INT;
BEGIN TRANSACTION;

UPDATE d SET Vacation = ISNULL(v.Name, 'non-holiday')
FROM dbo.[DATE] AS d
LEFT JOIN #Vacation AS v ON d.[Date] BETWEEN v.VFrom AND v.VTo
WHERE d.[Date] BETWEEN @From AND @To AND d.Vacation <> ISNULL(v.Name, 'non-holiday');
SET @DateCorrections = @@ROWCOUNT;

;WITH Days AS (
    SELECT DATEADD(DAY, value, @From) AS D FROM GENERATE_SERIES(0, DATEDIFF(DAY, @From, @To), 1)
)
INSERT dbo.[DATE] ([Date], [Year], [Quarter], [Month], MonthNo, DayOfWeek, DayOfWeekNo, WorkingDay, Season, Vacation, Holiday, BeforeHolidayDay)
SELECT d.D,
       YEAR(d.D),
       (MONTH(d.D) - 1) / 3 + 1,
       CHOOSE(MONTH(d.D), 'January','February','March','April','May','June','July','August','September','October','November','December'),
       MONTH(d.D),
       CHOOSE(w.No, 'Monday','Tuesday','Wednesday','Thursday','Friday','Saturday','Sunday'),
       w.No,
       CASE WHEN w.No >= 6 OR hol.Name IS NOT NULL THEN 'day off' ELSE 'working day' END,
       CASE WHEN MONTH(d.D) IN (12, 1, 2) THEN 'winter' WHEN MONTH(d.D) IN (3, 4, 5) THEN 'spring'
            WHEN MONTH(d.D) IN (6, 7, 8) THEN 'summer' ELSE 'autumn' END,
       ISNULL(v.Name, 'non-holiday'),
       ISNULL(hol.Name, 'none'),
       ISNULL('tomorrow is ' + nxt.Name, 'none')
FROM Days AS d
CROSS APPLY (SELECT DATEDIFF(DAY, '19000101', d.D) % 7 + 1 AS No) AS w          -- 1900-01-01 was a Monday
LEFT JOIN #Holiday AS hol ON hol.HDate = d.D
LEFT JOIN #Holiday AS nxt ON nxt.HDate = DATEADD(DAY, 1, d.D)
LEFT JOIN #Vacation AS v ON d.D BETWEEN v.VFrom AND v.VTo
WHERE NOT EXISTS (SELECT 1 FROM dbo.[DATE] AS x WHERE x.[Date] = d.D)
ORDER BY d.D;
SET @DateRows = @@ROWCOUNT;

-- ---------------------------------------------------------------- TIME
DECLARE @TimeRows INT;
INSERT dbo.[TIME] ([Hour], TimeOfDay)
SELECT h.Hr,
       CASE WHEN h.Hr IS NULL THEN 'no rent'
            WHEN h.Hr <= 8  THEN 'between 0 and 8'
            WHEN h.Hr <= 12 THEN 'between 9 and 12'
            WHEN h.Hr <= 15 THEN 'between 13 and 15'
            WHEN h.Hr <= 20 THEN 'between 16 and 20'
            ELSE 'between 21 and 23' END
FROM (SELECT CAST(value AS TINYINT) AS Hr FROM GENERATE_SERIES(0, 23, 1)
      UNION ALL SELECT NULL) AS h
WHERE NOT EXISTS (SELECT 1 FROM dbo.[TIME] AS t WHERE t.[Hour] = h.Hr OR (t.[Hour] IS NULL AND h.Hr IS NULL))
ORDER BY CASE WHEN h.Hr IS NULL THEN 1 ELSE 0 END, h.Hr;
SET @TimeRows = @@ROWCOUNT;

-- ---------------------------------------------------------------- JUNK
DECLARE @JunkRows INT;
INSERT dbo.JUNK (ReturnStatus, RentalLength, ServiceType, ServiceKind, MileageCategory, CarAgeCategory)
SELECT p.ReturnStatus, p.RentalLength, s.ServiceType, s.ServiceKind, m.MileageCategory, a.CarAgeCategory
FROM (SELECT r.ReturnStatus, l.RentalLength
      FROM (VALUES ('on time'), ('late'), ('not rented')) AS r (ReturnStatus)
      CROSS JOIN (VALUES ('1 to 3 days'), ('4 to 7 days'), ('8 to 14 days'), ('more than 14 days'), ('not rented')) AS l (RentalLength)
      UNION ALL SELECT 'open', 'open') AS p
CROSS JOIN (VALUES ('routine', 'planned'), ('accident', 'unexpected'), ('malfunction', 'unexpected'), ('none', 'none')) AS s (ServiceType, ServiceKind)
CROSS JOIN (VALUES ('up to 50 000 km'), ('50 000 to 100 000 km'), ('100 000 to 200 000 km'), ('over 200 000 km')) AS m (MileageCategory)
CROSS JOIN (VALUES ('up to 1 year'), ('1 to 3 years'), ('3 to 5 years'), ('over 5 years')) AS a (CarAgeCategory)
WHERE NOT EXISTS (SELECT 1 FROM dbo.JUNK AS j
                  WHERE j.ReturnStatus = p.ReturnStatus AND j.RentalLength = p.RentalLength AND j.ServiceType = s.ServiceType
                    AND j.MileageCategory = m.MileageCategory AND j.CarAgeCategory = a.CarAgeCategory);
SET @JunkRows = @@ROWCOUNT;

INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES
    (@LoadNo, 'reference dimension DATE added', @DateRows),
    (@LoadNo, 'reference dimension DATE vacation corrected', @DateCorrections),
    (@LoadNo, 'reference dimension TIME added', @TimeRows),
    (@LoadNo, 'reference dimension JUNK added', @JunkRows);
COMMIT TRANSACTION;

SELECT @From AS DateFrom, @To AS DateTo, @DateRows AS DateRowsAdded, @DateCorrections AS DateRowsCorrected,
       @TimeRows AS TimeRowsAdded, @JunkRows AS JunkRowsAdded;
GO
