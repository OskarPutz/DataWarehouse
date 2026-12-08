-- Compare variants/replays of the SAME sequence of snapshots after step 40 passes.
-- T2 alone has no T1 observations: historical car price/location or employee location can
-- legitimately differ. A digest identifies a difference; it does not prove which run is correct.
:on error exit
USE SigmaPolDW;
GO
SET NOCOUNT ON;

-- Canonical row payload: named JSON properties in binary-name order, explicit nulls,
-- Unicode text, exact decimals. Hash fixed-size row digests in sorted order per day,
-- then day digests in calendar order per year. Multiplicity survives every level.
-- Only the two surrogate keys are omitted; PriceCategory, CarLocationName,
-- EmployeeLocationName, survey details and all derived attributes are included.
DECLARE @projection nvarchar(max),@sql nvarchar(max);
SELECT @projection = STRING_AGG(CONVERT(nvarchar(max),CASE WHEN system_type_id IN (60,122)
           THEN N'CONVERT(decimal(19,4),v.'+QUOTENAME(name)+N')' ELSE N'v.'+QUOTENAME(name) END +
           N' AS '+QUOTENAME(name)),N',') WITHIN GROUP (ORDER BY name COLLATE Latin1_General_100_BIN2)
FROM sys.columns WHERE object_id=OBJECT_ID('dbo.FlatTable','V') AND name NOT IN ('Id_Date','Id_Car');
IF @projection IS NULL THROW 50099,'The semantic FlatTable view is missing.',1;
SET @sql=N';WITH row_hashes AS (
    SELECT v.[Date] AS D, CONVERT(char(64),HASHBYTES(''SHA2_256'',(SELECT '+@projection+N'
        FOR JSON PATH, INCLUDE_NULL_VALUES, WITHOUT_ARRAY_WRAPPER)),2) AS H FROM dbo.FlatTable v
), days AS (
    SELECT D,COUNT_BIG(*) AS N,CONVERT(char(64),HASHBYTES(''SHA2_256'',
        STRING_AGG(CONVERT(varchar(max),H),'''') WITHIN GROUP (ORDER BY H COLLATE Latin1_General_100_BIN2)),2) AS H
    FROM row_hashes GROUP BY D
)
SELECT YEAR(D) AS [Year],SUM(N) AS CarDays,CONVERT(char(64),HASHBYTES(''SHA2_256'',
    STRING_AGG(CONVERT(varchar(max),H),'''') WITHIN GROUP (ORDER BY D)),2) AS SemanticSHA256
FROM days GROUP BY YEAR(D) ORDER BY [Year];';
EXEC sys.sp_executesql @sql;

-- Also catch changes to SCD versions that happen to have no facts. Include both ends
-- of validity ranges and location business keys, never identity values or load timestamps.
;WITH versions AS (
    SELECT 'CAR' AS Kind,(SELECT c.LicencePlate,c.Brand,c.Model,c.[Type],c.FuelType,c.Color,c.ProductionYear,
        c.PriceCategory,l.LocationName,c.IsCurrent,v.ValidFrom,v.ValidTo FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) AS payload
    FROM dbo.CAR c JOIN dbo.LOCATION l ON l.Id_Location=c.Id_Location LEFT JOIN etl.CarVersion v ON v.Id_Car=c.Id_Car
    UNION ALL SELECT 'EMPLOYEE',(SELECT e.EmployeeNo,e.Name,e.Surname,e.NameAndSurname,l.LocationName,e.IsCurrent,v.ValidFrom,v.ValidTo
        FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER)
    FROM dbo.EMPLOYEE e LEFT JOIN dbo.LOCATION l ON l.Id_Location=e.Id_Location LEFT JOIN etl.EmployeeVersion v ON v.Id_Employee=e.Id_Employee
    UNION ALL SELECT 'CLIENT',(SELECT c.PID,c.Name,c.Surname,c.NameAndSurname,c.DateOfBirth,c.Gender,c.AgeCategory,c.IsCurrent
        FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) FROM dbo.CLIENT c
    UNION ALL SELECT 'LOCATION',(SELECT l.LocationName,l.City,l.District,l.Street,l.[Status]
        FOR JSON PATH,INCLUDE_NULL_VALUES,WITHOUT_ARRAY_WRAPPER) FROM dbo.LOCATION l
), hashes AS (
    SELECT Kind,CONVERT(char(64),HASHBYTES('SHA2_256',payload),2) AS H FROM versions
)
SELECT Kind,COUNT_BIG(*) AS Versions,CONVERT(char(64),HASHBYTES('SHA2_256',
    STRING_AGG(CONVERT(varchar(max),H),'') WITHIN GROUP (ORDER BY H COLLATE Latin1_General_100_BIN2)),2) AS HistorySHA256
FROM hashes GROUP BY Kind ORDER BY Kind;
GO
