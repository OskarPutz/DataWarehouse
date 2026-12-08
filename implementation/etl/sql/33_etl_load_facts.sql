-- ETL step 33: reconcile the complete RentMaster + Survey snapshot with CAR_DAY.
-- Required: SQL Server 2022, compatibility 160, dimensions/window from step 32.
-- The runner owns the transaction covering this script, verification and publication.
-- Re-derive the desired fleet by business key and day; only write the difference.
-- No previous event list or checkpoint is needed, including on upgrade from the old loader.
:on error exit
USE SigmaPolDW;
GO
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @LoadNo INT = $(LoadNo), @DataFrom DATE, @DataTo DATE;
SELECT @DataFrom = DataFrom, @DataTo = DataTo FROM etl.LoadWindow WHERE LoadNo = @LoadNo;
IF @DataFrom IS NULL OR @DataTo IS NULL OR @DataFrom > @DataTo
    THROW 50040, 'Missing or invalid load window; run the dimension load first.', 1;
IF EXISTS (SELECT 1 FROM etl.LoadLog WHERE LoadNo = @LoadNo AND Step LIKE 'FACT CAR_DAY: rows inserted%')
    THROW 50041, 'The facts of this load have already been loaded.', 1;

-- Retire only the scratch tables owned by the previous implementation. New scratch
-- data is session-local; large range joins use integer fleet keys, not 255-byte plates.
DROP TABLE IF EXISTS etl.StgCarDay, etl.StgServiceDay, etl.StgRentDay, etl.StgCarWindow, etl.StgService, etl.StgRent;
DROP TABLE IF EXISTS #Fleet33, #Rent33, #Service33, #RentDay33, #ServiceDay33, #Day33, #Desired33, #Delta33;

SELECT CONVERT(INT, ROW_NUMBER() OVER (ORDER BY c.LicencePlate)) AS FleetId, c.LicencePlate, c.ProductionYear,
       GREATEST(@DataFrom, DATEFROMPARTS(c.ProductionYear, 1, 1)) AS FleetStart,
       fr.mileage_before AS FirstRentMileage, COALESCE(fr.mileage_before, c.MileageCurrent) AS InitialMileage
INTO #Fleet33
FROM etl.StgCar AS c
OUTER APPLY (SELECT TOP (1) r.mileage_before FROM RentMaster.dbo.Rent AS r
             WHERE r.car_licence_plate = c.LicencePlate ORDER BY r.date_issued, r.rent_id) AS fr;
CREATE UNIQUE CLUSTERED INDEX IX_Fleet33 ON #Fleet33(FleetId);
CREATE UNIQUE INDEX IX_Plate33 ON #Fleet33(LicencePlate);

-- Closed rents occupy [issue, return), except same-date returns occupy the issue
-- day. An open rent occupies [issue, cutoff], with no final duration/cost/distance.
SELECT r.rent_id AS RentNo, f.FleetId, r.employee_id AS EmployeeNo, r.client_PESEL AS PID,
       cl.DateOfBirth, x.IssueDate, CONVERT(TINYINT, DATEPART(HOUR, r.date_issued)) AS IssueHour,
       x.ReturnDate, r.mileage_before AS MileageBefore, r.mileage_after AS MileageAfter,
       CONVERT(BIGINT, CASE WHEN x.ReturnDate IS NOT NULL THEN r.mileage_after - r.mileage_before ELSE 0 END) AS DistanceKm,
       CASE WHEN x.ReturnDate IS NULL THEN DATEDIFF(DAY, x.IssueDate, @DataTo) + 1
            ELSE GREATEST(1, DATEDIFF(DAY, x.IssueDate, x.ReturnDate)) END AS CoveredDays,
       CASE WHEN x.ReturnDate IS NULL THEN 'open' WHEN r.date_returned_actual > r.date_returned_planned THEN 'late'
            ELSE 'on time' END AS ReturnStatus,
       CASE WHEN r.date_returned_actual > r.date_returned_planned
            THEN DATEDIFF(DAY, r.date_returned_planned, r.date_returned_actual) ELSE 0 END AS DelayDays,
       CONVERT(MONEY, CASE WHEN x.ReturnDate IS NULL THEN 0 ELSE r.cost END) AS RentCost,
       CONVERT(TINYINT, CASE WHEN a.RentId IS NULL THEN 0 ELSE 1 END) AS SurveyAnswered,
       ISNULL(a.CarConditionRating, 0) AS CarConditionRating,
       CONVERT(TINYINT, CASE WHEN a.ExperiencedIssues = 'yes' THEN 1 ELSE 0 END) AS IssuesReported,
       ISNULL(a.LikelihoodToRentAgain, 0) AS LikelihoodToRentAgain
