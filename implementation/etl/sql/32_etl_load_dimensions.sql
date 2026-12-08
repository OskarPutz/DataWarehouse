-- ETL step 32: ETL load, part 1 of 2 - DIMENSIONS (RentMaster + CEO Excel -> SigmaPolDW). Run before script 33.
--
-- sqlcmd variables:  LoadNo     1 = initial load, 2, 3, ... = incremental loads
--                    Snapshot   name of the source snapshot (only recorded in etl.LoadWindow)
--                    SnapshotFrom, SnapshotTo   manifest data_from, as_of (inclusive ISO dates)
--
-- The sources keep only the current state (a car has one rental point and one daily price), so the history of the SCD2
-- dimensions is built from load to load: when a load finds a changed tuple, the current version is closed and a new
-- version is created, valid from the first day after the data of the previous load (etl.LoadWindow.VersionsFrom).
--
--   0. load window   declared fleet history through the snapshot cutoff, even without activity
--   1. LOCATION      new rental points are inserted; City, District and Street are overwritten (SCD1);
--                    Status = 'closed' for rental points removed from the source, otherwise 'open'
--   2. CAR (SCD2)    a new version when the rental point (location_id) or the price category (from Price_per_day) changes;
--                    the other attributes are overwritten in all versions (SCD1)
--   3. EMPLOYEE      special tuple "not rented"; a new version when the employee moves to another rental point (SCD2);
--      (SCD2)        Name and Surname are overwritten in all versions (SCD1)
--   4. CLIENT (SCD2) special tuple "not rented"; one version per age category of the client: the categories on the days of
--                    their rents and the category on the last day of the data (IsCurrent = 1);
--                    Name, Surname and Gender are overwritten in all versions (SCD1); DateOfBirth is decoded from PESEL
-- The staging tables etl.StgLocation / StgCar / StgEmployee / StgClient are recreated on every load and used again by script 33.
:on error exit
USE SigmaPolDW;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @LoadNo INT = $(LoadNo);
DECLARE @LogStart INT = ISNULL((SELECT MAX(LogId) FROM etl.LoadLog), 0);
DECLARE @SnapshotFrom DATE = CONVERT(DATE, '$(SnapshotFrom)', 23), @DataTo DATE = CONVERT(DATE, '$(SnapshotTo)', 23);
DECLARE @DataFrom DATE, @PrevTo DATE, @VersionsFrom DATE, @n INT;

-- ============================================================ 0. load window
IF @LoadNo <> (SELECT ISNULL(MAX(LoadNo), 0) + 1 FROM etl.LoadWindow)
    THROW 50031, 'Loads must run in order (1, 2, ...).', 1;
EXEC etl.ResolveSnapshotWindow @SnapshotFrom, @DataTo, @DataFrom OUTPUT;
SELECT @PrevTo = DataTo FROM etl.LoadWindow WHERE LoadNo = @LoadNo - 1;
SET @VersionsFrom = CASE WHEN @PrevTo IS NULL THEN '19000101' ELSE DATEADD(DAY, 1, @PrevTo) END;

BEGIN TRY
BEGIN TRANSACTION;

-- ============================================================ staging (source data in warehouse terms)
DROP TABLE IF EXISTS etl.StgLocation, etl.StgCar, etl.StgEmployee, etl.StgClient;

CREATE TABLE etl.StgLocation (
    location_id  INT         NOT NULL PRIMARY KEY,
    LocationName VARCHAR(255) NOT NULL UNIQUE,
    City         VARCHAR(255) NOT NULL,
    District     VARCHAR(255) NOT NULL,
    Street       VARCHAR(255) NOT NULL
);
-- District is the part of the name after the city: "SigmaPol Kraków Nowa Huta" -> "Nowa Huta".
INSERT etl.StgLocation (location_id, LocationName, City, District, Street)
SELECT l.location_id, l.[Name], l.City,
       CASE WHEN CHARINDEX(' ' + l.City + ' ', l.[Name]) > 0
            THEN SUBSTRING(l.[Name], CHARINDEX(' ' + l.City + ' ', l.[Name]) + LEN(l.City) + 2, 255)
            ELSE l.[Name] END,
       l.Street
FROM RentMaster.dbo.Location AS l;

