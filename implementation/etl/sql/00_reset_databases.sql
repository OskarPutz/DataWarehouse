-- ETL step 00: drop all databases created by the ETL so the whole process can be started from scratch.
-- Safe to run when the databases do not exist. Drops: SigmaPolDW (target), RentMaster, CEO and Survey (sources).
USE master;
GO

IF DB_ID(N'SigmaPolDW') IS NOT NULL
BEGIN
    ALTER DATABASE SigmaPolDW SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE SigmaPolDW;
END;
GO

IF DB_ID(N'RentMaster') IS NOT NULL
BEGIN
    ALTER DATABASE RentMaster SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE RentMaster;
END;
GO

IF DB_ID(N'CEO') IS NOT NULL
BEGIN
    ALTER DATABASE CEO SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE CEO;
END;
GO

IF DB_ID(N'Survey') IS NOT NULL
BEGIN
    ALTER DATABASE Survey SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE Survey;
END;
GO