INTO #Rent33
FROM RentMaster.dbo.Rent AS r
LEFT JOIN #Fleet33 AS f ON f.LicencePlate = r.car_licence_plate
LEFT JOIN etl.StgClient AS cl ON cl.PID = r.client_PESEL
LEFT JOIN Survey.dbo.Answer AS a ON a.RentId = r.rent_id
CROSS APPLY (VALUES (CONVERT(DATE, r.date_issued), CONVERT(DATE, r.date_returned_actual))) AS x(IssueDate, ReturnDate);
CREATE UNIQUE CLUSTERED INDEX IX_Rent33 ON #Rent33(RentNo);

IF EXISTS (SELECT 1 FROM #Rent33 WHERE DateOfBirth IS NULL OR DATEADD(YEAR, 18, DateOfBirth) > IssueDate)
    THROW 50043, 'A rent refers to an unknown client or a client younger than 18 at issue.', 1;
IF EXISTS (SELECT 1 FROM #Rent33 WHERE ReturnDate IS NOT NULL AND MileageAfter IS NULL)
    THROW 50046, 'A returned rent is missing its final odometer reading.', 1;

SELECT s.service_id AS ServiceNo, f.FleetId, s.start_date AS StartDate, s.end_date AS EndDate,
       s.[type] AS ServiceType, s.mileage AS ServiceMileage, CONVERT(MONEY, s.cost) AS ServiceCost,
       GREATEST(0, s.mileage - COALESCE(LAG(s.mileage) OVER
           (PARTITION BY f.FleetId ORDER BY s.start_date, s.service_id), f.FirstRentMileage, s.mileage)) AS KmSinceLastService
INTO #Service33
FROM RentMaster.dbo.Service AS s
LEFT JOIN #Fleet33 AS f ON f.LicencePlate = s.car_licence_plate;
CREATE UNIQUE CLUSTERED INDEX IX_Service33 ON #Service33(ServiceNo);

-- Do not silently drop events when bad source dates put them outside their fleet.
IF EXISTS (SELECT 1 FROM #Rent33 AS r LEFT JOIN #Fleet33 AS f ON f.FleetId = r.FleetId
           WHERE f.FleetId IS NULL OR r.IssueDate < f.FleetStart OR r.IssueDate > @DataTo OR r.ReturnDate > @DataTo)
   OR EXISTS (SELECT 1 FROM #Service33 AS s LEFT JOIN #Fleet33 AS f ON f.FleetId = s.FleetId
              WHERE f.FleetId IS NULL OR s.StartDate < f.FleetStart OR s.EndDate > @DataTo)
    THROW 50045, 'A rent or service is outside its car fleet window.', 1;

-- Cumulative nearest-cent allocation (integer arithmetic): daily differences telescope
-- to exactly the odometer delta, e.g. 1 km / 3 days = .33, .34, .33. Start-of-day
-- Mileage is the interpolated odometer rounded to the nearest whole km (the fact type).
SELECT r.FleetId, DATEADD(DAY, n.value, r.IssueDate) AS D, r.RentNo,
       r.MileageBefore + CONVERT(INT, (r.DistanceKm * n.value + r.CoveredDays / 2) / r.CoveredDays) AS StartMileage,
       CONVERT(DECIMAL(8,2), (cm.AfterCents - cm.BeforeCents) / 100.0) AS KmDriven
INTO #RentDay33
FROM #Rent33 AS r
CROSS APPLY GENERATE_SERIES(0, r.CoveredDays - 1, 1) AS n
CROSS APPLY (VALUES ((r.DistanceKm * 100 * n.value       + r.CoveredDays / 2) / r.CoveredDays,
                     (r.DistanceKm * 100 * (n.value + 1) + r.CoveredDays / 2) / r.CoveredDays)) AS cm(BeforeCents, AfterCents);
-- The model permits one occupying rent/service per plate/day. Never pick an
-- arbitrary event to cover collisions; fail the load instead.
CREATE UNIQUE CLUSTERED INDEX IX_RentDay33 ON #RentDay33(FleetId, D);

SELECT s.FleetId, DATEADD(DAY, n.value, s.StartDate) AS D, s.ServiceNo
INTO #ServiceDay33
FROM #Service33 AS s CROSS APPLY GENERATE_SERIES(0, DATEDIFF(DAY, s.StartDate, s.EndDate), 1) AS n;
CREATE UNIQUE CLUSTERED INDEX IX_ServiceDay33 ON #ServiceDay33(FleetId, D);
IF EXISTS (SELECT 1 FROM #RentDay33 AS r JOIN #ServiceDay33 AS s ON s.FleetId = r.FleetId AND s.D = r.D)
    THROW 50042, 'A car is rented and in service on the same day.', 1;

SELECT f.FleetId, DATEADD(DAY, n.value, f.FleetStart) AS D
INTO #Day33
FROM #Fleet33 AS f CROSS APPLY GENERATE_SERIES(0, DATEDIFF(DAY, f.FleetStart, @DataTo), 1) AS n;
CREATE UNIQUE CLUSTERED INDEX IX_Day33 ON #Day33(FleetId, D);

-- A same-day return's ending odometer takes effect the NEXT morning; otherwise the
-- return date is already the first uncovered day. A new rent/service reading that
-- morning supersedes the return. Between observations, carry the latest value (not
-- the maximum; retrospective corrections need not be monotone across events).
;WITH Returns AS (
    SELECT FleetId, CASE WHEN IssueDate = ReturnDate THEN DATEADD(DAY, 1, NULLIF(ReturnDate, CONVERT(DATE,'99991231')))
                         ELSE ReturnDate END AS EffectiveDate, MileageAfter
    FROM #Rent33 WHERE ReturnDate IS NOT NULL AND MileageAfter IS NOT NULL
), MileageDay AS (
    SELECT d.FleetId, d.D, rd.RentNo, sd.ServiceNo, rd.KmDriven,
           LAST_VALUE(COALESCE(rd.StartMileage, sv.ServiceMileage, ret.MileageAfter)) IGNORE NULLS
               OVER (PARTITION BY d.FleetId ORDER BY d.D ROWS UNBOUNDED PRECEDING) AS LastMileage
    FROM #Day33 AS d
    LEFT JOIN #RentDay33 AS rd ON rd.FleetId = d.FleetId AND rd.D = d.D
    LEFT JOIN #ServiceDay33 AS sd ON sd.FleetId = d.FleetId AND sd.D = d.D
    LEFT JOIN #Service33 AS sv ON sv.ServiceNo = sd.ServiceNo
    LEFT JOIN Returns AS ret ON ret.FleetId = d.FleetId AND ret.EffectiveDate = d.D
)
SELECT md.FleetId, md.D AS [Date], dt.Id_Date, cv.Id_Car, ev.Id_Employee, cl.Id_Client,
       t.Id_Time AS Id_IssueTime, j.Id_Junk, r.RentNo, s.ServiceNo,
       CONVERT(TINYINT, fl.Rented) AS RentedDay, CONVERT(TINYINT, fl.Serviced) AS ServiceDay,
       CONVERT(TINYINT, 1 - fl.Serviced) AS AvailableDay, CONVERT(TINYINT, 1 - fl.Serviced - fl.Rented) AS IdleDay,
       a.Mileage, ISNULL(md.KmDriven, 0) AS KmDriven, CONVERT(TINYINT, fl.RentStart) AS RentStarted,
       IIF(fl.RentStart = 1, r.RentCost, CONVERT(MONEY, 0)) AS RentCost,
       CONVERT(SMALLINT, IIF(fl.RentStart = 1 AND r.ReturnDate IS NOT NULL, r.CoveredDays, 0)) AS RentalDays,
       CONVERT(SMALLINT, IIF(fl.RentStart = 1, r.DelayDays, 0)) AS DelayDays,
       CONVERT(TINYINT, fl.ServiceStart) AS ServiceStarted, IIF(fl.ServiceStart = 1, s.ServiceCost, CONVERT(MONEY, 0)) AS ServiceCost,
       IIF(fl.ServiceStart = 1, s.KmSinceLastService, 0) AS KmSinceLastService,
       CONVERT(TINYINT, IIF(fl.RentStart = 1, r.SurveyAnswered, 0)) AS SurveyAnswered,
       CONVERT(TINYINT, IIF(fl.RentStart = 1, r.CarConditionRating, 0)) AS CarConditionRating,
       CONVERT(TINYINT, IIF(fl.RentStart = 1, r.IssuesReported, 0)) AS IssuesReported,
       CONVERT(TINYINT, IIF(fl.RentStart = 1, r.LikelihoodToRentAgain, 0)) AS LikelihoodToRentAgain
INTO #Desired33
FROM MileageDay AS md
JOIN #Fleet33 AS f ON f.FleetId = md.FleetId
LEFT JOIN #Rent33 AS r ON r.RentNo = md.RentNo
LEFT JOIN #Service33 AS s ON s.ServiceNo = md.ServiceNo
CROSS APPLY (VALUES (IIF(r.RentNo IS NULL, 0, 1), IIF(s.ServiceNo IS NULL, 0, 1),
                     IIF(r.IssueDate = md.D, 1, 0), IIF(s.StartDate = md.D, 1, 0))) AS fl(Rented, Serviced, RentStart, ServiceStart)
CROSS APPLY (VALUES (COALESCE(md.LastMileage, f.InitialMileage),
                     DATEDIFF(YEAR, r.DateOfBirth, md.D) -
                       IIF(DATEADD(YEAR, DATEDIFF(YEAR, r.DateOfBirth, md.D), r.DateOfBirth) > md.D, 1, 0),
                     DATEFROMPARTS(f.ProductionYear, 1, 1))) AS a(Mileage, ClientAge, Produced)
LEFT JOIN dbo.[DATE] AS dt ON dt.[Date] = md.D
LEFT JOIN etl.CarVersion AS cv ON cv.LicencePlate = f.LicencePlate AND md.D BETWEEN cv.ValidFrom AND ISNULL(cv.ValidTo, '99991231')
LEFT JOIN etl.EmployeeVersion AS ev ON ev.EmployeeNo = ISNULL(r.EmployeeNo, 0) AND md.D BETWEEN ev.ValidFrom AND ISNULL(ev.ValidTo, '99991231')
LEFT JOIN dbo.CLIENT AS cl ON cl.PID = ISNULL(r.PID, '00000000000') AND cl.AgeCategory =
    CASE WHEN r.RentNo IS NULL THEN 'not rented' WHEN a.ClientAge <= 24 THEN '18-24' WHEN a.ClientAge <= 34 THEN '25-34'
         WHEN a.ClientAge <= 44 THEN '35-44' WHEN a.ClientAge <= 54 THEN '45-54' WHEN a.ClientAge <= 64 THEN '55-64' ELSE '65+' END
LEFT JOIN dbo.[TIME] AS t ON t.[Hour] IS NOT DISTINCT FROM (CASE WHEN fl.RentStart = 1 THEN r.IssueHour END)
LEFT JOIN dbo.JUNK AS j ON j.ReturnStatus = COALESCE(r.ReturnStatus, 'not rented') AND j.RentalLength =
    CASE WHEN r.RentNo IS NULL THEN 'not rented' WHEN r.ReturnDate IS NULL THEN 'open' WHEN r.CoveredDays <= 3 THEN '1 to 3 days'
         WHEN r.CoveredDays <= 7 THEN '4 to 7 days' WHEN r.CoveredDays <= 14 THEN '8 to 14 days' ELSE 'more than 14 days' END
    AND j.ServiceType = ISNULL(s.ServiceType, 'none') AND j.MileageCategory =
    CASE WHEN a.Mileage < 50000 THEN 'up to 50 000 km' WHEN a.Mileage < 100000 THEN '50 000 to 100 000 km'
         WHEN a.Mileage < 200000 THEN '100 000 to 200 000 km' ELSE 'over 200 000 km' END
    AND j.CarAgeCategory =
    CASE WHEN md.D <= DATEADD(YEAR, 1, a.Produced) THEN 'up to 1 year' WHEN md.D <= DATEADD(YEAR, 3, a.Produced) THEN '1 to 3 years'
         WHEN md.D <= DATEADD(YEAR, 5, a.Produced) THEN '3 to 5 years' ELSE 'over 5 years' END;

-- LEFT joins retain missing lookups. The unique index also rejects ambiguous ones
-- (even if a missing match elsewhere would have cancelled it in a row-count test).
IF EXISTS (SELECT 1 FROM #Desired33 WHERE Id_Date IS NULL OR Id_Car IS NULL OR Id_Employee IS NULL
           OR Id_Client IS NULL OR Id_IssueTime IS NULL OR Id_Junk IS NULL)
    THROW 50044, 'Missing DATE, CAR, EMPLOYEE, CLIENT, TIME or JUNK dimension key for a car day.', 1;
CREATE UNIQUE CLUSTERED INDEX IX_DesiredKeys33 ON #Desired33(Id_Car, Id_Date);
CREATE UNIQUE INDEX IX_DesiredGrain33 ON #Desired33(FleetId, [Date]);

-- Compare by resolved physical grain so an SCD key correction removes the obsolete
-- version too. Include BOTH dates for the partitioned schema. Null-safe comparisons,
-- not checksums: no collision can hide a correction. Repair any duplicate old keys.
-- Leave the runner's transaction untouched; direct execution still publishes atomically.
DECLARE @OwnTransaction BIT = IIF(@@TRANCOUNT = 0, 1, 0);
BEGIN TRY
IF @OwnTransaction = 1 BEGIN TRANSACTION;
DECLARE @HasDate BIT = IIF(COL_LENGTH('dbo.CAR_DAY', 'Date') IS NULL, 0, 1),
        @OldRows BIT = IIF(EXISTS (SELECT 1 FROM dbo.CAR_DAY), 1, 0),
        @Inserted INT = 0, @Deleted INT = 0, @sql NVARCHAR(MAX);
CREATE TABLE #Delta33 (Id_Car INT NOT NULL, Id_Date INT NOT NULL, PRIMARY KEY (Id_Car, Id_Date));
IF @OldRows = 1
BEGIN
    SET @sql = N'INSERT #Delta33 (Id_Car, Id_Date)
        SELECT COALESCE(f.Id_Car, w.Id_Car), COALESCE(f.Id_Date, w.Id_Date)
        FROM dbo.CAR_DAY AS f FULL JOIN #Desired33 AS w ON w.Id_Car = f.Id_Car AND w.Id_Date = f.Id_Date
        GROUP BY COALESCE(f.Id_Car, w.Id_Car), COALESCE(f.Id_Date, w.Id_Date)
        HAVING COUNT_BIG(*) <> 1 OR MAX(CASE WHEN f.Id_Car IS NULL OR w.Id_Car IS NULL ' +
        CASE WHEN @HasDate = 1 THEN N'OR f.[Date] IS DISTINCT FROM w.[Date] ' ELSE N'' END + N'
            OR f.Id_Employee IS DISTINCT FROM w.Id_Employee OR f.Id_Client IS DISTINCT FROM w.Id_Client
            OR f.Id_IssueTime IS DISTINCT FROM w.Id_IssueTime OR f.Id_Junk IS DISTINCT FROM w.Id_Junk
            OR f.RentNo IS DISTINCT FROM w.RentNo OR f.ServiceNo IS DISTINCT FROM w.ServiceNo
            OR f.RentedDay IS DISTINCT FROM w.RentedDay OR f.ServiceDay IS DISTINCT FROM w.ServiceDay
            OR f.AvailableDay IS DISTINCT FROM w.AvailableDay OR f.IdleDay IS DISTINCT FROM w.IdleDay
            OR f.Mileage IS DISTINCT FROM w.Mileage OR f.KmDriven IS DISTINCT FROM w.KmDriven
            OR f.RentStarted IS DISTINCT FROM w.RentStarted OR f.RentCost IS DISTINCT FROM w.RentCost
            OR f.RentalDays IS DISTINCT FROM w.RentalDays OR f.DelayDays IS DISTINCT FROM w.DelayDays
            OR f.ServiceStarted IS DISTINCT FROM w.ServiceStarted OR f.ServiceCost IS DISTINCT FROM w.ServiceCost
            OR f.KmSinceLastService IS DISTINCT FROM w.KmSinceLastService OR f.SurveyAnswered IS DISTINCT FROM w.SurveyAnswered
            OR f.CarConditionRating IS DISTINCT FROM w.CarConditionRating OR f.IssuesReported IS DISTINCT FROM w.IssuesReported
            OR f.LikelihoodToRentAgain IS DISTINCT FROM w.LikelihoodToRentAgain THEN 1 ELSE 0 END) = 1;';
    EXEC sys.sp_executesql @sql;
    DELETE f FROM dbo.CAR_DAY AS f JOIN #Delta33 AS x ON x.Id_Car = f.Id_Car AND x.Id_Date = f.Id_Date;
    SET @Deleted = @@ROWCOUNT;
END;

DECLARE @Columns NVARCHAR(MAX) = N'Id_Date, ' + IIF(@HasDate = 1, N'[Date], ', N'') + N'Id_Car, Id_Employee, Id_Client,
    Id_IssueTime, Id_Junk, RentNo, ServiceNo, RentedDay, ServiceDay, AvailableDay, IdleDay, Mileage, KmDriven,
    RentStarted, RentCost, RentalDays, DelayDays, ServiceStarted, ServiceCost, KmSinceLastService, SurveyAnswered,
    CarConditionRating, IssuesReported, LikelihoodToRentAgain';
SET @sql = N'INSERT dbo.CAR_DAY WITH (TABLOCK) (' + @Columns + N') SELECT ' + @Columns + N' FROM #Desired33 AS w ' +
    CASE WHEN @OldRows = 1 THEN N'WHERE EXISTS (SELECT 1 FROM #Delta33 AS x WHERE x.Id_Car = w.Id_Car AND x.Id_Date = w.Id_Date) '
         ELSE N'' END + N'ORDER BY w.[Date], w.Id_Car; SET @rows = @@ROWCOUNT;';
EXEC sys.sp_executesql @sql, N'@rows INT OUTPUT', @rows = @Inserted OUTPUT;

INSERT etl.LoadLog (LoadNo, Step, RowsAffected)
VALUES (@LoadNo, 'FACT CAR_DAY: rows deleted (changed or removed)', @Deleted),
       (@LoadNo, 'FACT CAR_DAY: rows inserted', @Inserted);
IF @OwnTransaction = 1 COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF @OwnTransaction = 1 AND XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;
SELECT @DataFrom AS FleetDataFrom, @DataTo AS FleetDataTo, @Deleted AS RowsDeleted, @Inserted AS RowsInserted;
DROP TABLE #Delta33, #Desired33, #Day33, #ServiceDay33, #RentDay33, #Service33, #Rent33, #Fleet33;
GO