CREATE TABLE etl.StgCar (
    LicencePlate   VARCHAR(255) NOT NULL PRIMARY KEY,
    LocationName   VARCHAR(255) NOT NULL,
    Brand          VARCHAR(255) NOT NULL,
    Model          VARCHAR(255) NOT NULL,
    [Type]         VARCHAR(255) NOT NULL,
    FuelType       VARCHAR(255) NOT NULL,
    Color          VARCHAR(255) NOT NULL,
    ProductionYear SMALLINT    NOT NULL,
    PriceCategory  VARCHAR(15) NOT NULL,
    MileageCurrent INT         NOT NULL
);
INSERT etl.StgCar (LicencePlate, LocationName, Brand, Model, [Type], FuelType, Color, ProductionYear, PriceCategory, MileageCurrent)
SELECT c.licence_plate, l.LocationName, c.Brand, c.Model, c.[type], c.fuel_type, c.Color, c.car_year,
       CASE WHEN c.Price_per_day < 200 THEN 'economy' WHEN c.Price_per_day < 300 THEN 'standard'
            WHEN c.Price_per_day < 400 THEN 'premium' ELSE 'luxury' END,
       c.Mileage_current
FROM RentMaster.dbo.Car AS c
JOIN etl.StgLocation AS l ON l.location_id = c.location_id;

CREATE TABLE etl.StgEmployee (
    EmployeeNo   INT         NOT NULL PRIMARY KEY,
    LocationName VARCHAR(255) NOT NULL,
    Name         VARCHAR(255) NOT NULL,
    Surname      VARCHAR(255) NOT NULL
);
INSERT etl.StgEmployee (EmployeeNo, LocationName, Name, Surname)
SELECT e.employee_id, l.LocationName, e.[Name], e.Surname
FROM RentMaster.dbo.Employee AS e
JOIN etl.StgLocation AS l ON l.location_id = e.location_id;

CREATE TABLE etl.StgClient (
    PID         CHAR(11)    NOT NULL PRIMARY KEY,
    Name        VARCHAR(50) NOT NULL,
    Surname     VARCHAR(50) NOT NULL,
    Gender      VARCHAR(10) NOT NULL,
    DateOfBirth DATE        NOT NULL
);
-- PESEL: YYMMDD..., the month encodes the century (+80: 1800s, +0: 1900s, +20: 2000s, +40: 2100s, +60: 2200s).
INSERT etl.StgClient (PID, Name, Surname, Gender, DateOfBirth)
SELECT c.PESEL, c.FirstName, c.LastName, c.Gender,
       DATEFROMPARTS(CASE m.MM / 20 WHEN 4 THEN 1800 WHEN 0 THEN 1900 WHEN 1 THEN 2000 WHEN 2 THEN 2100 ELSE 2200 END
                         + CAST(LEFT(c.PESEL, 2) AS INT),
                     m.MM % 20, CAST(SUBSTRING(c.PESEL, 5, 2) AS INT))
FROM CEO.dbo.Client AS c
CROSS APPLY (SELECT CAST(SUBSTRING(c.PESEL, 3, 2) AS INT) AS MM) AS m;

-- A client's age is monotone. If the first day of a rent is adult, so are all later covered days.
-- DATEADD(YEAR) maps a February 29 anniversary to February 28 in a non-leap year.
IF EXISTS (SELECT 1 FROM etl.StgClient WHERE DATEADD(YEAR, 18, DateOfBirth) > @DataTo)
    THROW 50033, 'The client snapshot contains someone under 18 or not yet born at its cutoff.', 1;
IF EXISTS (SELECT 1 FROM RentMaster.dbo.Rent AS r LEFT JOIN etl.StgClient AS c ON c.PID = r.client_PESEL
           WHERE c.PID IS NULL OR DATEADD(YEAR, 18, c.DateOfBirth) > CAST(r.date_issued AS DATE))
    THROW 50034, 'A rental has no CEO client or its client was under 18 on the issue date.', 1;
