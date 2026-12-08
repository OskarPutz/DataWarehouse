-- Validate the published load against its sources, not against the ETL staging tables.
-- Only session-local temp tables are written. Requires SQL Server 2022, compatibility 160.
:on error exit
USE SigmaPolDW;
GO
SET NOCOUNT ON;

DECLARE @From date, @To date, @Last int, @Snapshot varchar(255);
SELECT TOP (1) @From = DataFrom, @To = DataTo, @Last = LoadNo, @Snapshot = Snapshot
FROM etl.LoadWindow ORDER BY LoadNo DESC;
IF @Last IS NULL THROW 50098, 'Cannot verify: no load window.', 1;
IF OBJECT_ID('dbo.FlatTable','V') IS NULL OR OBJECT_ID('dbo.FLAT_TABLE','U') IS NULL
    THROW 50099, 'Cannot verify: both dbo.FlatTable (view) and dbo.FLAT_TABLE (table) are required.', 1;

CREATE TABLE #vCheck (CheckName varchar(120) NOT NULL, Differences bigint NOT NULL);
INSERT #vCheck
SELECT 'source snapshot labels disagree with warehouse', COUNT_BIG(*)
FROM (VALUES ('RentMaster'), ('CEO Excel'), ('Survey Excel')) AS wanted(Source)
LEFT JOIN CEO.dbo.SourceLoad l ON l.Source = wanted.Source
WHERE l.Snapshot IS DISTINCT FROM @Snapshot;

-- A current RentMaster row cannot attest to yesterday's price or location. Read the
-- small archived source master files of earlier loads (NOT their fact data). The last
-- load is checked against the actual source databases, including any later correction.
SELECT TOP (0) location_id, City, Street, [Name] INTO #vLocationSource FROM RentMaster.dbo.Location;
SELECT TOP (0) employee_id, [Name], Surname, location_id INTO #vEmployeeSource FROM RentMaster.dbo.Employee;
SELECT TOP (0) licence_plate, location_id, Brand, Model, Color, Mileage_current, Price_per_day,
               car_year, fuel_type, [type] INTO #vCarSource FROM RentMaster.dbo.Car;
CREATE TABLE #vObserved (Kind char(1) COLLATE DATABASE_DEFAULT, BK varchar(255) COLLATE DATABASE_DEFAULT,
    Effective date, LoadNo int, LocationName varchar(255) COLLATE DATABASE_DEFAULT, PriceCategory varchar(15) COLLATE DATABASE_DEFAULT);
DECLARE @n int, @label varchar(255), @effective date, @bulk nvarchar(max);
DECLARE history CURSOR LOCAL FAST_FORWARD FOR
    SELECT LoadNo, Snapshot, COALESCE(DATEADD(day, 1, LAG(DataTo) OVER (ORDER BY LoadNo)), CONVERT(date,'19000101'))
    FROM etl.LoadWindow ORDER BY LoadNo;
