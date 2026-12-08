-- ETL step 30: helper objects of the ETL process, kept in their own schema [etl] inside SigmaPolDW.
-- Nothing here changes the design of the warehouse tables (dbo.*); it only adds
--   * etl.LoadLog          - one row per ETL step and load
--   * etl.LoadWindow       - one row per load: snapshot, first and last day of the data, first day of the new dimension versions
--   * etl.CarVersion       - the days each CAR version is valid (the sources keep only the current state, so a version
--   * etl.EmployeeVersion    created by load N is valid from the first day after the data of load N-1)
-- Day ranges are expanded with SQL Server 2022 GENERATE_SERIES (compatibility level 160).
-- The staging tables etl.Stg* are created by scripts 32 and 33 on every load.
-- Idempotent: can be run repeatedly (the log and the version tables are kept).
USE SigmaPolDW;
GO

IF (SELECT compatibility_level FROM sys.databases WHERE database_id = DB_ID()) < 160
    THROW 50019, 'This ETL requires SQL Server 2022 compatibility level 160 or later.', 1;

IF SCHEMA_ID(N'etl') IS NULL
    EXEC (N'CREATE SCHEMA etl');
GO

IF OBJECT_ID(N'etl.LoadLog') IS NULL
    CREATE TABLE etl.LoadLog (
        LogId        INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_etl_LoadLog PRIMARY KEY,
        LoadNo       INT          NULL,
        Step         VARCHAR(80)  NOT NULL,
        RowsAffected INT          NULL,
        LoggedAt     DATETIME2(0) NOT NULL CONSTRAINT DF_etl_LoadLog_LoggedAt DEFAULT SYSDATETIME()
    );
GO

IF OBJECT_ID(N'etl.LoadWindow') IS NULL
    CREATE TABLE etl.LoadWindow (
        LoadNo        INT          NOT NULL CONSTRAINT PK_etl_LoadWindow PRIMARY KEY,
        Snapshot      VARCHAR(10)  NOT NULL,
        DataFrom      DATE         NOT NULL,   -- first day of the data in the sources (first day of the fleet)
        DataTo        DATE         NOT NULL,   -- last day of the data in the sources (last car day loaded)
        VersionsFrom  DATE         NOT NULL,   -- new SCD2 versions are valid from this day (previous DataTo + 1)
        LoadedAt      DATETIME2(0) NOT NULL CONSTRAINT DF_etl_LoadWindow_LoadedAt DEFAULT SYSDATETIME()
    );
GO

IF OBJECT_ID(N'etl.CarVersion') IS NULL
    CREATE TABLE etl.CarVersion (
        Id_Car       INT         NOT NULL CONSTRAINT PK_etl_CarVersion PRIMARY KEY,
        LicencePlate VARCHAR(255) NOT NULL,
        ValidFrom    DATE        NOT NULL,
        ValidTo      DATE        NULL       -- NULL = current version
    );
GO

IF OBJECT_ID(N'etl.EmployeeVersion') IS NULL
    CREATE TABLE etl.EmployeeVersion (
        Id_Employee  INT  NOT NULL CONSTRAINT PK_etl_EmployeeVersion PRIMARY KEY,
        EmployeeNo   INT  NOT NULL,
        ValidFrom    DATE NOT NULL,
        ValidTo      DATE NULL              -- NULL = current version
    );
GO

-- Older warehouses used a ten-byte plate here. Preserve every validity interval and surrogate key.
IF COL_LENGTH('etl.CarVersion', 'LicencePlate') < 255
    ALTER TABLE etl.CarVersion ALTER COLUMN LicencePlate VARCHAR(255) NOT NULL;
GO

-- A snapshot is cumulative, with inclusive business dates independent of the last recorded activity.
-- An earlier declared start extends history. A later declared start cannot erase already-known fleet days.
CREATE OR ALTER PROCEDURE etl.ResolveSnapshotWindow
    @SnapshotFrom DATE, @SnapshotTo DATE, @DataFrom DATE OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    IF @SnapshotFrom IS NULL OR @SnapshotTo IS NULL OR @SnapshotFrom > @SnapshotTo
        THROW 50020, 'Invalid snapshot manifest: data_from and as_of must form an inclusive interval.', 1;
    IF EXISTS (SELECT 1 FROM etl.LoadWindow WHERE DataTo >= @SnapshotTo)
        THROW 50021, 'Snapshot as_of must be strictly later than the previous load cutoff.', 1;
    SELECT @DataFrom = LEAST(@SnapshotFrom, MIN(DataFrom)) FROM etl.LoadWindow;

    -- Planned returns are promises, not observations; they may fall after as_of.
    IF EXISTS (SELECT 1 FROM RentMaster.dbo.Rent
               WHERE CONVERT(DATE, date_issued) NOT BETWEEN @DataFrom AND @SnapshotTo
                  OR CONVERT(DATE, date_returned_actual) NOT BETWEEN @DataFrom AND @SnapshotTo)
       OR EXISTS (SELECT 1 FROM RentMaster.dbo.Service
                  WHERE start_date NOT BETWEEN @DataFrom AND @SnapshotTo
                     OR end_date NOT BETWEEN @DataFrom AND @SnapshotTo)
        THROW 50022, 'Observed rent/service dates lie outside the snapshot interval. Check data_from and as_of.', 1;
END;
GO