IF EXISTS (SELECT 1 FROM etl.StgEmployee WHERE EmployeeNo = 0)
    THROW 50035, 'Source employee number 0 is reserved for the not-rented dimension member.', 1;

    INSERT etl.LoadWindow (LoadNo, Snapshot, DataFrom, DataTo, VersionsFrom)
    VALUES (@LoadNo, '$(Snapshot)', @DataFrom, @DataTo, @VersionsFrom);

    -- ============================================================ 1. LOCATION (SCD1, Status)
    INSERT dbo.LOCATION (LocationName, City, District, Street, [Status])
    SELECT s.LocationName, s.City, s.District, s.Street, 'open'
    FROM etl.StgLocation AS s
    WHERE NOT EXISTS (SELECT 1 FROM dbo.LOCATION AS l WHERE l.LocationName = s.LocationName);
    INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'LOCATION: rental points inserted', @@ROWCOUNT);

    UPDATE l SET City = s.City, District = s.District, Street = s.Street
    FROM dbo.LOCATION AS l
    JOIN etl.StgLocation AS s ON s.LocationName = l.LocationName
    WHERE l.City <> s.City OR l.District <> s.District OR l.Street <> s.Street;
    INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'LOCATION: addresses overwritten (SCD1)', @@ROWCOUNT);

    UPDATE l SET [Status] = CASE WHEN EXISTS (SELECT 1 FROM etl.StgLocation AS s WHERE s.LocationName = l.LocationName)
                                 THEN 'open' ELSE 'closed' END
    FROM dbo.LOCATION AS l
    WHERE l.[Status] <> CASE WHEN EXISTS (SELECT 1 FROM etl.StgLocation AS s WHERE s.LocationName = l.LocationName)
                             THEN 'open' ELSE 'closed' END;
    INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'LOCATION: status changed (open / closed)', @@ROWCOUNT);

    -- ============================================================ 2. CAR (SCD2 on rental point and price category)
    UPDATE c SET Brand = s.Brand, Model = s.Model, [Type] = s.[Type], FuelType = s.FuelType, Color = s.Color,
                 ProductionYear = s.ProductionYear
    FROM dbo.CAR AS c
    JOIN etl.StgCar AS s ON s.LicencePlate = c.LicencePlate
    WHERE c.Brand <> s.Brand OR c.Model <> s.Model OR c.[Type] <> s.[Type] OR c.FuelType <> s.FuelType
       OR c.Color <> s.Color OR c.ProductionYear <> s.ProductionYear;
    INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'CAR: attributes overwritten (SCD1)', @@ROWCOUNT);

    -- close the current versions whose rental point or price category changed
    UPDATE c SET IsCurrent = 0
    FROM dbo.CAR AS c
    JOIN etl.StgCar AS s ON s.LicencePlate = c.LicencePlate
    JOIN dbo.LOCATION AS l ON l.LocationName = s.LocationName
    WHERE c.IsCurrent = 1 AND (c.Id_Location <> l.Id_Location OR c.PriceCategory <> s.PriceCategory);
    SET @n = @@ROWCOUNT;
    UPDATE v SET ValidTo = DATEADD(DAY, -1, @VersionsFrom)
    FROM etl.CarVersion AS v
    JOIN dbo.CAR AS c ON c.Id_Car = v.Id_Car
    WHERE c.IsCurrent = 0 AND v.ValidTo IS NULL;
    INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'CAR: versions closed (SCD2)', @n);

    -- new cars and new versions of the changed ones
    INSERT dbo.CAR (Id_Location, LicencePlate, Brand, Model, [Type], FuelType, Color, ProductionYear, PriceCategory, IsCurrent)
    SELECT l.Id_Location, s.LicencePlate, s.Brand, s.Model, s.[Type], s.FuelType, s.Color, s.ProductionYear, s.PriceCategory, 1
    FROM etl.StgCar AS s
    JOIN dbo.LOCATION AS l ON l.LocationName = s.LocationName
    WHERE NOT EXISTS (SELECT 1 FROM dbo.CAR AS c WHERE c.LicencePlate = s.LicencePlate AND c.IsCurrent = 1)
    ORDER BY s.LicencePlate;
    INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'CAR: versions inserted', @@ROWCOUNT);

    -- the first version of a car is valid from the beginning, a later one from the first day of this load
    INSERT etl.CarVersion (Id_Car, LicencePlate, ValidFrom, ValidTo)
    SELECT c.Id_Car, c.LicencePlate,
           CASE WHEN EXISTS (SELECT 1 FROM etl.CarVersion AS v WHERE v.LicencePlate = c.LicencePlate) THEN @VersionsFrom ELSE '19000101' END,
           NULL
    FROM dbo.CAR AS c
    WHERE NOT EXISTS (SELECT 1 FROM etl.CarVersion AS v WHERE v.Id_Car = c.Id_Car);

    -- ============================================================ 3. EMPLOYEE (special tuple, SCD2 on rental point)
    IF NOT EXISTS (SELECT 1 FROM dbo.EMPLOYEE WHERE EmployeeNo = 0)
    BEGIN
        INSERT dbo.EMPLOYEE (Id_Location, EmployeeNo, Name, Surname, NameAndSurname, IsCurrent)
        VALUES (NULL, 0, 'not rented', 'not rented', 'not rented', 1);
        INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'EMPLOYEE: special tuple "not rented" inserted', 1);
    END;

    UPDATE e SET Name = s.Name, Surname = s.Surname, NameAndSurname = s.Name + ' ' + s.Surname
    FROM dbo.EMPLOYEE AS e
    JOIN etl.StgEmployee AS s ON s.EmployeeNo = e.EmployeeNo
    WHERE e.Name <> s.Name OR e.Surname <> s.Surname;
    INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'EMPLOYEE: names overwritten (SCD1)', @@ROWCOUNT);

    UPDATE e SET IsCurrent = 0
    FROM dbo.EMPLOYEE AS e
    JOIN etl.StgEmployee AS s ON s.EmployeeNo = e.EmployeeNo
    JOIN dbo.LOCATION AS l ON l.LocationName = s.LocationName
    WHERE e.IsCurrent = 1 AND e.Id_Location <> l.Id_Location;
    SET @n = @@ROWCOUNT;
    UPDATE v SET ValidTo = DATEADD(DAY, -1, @VersionsFrom)
    FROM etl.EmployeeVersion AS v
    JOIN dbo.EMPLOYEE AS e ON e.Id_Employee = v.Id_Employee
    WHERE e.IsCurrent = 0 AND v.ValidTo IS NULL;
    INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'EMPLOYEE: versions closed (SCD2)', @n);

    INSERT dbo.EMPLOYEE (Id_Location, EmployeeNo, Name, Surname, NameAndSurname, IsCurrent)
    SELECT l.Id_Location, s.EmployeeNo, s.Name, s.Surname, s.Name + ' ' + s.Surname, 1
    FROM etl.StgEmployee AS s
    JOIN dbo.LOCATION AS l ON l.LocationName = s.LocationName
    WHERE NOT EXISTS (SELECT 1 FROM dbo.EMPLOYEE AS e WHERE e.EmployeeNo = s.EmployeeNo AND e.IsCurrent = 1)
    ORDER BY s.EmployeeNo;
    INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'EMPLOYEE: versions inserted', @@ROWCOUNT);

    INSERT etl.EmployeeVersion (Id_Employee, EmployeeNo, ValidFrom, ValidTo)
    SELECT e.Id_Employee, e.EmployeeNo,
           CASE WHEN EXISTS (SELECT 1 FROM etl.EmployeeVersion AS v WHERE v.EmployeeNo = e.EmployeeNo) THEN @VersionsFrom ELSE '19000101' END,
           NULL
    FROM dbo.EMPLOYEE AS e
    WHERE NOT EXISTS (SELECT 1 FROM etl.EmployeeVersion AS v WHERE v.Id_Employee = e.Id_Employee);

    -- ============================================================ 4. CLIENT (special tuple, SCD2 on age category)
    IF NOT EXISTS (SELECT 1 FROM dbo.CLIENT WHERE PID = '00000000000')
    BEGIN
        INSERT dbo.CLIENT (PID, Name, Surname, NameAndSurname, Gender, DateOfBirth, AgeCategory, IsCurrent)
        VALUES ('00000000000', 'not rented', 'not rented', 'not rented', 'not rented', NULL, 'not rented', 1);
        INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'CLIENT: special tuple "not rented" inserted', 1);
    END;

    UPDATE c SET Name = s.Name, Surname = s.Surname, NameAndSurname = s.Name + ' ' + s.Surname, Gender = s.Gender,
                 DateOfBirth = s.DateOfBirth
    FROM dbo.CLIENT AS c
    JOIN etl.StgClient AS s ON s.PID = c.PID
    WHERE c.Name <> s.Name OR c.Surname <> s.Surname OR c.Gender <> s.Gender OR c.DateOfBirth <> s.DateOfBirth;
    INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'CLIENT: names overwritten (SCD1)', @@ROWCOUNT);

    -- Intersect rental ranges with birthday bands instead of enumerating each rental day.
    -- Closed rentals exclude the return date, except a same-day rental occupies its issue date.
    -- A NULL actual return occupies every day through the inclusive snapshot cutoff.
    DROP TABLE IF EXISTS #ClientRentalSpan, #ClientCategory;
    SELECT r.client_PESEL AS PID, t.Issued AS FirstDay,
           CASE WHEN t.Returned IS NULL THEN @DataTo
                ELSE GREATEST(t.Issued, DATEADD(DAY, -1, t.Returned)) END AS LastDay
    INTO #ClientRentalSpan
    FROM RentMaster.dbo.Rent AS r
    CROSS APPLY (SELECT CAST(r.date_issued AS DATE) AS Issued, CAST(r.date_returned_actual AS DATE) AS Returned) AS t;
    CREATE CLUSTERED INDEX IX_ClientRentalSpan ON #ClientRentalSpan(PID, FirstDay);

    CREATE TABLE #ClientCategory (PID CHAR(11) COLLATE DATABASE_DEFAULT NOT NULL, AgeCategory VARCHAR(10) COLLATE DATABASE_DEFAULT NOT NULL,
                                  IsCurrent BIT NOT NULL, PRIMARY KEY (PID, AgeCategory));
    INSERT #ClientCategory (PID, AgeCategory, IsCurrent)
    SELECT s.PID, b.Category, f.IsCurrent
    FROM etl.StgClient AS s
    CROSS JOIN (VALUES ('18-24',18,25), ('25-34',25,35), ('35-44',35,45), ('45-54',45,55),
                       ('55-64',55,65), ('65+',65,NULL)) AS b(Category, MinAge, NextAge)
    CROSS APPLY (SELECT DATEADD(YEAR, b.MinAge, s.DateOfBirth) AS FirstDay,
                        ISNULL(DATEADD(YEAR, b.NextAge, s.DateOfBirth), CONVERT(DATE,'99991231')) AS Until) AS d
    CROSS APPLY (SELECT CASE WHEN @DataTo >= d.FirstDay AND @DataTo < d.Until THEN 1 ELSE 0 END AS IsCurrent) AS f
    WHERE f.IsCurrent = 1 OR EXISTS (SELECT 1 FROM #ClientRentalSpan AS r WHERE r.PID = s.PID
                                     AND r.FirstDay < d.Until AND r.LastDay >= d.FirstDay);

    -- Log every previously stored flag that actually changes, whether its band is present in this snapshot or not.
    UPDATE c SET IsCurrent = ISNULL(cc.IsCurrent, 0)
    FROM dbo.CLIENT AS c
    JOIN etl.StgClient AS s ON s.PID = c.PID
    LEFT JOIN #ClientCategory AS cc ON cc.PID = c.PID AND cc.AgeCategory = c.AgeCategory
    WHERE c.IsCurrent <> ISNULL(cc.IsCurrent, 0);
    INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'CLIENT: current versions set', @@ROWCOUNT);

    INSERT dbo.CLIENT (PID, Name, Surname, NameAndSurname, Gender, DateOfBirth, AgeCategory, IsCurrent)
    SELECT s.PID, s.Name, s.Surname, s.Name + ' ' + s.Surname, s.Gender, s.DateOfBirth, cc.AgeCategory, cc.IsCurrent
    FROM #ClientCategory AS cc
    JOIN etl.StgClient AS s ON s.PID = cc.PID
    WHERE NOT EXISTS (SELECT 1 FROM dbo.CLIENT AS c WHERE c.PID = cc.PID AND c.AgeCategory = cc.AgeCategory)
    ORDER BY s.PID, cc.AgeCategory;
    INSERT etl.LoadLog (LoadNo, Step, RowsAffected) VALUES (@LoadNo, 'CLIENT: versions inserted (age categories)', @@ROWCOUNT);

    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;

SELECT @DataFrom AS DataFrom, @DataTo AS DataTo, @VersionsFrom AS NewVersionsValidFrom;
SELECT Step, RowsAffected FROM etl.LoadLog WHERE LogId > @LogStart ORDER BY LogId;
GO