OPEN history;
FETCH NEXT FROM history INTO @n,@label,@effective;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF @n < @Last
    BEGIN
        IF @label COLLATE Latin1_General_100_BIN2 LIKE '%[^a-zA-Z0-9_-]%' OR @label = ''
            THROW 50099, 'Invalid archive snapshot name in etl.LoadWindow.', 1;
        TRUNCATE TABLE #vLocationSource;
        TRUNCATE TABLE #vEmployeeSource;
        TRUNCATE TABLE #vCarSource;
        SELECT @bulk = STRING_AGG(CONVERT(nvarchar(max), N'BULK INSERT ' + dst + N' FROM ' +
            QUOTENAME(N'/generator/output/' + @label + N'/' + src + N'.bulk','''') +
            N' WITH (FIELDTERMINATOR=''|'', ROWTERMINATOR=''0x0a'', CODEPAGE=''RAW'', KEEPIDENTITY);'), NCHAR(10))
        FROM (VALUES (N'#vLocationSource',N'location'),(N'#vEmployeeSource',N'employee'),(N'#vCarSource',N'car')) x(dst,src);
        EXEC sys.sp_executesql @bulk;
    END;
    ;WITH cars AS (
        SELECT licence_plate, location_id, Price_per_day FROM #vCarSource WHERE @n < @Last
        UNION ALL SELECT licence_plate, location_id, Price_per_day FROM RentMaster.dbo.Car WHERE @n = @Last
    ), emps AS (
        SELECT employee_id, location_id FROM #vEmployeeSource WHERE @n < @Last
        UNION ALL SELECT employee_id, location_id FROM RentMaster.dbo.Employee WHERE @n = @Last
    ), locs AS (
        SELECT location_id, [Name] FROM #vLocationSource WHERE @n < @Last
        UNION ALL SELECT location_id, [Name] FROM RentMaster.dbo.Location WHERE @n = @Last
    )
    INSERT #vObserved
    SELECT 'C', c.licence_plate, @effective, @n, l.[Name],
           CASE WHEN c.Price_per_day < 200 THEN 'economy' WHEN c.Price_per_day < 300 THEN 'standard'
                WHEN c.Price_per_day < 400 THEN 'premium' ELSE 'luxury' END
    FROM cars c JOIN locs l ON l.location_id=c.location_id
    UNION ALL SELECT 'E', CONVERT(varchar(255),e.employee_id), @effective, @n, l.[Name], NULL
    FROM emps e JOIN locs l ON l.location_id=e.location_id;
    FETCH NEXT FROM history INTO @n,@label,@effective;
END;
CLOSE history;
DEALLOCATE history;
INSERT #vObserved VALUES ('E','0','19000101',1,NULL,NULL);

;WITH prev AS (
    SELECT *, ROW_NUMBER() OVER (PARTITION BY Kind,BK ORDER BY LoadNo) AS seq,
           LAG(LocationName) OVER (PARTITION BY Kind,BK ORDER BY LoadNo) AS prevLoc,
           LAG(PriceCategory) OVER (PARTITION BY Kind,BK ORDER BY LoadNo) AS prevPrice
    FROM #vObserved
), changes AS (
    SELECT Kind,BK,CASE WHEN seq=1 THEN CONVERT(date,'19000101') ELSE Effective END AS Starts,
           LocationName,PriceCategory
    FROM prev WHERE seq=1 OR LocationName IS DISTINCT FROM prevLoc OR PriceCategory IS DISTINCT FROM prevPrice
)
SELECT *, DATEADD(day,-1,LEAD(Starts) OVER (PARTITION BY Kind,BK ORDER BY Starts)) AS Ends INTO #vHistory FROM changes;

-- Full joins deliberately include unused dimension rows, missing maps, and orphan maps.
SELECT 'C' AS Kind, c.Id_Car AS Id, c.LicencePlate AS BK, v.LicencePlate AS MapBK, v.ValidFrom, v.ValidTo,
       c.IsCurrent, l.LocationName, c.PriceCategory
INTO #vMapped
FROM dbo.CAR c FULL JOIN etl.CarVersion v ON v.Id_Car=c.Id_Car LEFT JOIN dbo.LOCATION l ON l.Id_Location=c.Id_Location
UNION ALL
SELECT 'E', e.Id_Employee, CONVERT(varchar(255),e.EmployeeNo), CONVERT(varchar(255),v.EmployeeNo), v.ValidFrom, v.ValidTo,
       e.IsCurrent, l.LocationName, NULL
FROM dbo.EMPLOYEE e FULL JOIN etl.EmployeeVersion v ON v.Id_Employee=e.Id_Employee LEFT JOIN dbo.LOCATION l ON l.Id_Location=e.Id_Location;
INSERT #vCheck
SELECT 'CAR/EMPLOYEE dimension and validity map disagree', COUNT_BIG(*) FROM #vMapped
WHERE BK IS DISTINCT FROM MapBK OR ValidFrom IS NULL OR ValidTo < ValidFrom
   OR IsCurrent <> CASE WHEN ValidTo IS NULL THEN 1 ELSE 0 END;
INSERT #vCheck
SELECT 'overlapping CAR or EMPLOYEE versions', COUNT_BIG(*) FROM #vMapped a JOIN #vMapped b
ON a.Kind=b.Kind AND a.MapBK=b.MapBK AND a.Id<b.Id
AND a.ValidFrom<=ISNULL(b.ValidTo,'99991231') AND b.ValidFrom<=ISNULL(a.ValidTo,'99991231');
INSERT #vCheck
SELECT 'SCD intervals, price or location differ from source snapshot history', COUNT_BIG(*)
FROM #vHistory h FULL JOIN #vMapped m ON m.Kind=h.Kind AND m.BK=h.BK AND m.ValidFrom=h.Starts
WHERE h.BK IS NULL OR m.Id IS NULL OR h.Ends IS DISTINCT FROM m.ValidTo
   OR h.PriceCategory IS DISTINCT FROM m.PriceCategory OR h.LocationName IS DISTINCT FROM m.LocationName;

INSERT #vCheck
SELECT 'location address/status differs from source', COUNT_BIG(*)
FROM RentMaster.dbo.Location s FULL JOIN dbo.LOCATION l ON l.LocationName=s.[Name]
WHERE l.Id_Location IS NULL OR l.[Status] <> CASE WHEN s.location_id IS NULL THEN 'closed' ELSE 'open' END
   OR (s.location_id IS NOT NULL AND (s.City<>l.City OR s.Street<>l.Street OR l.District <>
       CASE WHEN CHARINDEX(' '+s.City+' ',s.[Name])>0 THEN SUBSTRING(s.[Name],CHARINDEX(' '+s.City+' ',s.[Name])+LEN(s.City)+2,255)
            ELSE s.[Name] END));
INSERT #vCheck
SELECT 'car SCD1 attributes differ from source', COUNT_BIG(*)
FROM dbo.CAR c JOIN RentMaster.dbo.Car s ON c.LicencePlate=s.licence_plate
WHERE c.ProductionYear<>s.car_year OR c.Brand<>s.Brand OR c.Model<>s.Model OR c.FuelType<>s.fuel_type OR c.Color<>s.Color OR c.[Type]<>s.[type];
INSERT #vCheck
SELECT 'employee SCD1 attributes differ from source', COUNT_BIG(*)
FROM dbo.EMPLOYEE e JOIN RentMaster.dbo.Employee s ON e.EmployeeNo=s.employee_id
WHERE e.Name<>s.Name OR e.Surname<>s.Surname OR e.NameAndSurname<>CONCAT(s.Name,' ',s.Surname);

-- Independent birthday thresholds, including the century encoded in PESEL.
SELECT c.*, DATEFROMPARTS(TRY_CONVERT(int,LEFT(PESEL,2)) +
       CASE mm/20 WHEN 4 THEN 1800 WHEN 0 THEN 1900 WHEN 1 THEN 2000 WHEN 2 THEN 2100 WHEN 3 THEN 2200 END,
       mm%20, TRY_CONVERT(int,SUBSTRING(PESEL,5,2))) AS Birth INTO #vClient
FROM CEO.dbo.Client c CROSS APPLY (VALUES(TRY_CONVERT(int,SUBSTRING(PESEL,3,2)))) m(mm);
CREATE UNIQUE CLUSTERED INDEX vc ON #vClient(PESEL);
INSERT #vCheck
SELECT 'client SCD1 attributes or birth date differ from source', COUNT_BIG(*) FROM dbo.CLIENT c JOIN #vClient s ON s.PESEL=c.PID
WHERE c.DateOfBirth IS DISTINCT FROM s.Birth OR c.Name<>s.FirstName OR c.Surname<>s.LastName OR c.Gender<>s.Gender
   OR c.NameAndSurname<>CONCAT(s.FirstName,' ',s.LastName);
INSERT #vCheck
SELECT 'missing current client or duplicate current/category dimension keys', COUNT_BIG(*) FROM (
    SELECT s.PESEL FROM #vClient s LEFT JOIN dbo.CLIENT c ON c.PID=s.PESEL AND c.IsCurrent=1 GROUP BY s.PESEL HAVING COUNT(c.Id_Client)<>1
    UNION ALL SELECT PID FROM dbo.CLIENT GROUP BY PID,AgeCategory HAVING COUNT(*)<>1
) bad;

-- One normalized source tuple per transaction; no filter discards open rents.
SELECT r.rent_id AS RentNo, r.car_licence_plate AS Plate, r.client_PESEL AS PID, r.employee_id AS EmployeeNo,
       CONVERT(date,r.date_issued) AS Issued, r.date_issued AS IssuedAt, DATEPART(hour,r.date_issued) AS IssueHour,
       CONVERT(date,r.date_returned_actual) AS Returned, r.mileage_before AS BeforeKm, r.mileage_after AS AfterKm,
       CASE WHEN r.date_returned_actual IS NULL THEN 0 ELSE r.mileage_after-r.mileage_before END AS Distance,
       CASE WHEN r.date_returned_actual IS NULL THEN 0 ELSE r.cost END AS RentCost,
       CASE WHEN r.date_returned_actual IS NULL THEN 0 ELSE GREATEST(1,DATEDIFF(day,r.date_issued,r.date_returned_actual)) END AS RentalDays,
       CASE WHEN r.date_returned_actual IS NULL THEN 1+DATEDIFF(day,r.date_issued,@To)
            ELSE GREATEST(1,DATEDIFF(day,r.date_issued,r.date_returned_actual)) END AS Covered,
       CASE WHEN r.date_returned_actual>r.date_returned_planned THEN 1 ELSE 0 END AS Late,
       GREATEST(0,DATEDIFF(day,r.date_returned_planned,r.date_returned_actual)) AS DelayDays,
       CASE WHEN a.RentId IS NULL THEN 0 ELSE 1 END AS Answered, ISNULL(a.CarConditionRating,0) AS Rating,
       CASE WHEN a.ExperiencedIssues='yes' THEN 1 ELSE 0 END AS Issues, ISNULL(a.LikelihoodToRentAgain,0) AS Again
INTO #vRent FROM RentMaster.dbo.Rent r LEFT JOIN Survey.dbo.Answer a ON a.RentId=r.rent_id;
CREATE UNIQUE CLUSTERED INDEX vr ON #vRent(RentNo);
CREATE INDEX vr_car ON #vRent(Plate,IssuedAt,RentNo) INCLUDE (BeforeKm);
INSERT #vCheck
SELECT 'source rent has invalid client, closed odometer or coverage',COUNT_BIG(*) FROM #vRent r
LEFT JOIN #vClient c ON c.PESEL=r.PID
WHERE c.Birth IS NULL OR DATEADD(year,18,c.Birth)>r.Issued OR (r.Returned IS NOT NULL AND r.AfterKm IS NULL)
   OR r.Issued NOT BETWEEN @From AND @To OR r.Returned>@To;
INSERT #vCheck
SELECT 'survey answers without a source rent',COUNT_BIG(*) FROM Survey.dbo.Answer a WHERE NOT EXISTS (SELECT 1 FROM #vRent r WHERE r.RentNo=a.RentId);

SELECT c.licence_plate AS Plate, c.car_year AS ProdYear, GREATEST(@From,DATEFROMPARTS(c.car_year,1,1)) AS FleetStart,
       fr.BeforeKm AS FirstRentKm, c.Mileage_current AS CurrentKm
INTO #vCar FROM RentMaster.dbo.Car c OUTER APPLY (
    SELECT TOP (1) BeforeKm FROM #vRent r WHERE r.Plate=c.licence_plate ORDER BY IssuedAt,RentNo
) fr;
CREATE UNIQUE CLUSTERED INDEX vcar ON #vCar(Plate);
SELECT s.service_id AS ServiceNo, s.car_licence_plate AS Plate, s.start_date AS Starts, s.end_date AS Ends,
       s.[type] AS ServiceType, s.cost AS ServiceCost, s.mileage AS ServiceMileage,
       GREATEST(0,s.mileage-COALESCE(LAG(s.mileage) OVER (PARTITION BY s.car_licence_plate ORDER BY s.start_date,s.service_id),
                                     c.FirstRentKm,s.mileage)) AS KmSince
INTO #vService FROM RentMaster.dbo.Service s JOIN #vCar c ON c.Plate=s.car_licence_plate;
CREATE UNIQUE CLUSTERED INDEX vs ON #vService(ServiceNo);

-- Check totals PER transaction; a positive error cannot cancel another rent's negative error.
;WITH totals AS (
    SELECT RentNo, COUNT_BIG(*) AS N, SUM(CONVERT(bigint,RentStarted)) AS Starts, SUM(KmDriven) AS Km,
           SUM(CONVERT(bigint,RentalDays)) AS Days, SUM(CONVERT(decimal(38,4),RentCost)) AS Cost
    FROM dbo.CAR_DAY WHERE RentNo IS NOT NULL GROUP BY RentNo
)
INSERT #vCheck
SELECT 'per-rent coverage, start, final cost/duration or exact distance', COUNT_BIG(*) FROM #vRent r FULL JOIN totals t ON t.RentNo=r.RentNo
WHERE r.RentNo IS NULL OR t.RentNo IS NULL OR t.N<>r.Covered OR t.Starts<>1 OR t.Km IS DISTINCT FROM r.Distance OR t.Days<>r.RentalDays OR t.Cost<>r.RentCost;
;WITH totals AS (
    SELECT ServiceNo, COUNT_BIG(*) AS N, SUM(CONVERT(bigint,ServiceStarted)) AS Starts, SUM(CONVERT(decimal(38,4),ServiceCost)) AS Cost
    FROM dbo.CAR_DAY WHERE ServiceNo IS NOT NULL GROUP BY ServiceNo
)
INSERT #vCheck
SELECT 'per-service coverage, start or cost', COUNT_BIG(*) FROM #vService s FULL JOIN totals t ON t.ServiceNo=s.ServiceNo
WHERE s.ServiceNo IS NULL OR t.ServiceNo IS NULL OR t.N<>1+DATEDIFF(day,s.Starts,s.Ends) OR t.Starts<>1 OR t.Cost<>s.ServiceCost;

-- Expand only occupied intervals, then join by equality to the independently generated fleet.
-- No 10,000-day cap. Integer half-up rounding at each boundary avoids floating-point tolerances.
SELECT r.Plate, DATEADD(day,g.value,r.Issued) AS D, r.RentNo,
       r.BeforeKm+(2*k.Km*g.value+r.Covered)/(2*CONVERT(bigint,r.Covered)) AS Mileage,
       ((200*k.Km*(g.value+1)+r.Covered)/(2*CONVERT(bigint,r.Covered)) -
        (200*k.Km*g.value+r.Covered)/(2*CONVERT(bigint,r.Covered)))*0.01 AS KmDriven
INTO #vRentDay FROM #vRent r CROSS APPLY GENERATE_SERIES(0,r.Covered-1,1) g
CROSS APPLY (VALUES(CONVERT(bigint,r.Distance))) k(Km);
CREATE UNIQUE CLUSTERED INDEX vrd ON #vRentDay(Plate,D);
SELECT s.Plate, DATEADD(day,g.value,s.Starts) AS D, s.ServiceNo
INTO #vServiceDay FROM #vService s CROSS APPLY GENERATE_SERIES(0,DATEDIFF(day,s.Starts,s.Ends),1) g;
CREATE UNIQUE CLUSTERED INDEX vsd ON #vServiceDay(Plate,D);

;WITH readings AS (
    SELECT Plate,Returned AS D,AfterKm AS Km,0 AS priority,RentNo AS seq FROM #vRent WHERE Returned IS NOT NULL
    UNION ALL SELECT Plate,Starts,ServiceMileage,1,ServiceNo FROM #vService
), latest AS (
    SELECT *,ROW_NUMBER() OVER (PARTITION BY Plate,D ORDER BY priority DESC,seq DESC) AS pick FROM readings
)
SELECT Plate,D,Km INTO #vReading FROM latest WHERE pick=1;
CREATE UNIQUE CLUSTERED INDEX vreading ON #vReading(Plate,D);
;WITH fleet AS (
    SELECT c.*, DATEADD(day,g.value,c.FleetStart) AS D FROM #vCar c CROSS APPLY GENERATE_SERIES(0,DATEDIFF(day,c.FleetStart,@To),1) g
), mileage AS (
    SELECT f.Plate,f.D,f.ProdYear,r.RentNo,s.ServiceNo,ISNULL(r.KmDriven,0) AS KmDriven,
           COALESCE(r.Mileage,LAST_VALUE(obs.Km) IGNORE NULLS OVER (PARTITION BY f.Plate ORDER BY f.D ROWS UNBOUNDED PRECEDING),
                    f.FirstRentKm,f.CurrentKm) AS Mileage
    FROM fleet f LEFT JOIN #vRentDay r ON r.Plate=f.Plate AND r.D=f.D LEFT JOIN #vServiceDay s ON s.Plate=f.Plate AND s.D=f.D
    LEFT JOIN #vReading obs ON obs.Plate=f.Plate AND obs.D=f.D
)
SELECT m.*, FIRST_VALUE(m.Mileage) OVER (PARTITION BY m.Plate,DATETRUNC(month,m.D)
        ORDER BY CASE WHEN r.Issued=m.D THEN 0 ELSE 1 END,m.D) AS MonthStartMileage
INTO #vDay FROM mileage m LEFT JOIN #vRent r ON r.RentNo=m.RentNo;
CREATE UNIQUE CLUSTERED INDEX vd ON #vDay(Plate,D);

-- Resolve the expected dimensional keys using the independently generated plate/day/event.
-- Round-trip through dimensions only for surrogate keys. Never derive the expected client,
-- employee, issue hour, age, car version, or junk combination from the fact being checked.
SELECT x.Plate,x.D,d.Id_Date,cv.Id_Car,ev.Id_Employee,cl.Id_Client,t.Id_Time AS Id_IssueTime,j.Id_Junk,
       x.RentNo,x.ServiceNo,flags.rd AS RentedDay,flags.sd AS ServiceDay,1-flags.sd AS AvailableDay,
       1-flags.sd-flags.rd AS IdleDay,x.Mileage,x.KmDriven,flags.rs AS RentStarted,
       CASE WHEN flags.rs=1 THEN r.RentCost ELSE 0 END AS RentCost, CASE WHEN flags.rs=1 THEN r.RentalDays ELSE 0 END AS RentalDays,
       CASE WHEN flags.rs=1 THEN r.DelayDays ELSE 0 END AS DelayDays,flags.ss AS ServiceStarted,
       CASE WHEN flags.ss=1 THEN s.ServiceCost ELSE 0 END AS ServiceCost, CASE WHEN flags.ss=1 THEN s.KmSince ELSE 0 END AS KmSinceLastService,
       CASE WHEN flags.rs=1 THEN r.Answered ELSE 0 END AS SurveyAnswered, CASE WHEN flags.rs=1 THEN r.Rating ELSE 0 END AS CarConditionRating,
       CASE WHEN flags.rs=1 THEN r.Issues ELSE 0 END AS IssuesReported, CASE WHEN flags.rs=1 THEN r.Again ELSE 0 END AS LikelihoodToRentAgain,
       x.MonthStartMileage, CASE WHEN flags.ss=1 THEN s.ServiceMileage ELSE 0 END AS ServiceMileage,
       CASE WHEN flags.rs=1 THEN r.Late ELSE 0 END AS LateRent,
       CASE WHEN flags.ss=1 AND s.ServiceType IN ('accident','malfunction') THEN 1 ELSE 0 END AS UnexpectedService
INTO #vExpected
FROM #vDay x LEFT JOIN #vRent r ON r.RentNo=x.RentNo LEFT JOIN #vService s ON s.ServiceNo=x.ServiceNo
LEFT JOIN #vClient birth ON birth.PESEL=r.PID
CROSS APPLY (VALUES (IIF(x.RentNo IS NULL,0,1),IIF(x.ServiceNo IS NULL,0,1),IIF(x.D=r.Issued,1,0),IIF(x.D=s.Starts,1,0))) flags(rd,sd,rs,ss)
LEFT JOIN dbo.[DATE] d ON d.[Date]=x.D
LEFT JOIN etl.CarVersion cv ON cv.LicencePlate=x.Plate AND x.D BETWEEN cv.ValidFrom AND ISNULL(cv.ValidTo,'99991231')
LEFT JOIN etl.EmployeeVersion ev ON ev.EmployeeNo=ISNULL(r.EmployeeNo,0) AND x.D BETWEEN ev.ValidFrom AND ISNULL(ev.ValidTo,'99991231')
LEFT JOIN dbo.CLIENT cl ON cl.PID=ISNULL(r.PID,'00000000000') AND cl.AgeCategory=
      CASE WHEN r.RentNo IS NULL THEN 'not rented' WHEN x.D<DATEADD(year,18,birth.Birth) THEN 'invalid'
           WHEN x.D<DATEADD(year,25,birth.Birth) THEN '18-24' WHEN x.D<DATEADD(year,35,birth.Birth) THEN '25-34'
           WHEN x.D<DATEADD(year,45,birth.Birth) THEN '35-44' WHEN x.D<DATEADD(year,55,birth.Birth) THEN '45-54'
           WHEN x.D<DATEADD(year,65,birth.Birth) THEN '55-64' ELSE '65+' END
LEFT JOIN dbo.[TIME] t ON t.[Hour] IS NOT DISTINCT FROM CASE WHEN flags.rs=1 THEN r.IssueHour END
LEFT JOIN dbo.JUNK j ON j.ServiceType=ISNULL(s.ServiceType,'none')
 AND j.ServiceKind=CASE WHEN s.ServiceType IS NULL THEN 'none' WHEN s.ServiceType='routine' THEN 'planned' ELSE 'unexpected' END
 AND j.ReturnStatus=CASE WHEN x.RentNo IS NULL THEN 'not rented' WHEN r.Returned IS NULL THEN 'open'
                         WHEN r.Late=1 THEN 'late' ELSE 'on time' END
 AND j.RentalLength=CASE WHEN x.RentNo IS NULL THEN 'not rented' WHEN r.Returned IS NULL THEN 'open'
                         WHEN r.RentalDays<=3 THEN '1 to 3 days' WHEN r.RentalDays<=7 THEN '4 to 7 days'
                         WHEN r.RentalDays<=14 THEN '8 to 14 days' ELSE 'more than 14 days' END
 AND j.MileageCategory=CASE WHEN x.Mileage<50000 THEN 'up to 50 000 km' WHEN x.Mileage<100000 THEN '50 000 to 100 000 km'
                            WHEN x.Mileage<200000 THEN '100 000 to 200 000 km' ELSE 'over 200 000 km' END
 AND j.CarAgeCategory=CASE WHEN x.D<=DATEFROMPARTS(x.ProdYear+1,1,1) THEN 'up to 1 year'
                           WHEN x.D<=DATEFROMPARTS(x.ProdYear+3,1,1) THEN '1 to 3 years'
                           WHEN x.D<=DATEFROMPARTS(x.ProdYear+5,1,1) THEN '3 to 5 years' ELSE 'over 5 years' END;
CREATE CLUSTERED INDEX vex ON #vExpected(Id_Date,Id_Car);
INSERT #vCheck
SELECT 'expected car-days with unresolved keys or competing events',COUNT_BIG(*) FROM #vExpected
WHERE Id_Date IS NULL OR Id_Car IS NULL OR Id_Employee IS NULL OR Id_Client IS NULL OR Id_IssueTime IS NULL OR Id_Junk IS NULL OR IdleDay<0;
INSERT #vCheck
SELECT 'duplicate car-days (one business plate/day across all versions)',COUNT_BIG(*) FROM (
    SELECT c.LicencePlate,d.[Date] FROM dbo.CAR_DAY f JOIN dbo.CAR c ON c.Id_Car=f.Id_Car JOIN dbo.[DATE] d ON d.Id_Date=f.Id_Date
    GROUP BY c.LicencePlate,d.[Date] HAVING COUNT_BIG(*)<>1
) bad;

-- Every fact column, including the partition date when present, must equal its source expectation.
-- Metadata supplies ONLY column names; a new field without a source expectation fails compilation.
DECLARE @diff nvarchar(max),@sql nvarchar(max);
SELECT @diff=STRING_AGG(CAST(N'f.'+QUOTENAME(name)+N' IS DISTINCT FROM x.'+
                  QUOTENAME(CASE WHEN name='Date' THEN 'D' ELSE name END) AS nvarchar(max)),N' OR ')
FROM sys.columns WHERE object_id=OBJECT_ID('dbo.CAR_DAY') AND name NOT IN ('Id_Date','Id_Car');
SET @sql=N'INSERT #vCheck SELECT ''missing, extra or incorrectly assigned CAR_DAY rows/measures'', COUNT_BIG(*)
    FROM #vExpected x FULL JOIN dbo.CAR_DAY f ON f.Id_Car=x.Id_Car AND f.Id_Date=x.Id_Date
    WHERE x.Plate IS NULL OR f.Id_Car IS NULL OR '+@diff+';';
EXEC sys.sp_executesql @sql;

-- Validate the semantic layer independently of its view definition, including months with
-- no new issuance, same-day late returns, workshop readings, projected dimension assignments,
-- and the special NULL issue hour. Reuse the fact reconciliation's expected values.
SELECT @diff=STRING_AGG(CAST(N'p.'+QUOTENAME(name)+N' IS DISTINCT FROM x.'+QUOTENAME(name) AS nvarchar(max)),N' OR ')
FROM sys.columns WHERE object_id=OBJECT_ID('dbo.FLAT_TABLE')
 AND name IN (SELECT name COLLATE DATABASE_DEFAULT FROM tempdb.sys.columns WHERE object_id=OBJECT_ID('tempdb..#vExpected'));
SET @sql=N'INSERT #vCheck SELECT ''FLAT_TABLE differs from source fact, dimensions or derived measures'', COUNT_BIG(*)
    FROM #vExpected x FULL JOIN dbo.FLAT_TABLE p ON p.Id_Date=x.Id_Date AND p.Id_Car=x.Id_Car
    LEFT JOIN dbo.CAR c ON c.Id_Car=x.Id_Car LEFT JOIN dbo.LOCATION lc ON lc.Id_Location=c.Id_Location
    LEFT JOIN dbo.EMPLOYEE e ON e.Id_Employee=x.Id_Employee LEFT JOIN dbo.LOCATION le ON le.Id_Location=e.Id_Location
    LEFT JOIN dbo.CLIENT cl ON cl.Id_Client=x.Id_Client LEFT JOIN dbo.[TIME] t ON t.Id_Time=x.Id_IssueTime
    LEFT JOIN dbo.JUNK j ON j.Id_Junk=x.Id_Junk LEFT JOIN dbo.[DATE] d ON d.Id_Date=x.Id_Date
    WHERE x.Plate IS NULL OR p.Id_Car IS NULL OR '+@diff+N'
       OR p.[Date]<>x.D OR p.LicencePlate<>x.Plate OR p.CarLocationName<>lc.LocationName OR p.CarCity<>lc.City
       OR p.CarDistrict<>lc.District OR p.CarStreet<>lc.Street OR p.CarLocationStatus<>lc.[Status]
       OR p.PriceCategory<>c.PriceCategory OR p.Brand<>c.Brand OR p.Model<>c.Model OR p.[Type]<>c.[Type]
       OR p.FuelType<>c.FuelType OR p.Color<>c.Color OR p.ProductionYear<>c.ProductionYear
       OR p.EmployeeNo<>e.EmployeeNo OR p.EmployeeNameAndSurname<>e.NameAndSurname
       OR p.EmployeeLocationName<>ISNULL(le.LocationName,''not rented'') OR p.EmployeeCity<>ISNULL(le.City,''not rented'')
       OR p.PID<>cl.PID OR p.ClientNameAndSurname<>cl.NameAndSurname OR p.Gender<>cl.Gender OR p.AgeCategory<>cl.AgeCategory
       OR p.ClientSegment<>CASE cl.AgeCategory WHEN ''not rented'' THEN ''not rented'' WHEN ''18-24'' THEN ''young driver''
                               WHEN ''65+'' THEN ''senior driver'' ELSE ''standard driver'' END
       OR p.[Hour] IS DISTINCT FROM t.[Hour] OR p.TimeOfDay<>t.TimeOfDay OR p.ServiceType<>j.ServiceType OR p.ServiceKind<>j.ServiceKind
       OR p.RentalLength<>j.RentalLength OR p.ReturnStatus<>j.ReturnStatus OR p.CarAgeCategory<>j.CarAgeCategory OR p.MileageCategory<>j.MileageCategory
       OR p.MonthStartMileageCategory<>CASE WHEN x.MonthStartMileage<50000 THEN ''up to 50 000 km'' WHEN x.MonthStartMileage<100000 THEN ''50 000 to 100 000 km''
                        WHEN x.MonthStartMileage<200000 THEN ''100 000 to 200 000 km'' ELSE ''over 200 000 km'' END
       OR p.SatisfactionLevel<>CASE WHEN x.SurveyAnswered=0 THEN ''no survey'' WHEN x.CarConditionRating>=4 THEN ''satisfied''
                                    WHEN x.CarConditionRating=3 THEN ''neutral'' ELSE ''dissatisfied'' END
       OR p.[Year]<>YEAR(x.D) OR p.MonthNo<>MONTH(x.D) OR p.[Quarter]<>DATEPART(quarter,x.D)
       OR p.[Month]<>d.[Month] OR p.DayOfWeek<>d.DayOfWeek OR p.DayOfWeekNo<>d.DayOfWeekNo OR p.WorkingDay<>d.WorkingDay
       OR p.Season<>d.Season OR p.Vacation<>d.Vacation OR p.Holiday<>d.Holiday OR p.BeforeHolidayDay<>d.BeforeHolidayDay
       OR p.PeriodType<>CASE WHEN d.Holiday<>''none'' THEN ''public holiday'' WHEN d.BeforeHolidayDay<>''none'' THEN ''before holiday''
              WHEN d.WorkingDay=''day off'' THEN ''weekend'' WHEN d.Vacation IN (''summer holiday'',''winter holiday'') THEN d.Vacation ELSE ''regular day'' END;';
EXEC sys.sp_executesql @sql;

-- Compare EVERY column by name on the same pair of keys; evaluate the analytical view
-- once, without two wide EXCEPT sorts or per-row JSON hashing. Pair count catches identical
-- duplicate rows even when no individual column differs. Use byte equality for text.
IF EXISTS (SELECT name FROM sys.columns WHERE object_id=OBJECT_ID('dbo.FlatTable') EXCEPT SELECT name FROM sys.columns WHERE object_id=OBJECT_ID('dbo.FLAT_TABLE'))
OR EXISTS (SELECT name FROM sys.columns WHERE object_id=OBJECT_ID('dbo.FLAT_TABLE') EXCEPT SELECT name FROM sys.columns WHERE object_id=OBJECT_ID('dbo.FlatTable'))
    THROW 50099, 'FlatTable and FLAT_TABLE have different column names.', 1;
SELECT @diff=STRING_AGG(CAST(CASE WHEN system_type_id IN (167,175,231,239)
    THEN N'CONVERT(varbinary(max),p.'+QUOTENAME(name)+N') IS DISTINCT FROM CONVERT(varbinary(max),v.'+QUOTENAME(name)+N')'
    ELSE N'p.'+QUOTENAME(name)+N' IS DISTINCT FROM v.'+QUOTENAME(name) END AS nvarchar(max)),N' OR ')
FROM sys.columns WHERE object_id=OBJECT_ID('dbo.FLAT_TABLE') AND name NOT IN ('Id_Car','Id_Date');
SET @sql=N'DECLARE @pairs bigint,@bad bigint;
    SELECT @pairs=COUNT_BIG(*), @bad=COUNT_BIG(CASE WHEN p.Id_Car IS NULL OR v.Id_Car IS NULL OR '+@diff+N' THEN 1 END)
    FROM dbo.FLAT_TABLE p FULL JOIN dbo.FlatTable v ON v.Id_Car=p.Id_Car AND v.Id_Date=p.Id_Date;
    INSERT #vCheck VALUES (''physical FLAT_TABLE vs FlatTable view: key or column differences'',@bad),
        (''semantic layer paired row count vs source fleet'', ABS(@pairs-(SELECT COUNT_BIG(*) FROM #vDay)));';
EXEC sys.sp_executesql @sql;

INSERT #vCheck
SELECT 'missing calendar days in complete covered calendar years',COUNT_BIG(*)
FROM GENERATE_SERIES(0,DATEDIFF(day,DATEFROMPARTS(YEAR(@From),1,1),DATEFROMPARTS(YEAR(@To),12,31)),1) g
WHERE NOT EXISTS (SELECT 1 FROM dbo.[DATE] d WHERE d.[Date]=DATEADD(day,g.value,DATEFROMPARTS(YEAR(@From),1,1)));
INSERT #vCheck
SELECT 'missing or incorrect issue hour/time-of-day tuples', COUNT_BIG(*)
FROM GENERATE_SERIES(-1,23,1) g LEFT JOIN dbo.[TIME] t ON t.[Hour] IS NOT DISTINCT FROM NULLIF(g.value,-1)
WHERE t.Id_Time IS NULL OR t.TimeOfDay<>CASE WHEN g.value=-1 THEN 'no rent' WHEN g.value<=8 THEN 'between 0 and 8'
     WHEN g.value<=12 THEN 'between 9 and 12' WHEN g.value<=15 THEN 'between 13 and 15' WHEN g.value<=20 THEN 'between 16 and 20' ELSE 'between 21 and 23' END;

-- Presence as well as status: an empty catalog scan of dropped constraints must not pass.
INSERT #vCheck
SELECT 'missing/disabled expected indexes', COUNT_BIG(*)
FROM (VALUES ('LOCATION','PK_LOCATION'),('CAR','PK_CAR'),('EMPLOYEE','PK_EMPLOYEE'),('CLIENT','PK_CLIENT'),('DATE','PK_DATE'),('TIME','PK_TIME'),('JUNK','PK_JUNK'),
    ('LOCATION','UX_LOCATION_LocationName'),('DATE','UX_DATE_Date'),('TIME','UX_TIME_Hour'),('JUNK','UX_JUNK_All'),
    ('CAR','IX_CAR_LicencePlate'),('EMPLOYEE','IX_EMPLOYEE_EmployeeNo'),('CLIENT','IX_CLIENT_PID'),('CAR','IX_CAR_Id_Location'),('EMPLOYEE','IX_EMPLOYEE_Id_Location'),
    ('CAR_DAY','CCI_CAR_DAY'),('FLAT_TABLE','CCI_FLAT_TABLE'),('CAR_DAY','IX_CAR_DAY_Id_Date'),('CAR_DAY','IX_CAR_DAY_Id_Car'),
    ('CAR_DAY','IX_CAR_DAY_Id_Employee'),('CAR_DAY','IX_CAR_DAY_Id_Client'),('CAR_DAY','IX_CAR_DAY_Id_IssueTime'),('CAR_DAY','IX_CAR_DAY_Id_Junk')) wanted(tbl,idx)
WHERE NOT EXISTS (SELECT 1 FROM sys.indexes i WHERE i.object_id=OBJECT_ID('dbo.'+QUOTENAME(wanted.tbl)) AND i.name=wanted.idx AND i.is_disabled=0 AND i.is_hypothetical=0);
INSERT #vCheck
SELECT 'missing, disabled, untrusted or misdirected expected foreign keys',COUNT_BIG(*)
FROM (VALUES ('CAR','Id_Location','LOCATION','Id_Location'),('EMPLOYEE','Id_Location','LOCATION','Id_Location'),
    ('CAR_DAY','Id_Date','DATE','Id_Date'),('CAR_DAY','Id_Car','CAR','Id_Car'),('CAR_DAY','Id_Employee','EMPLOYEE','Id_Employee'),
    ('CAR_DAY','Id_Client','CLIENT','Id_Client'),('CAR_DAY','Id_IssueTime','TIME','Id_Time'),('CAR_DAY','Id_Junk','JUNK','Id_Junk')) w(tbl,col,ref,rcol)
WHERE NOT EXISTS (SELECT 1 FROM sys.foreign_keys fk JOIN sys.foreign_key_columns fc ON fc.constraint_object_id=fk.object_id
    WHERE fk.parent_object_id=OBJECT_ID('dbo.'+QUOTENAME(w.tbl)) AND fk.referenced_object_id=OBJECT_ID('dbo.'+QUOTENAME(w.ref))
      AND COL_NAME(fc.parent_object_id,fc.parent_column_id)=w.col AND COL_NAME(fc.referenced_object_id,fc.referenced_column_id)=w.rcol
      AND fk.is_disabled=0 AND fk.is_not_trusted=0);
INSERT #vCheck
SELECT 'disabled indexes or untrusted/disabled constraints',COUNT_BIG(*) FROM (
    SELECT object_id FROM sys.indexes WHERE is_disabled=1
    UNION ALL SELECT parent_object_id FROM sys.foreign_keys WHERE is_disabled=1 OR is_not_trusted=1
    UNION ALL SELECT parent_object_id FROM sys.check_constraints WHERE is_disabled=1 OR is_not_trusted=1
) bad WHERE OBJECT_SCHEMA_NAME(object_id)='dbo';

SELECT LoadNo,Snapshot,DataFrom,DataTo,VersionsFrom FROM etl.LoadWindow ORDER BY LoadNo;
SELECT CASE WHEN Differences=0 THEN 'OK' ELSE 'FAILED' END AS Result,CheckName,Differences FROM #vCheck ORDER BY Differences DESC,CheckName;
IF EXISTS (SELECT 1 FROM #vCheck WHERE Differences<>0) THROW 50099, 'Verification failed; see FAILED source and design checks.', 1;
PRINT 'All checks passed.';
GO
