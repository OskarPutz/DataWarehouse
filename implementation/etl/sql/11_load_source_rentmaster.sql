-- ETL step 11: load one snapshot of the generated data (generator/output/<Snapshot>/*.bulk) into the RentMaster source.
-- A snapshot is the complete state of the rental system at one moment (T2 = T1 + new and changed rows), so the tables are
-- emptied and refilled, the same way as generator/load.sql does it. The ids are kept (KEEPIDENTITY), so the warehouse can
-- recognise rents and services it has already loaded.
--
-- sqlcmd variable:  Snapshot   T1, T2, ...   (folder /generator/output/<Snapshot>/, mounted by docker-compose.yml)
-- *Rows variables are original file record counts from source_files.prepare_snapshot.
:on error exit
USE RentMaster;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

-- Script 12 and the remaining load share this transaction and SQLCMD session.
IF @@TRANCOUNT = 0 THROW 50010, 'Source refresh requires the workflow transaction.', 1;
IF COLLATIONPROPERTY(CONVERT(sysname, DATABASEPROPERTYEX(DB_NAME(), 'Collation')), 'CodePage') <> 1250
    THROW 50010, 'RentMaster RAW bulk input requires a Windows-1250 source database.', 1;

DELETE FROM dbo.Rent;
DELETE FROM dbo.Service;
DELETE FROM dbo.Car;
DELETE FROM dbo.Employee;
DELETE FROM dbo.Location;

BULK INSERT dbo.Location FROM '/generator/output/$(Snapshot)/location.bulk'
WITH (FIELDTERMINATOR = '|', ROWTERMINATOR = '0x0a', CODEPAGE = 'RAW', KEEPIDENTITY, CHECK_CONSTRAINTS, TABLOCK);
BULK INSERT dbo.Employee FROM '/generator/output/$(Snapshot)/employee.bulk'
WITH (FIELDTERMINATOR = '|', ROWTERMINATOR = '0x0a', CODEPAGE = 'RAW', KEEPIDENTITY, CHECK_CONSTRAINTS, TABLOCK);
BULK INSERT dbo.Car FROM '/generator/output/$(Snapshot)/car.bulk'
WITH (FIELDTERMINATOR = '|', ROWTERMINATOR = '0x0a', CODEPAGE = 'RAW', KEEPIDENTITY, CHECK_CONSTRAINTS, TABLOCK);
BULK INSERT dbo.Service FROM '/generator/output/$(Snapshot)/service.bulk'
WITH (FIELDTERMINATOR = '|', ROWTERMINATOR = '0x0a', CODEPAGE = 'RAW', KEEPIDENTITY, CHECK_CONSTRAINTS, TABLOCK);
BULK INSERT dbo.Rent FROM '/generator/output/$(Snapshot)/rent.bulk'
WITH (FIELDTERMINATOR = '|', ROWTERMINATOR = '0x0a', CODEPAGE = 'RAW', KEEPIDENTITY, CHECK_CONSTRAINTS, TABLOCK);

-- A BULK INSERT may succeed while skipping malformed rows below MAXERRORS.
-- Reconcile against independently counted files, not SQL's accepted row count.
IF (SELECT COUNT_BIG(*) FROM dbo.Location) <> $(LocationRows)
    THROW 50010, 'location.bulk row count mismatch.', 1;
IF (SELECT COUNT_BIG(*) FROM dbo.Employee) <> $(EmployeeRows)
    THROW 50010, 'employee.bulk row count mismatch.', 1;
IF (SELECT COUNT_BIG(*) FROM dbo.Car) <> $(CarRows)
    THROW 50010, 'car.bulk row count mismatch.', 1;
IF (SELECT COUNT_BIG(*) FROM dbo.Service) <> $(ServiceRows)
    THROW 50010, 'service.bulk row count mismatch.', 1;
IF (SELECT COUNT_BIG(*) FROM dbo.Rent) <> $(RentRows)
    THROW 50010, 'rent.bulk row count mismatch.', 1;

DELETE FROM CEO.dbo.SourceLoad WHERE Source = 'RentMaster';
INSERT CEO.dbo.SourceLoad (Source, Snapshot) VALUES ('RentMaster', '$(Snapshot)');

SELECT $(LocationRows) AS Locations, $(EmployeeRows) AS Employees, $(CarRows) AS Cars,
       $(ServiceRows) AS Services, $(RentRows) AS Rents;
GO
