-- ETL step 10: the two Excel sources, each represented as a database (SQL Server on Linux cannot read .xlsx files,
-- so run_etl.py converts the sheets to CSV and script 12 loads them):
--   CEO.dbo.Client      : Sheet 1 of the CEO Excel (clients.xlsx), one row per client
--   Survey.dbo.Answer   : the Survey Excel (survey.xlsx), one row per answered post-rental survey
--   CEO.dbo.SourceLoad  : register of the snapshots loaded into the sources (used by run_etl.py)
-- The tables always hold the *current* content of the workbooks; script 12 reloads them for every snapshot (T1, T2, ...).
-- (RentMaster, the rental system, is created by schemas/rentmaster.sql.)
IF DB_ID(N'CEO') IS NULL
    CREATE DATABASE CEO COLLATE Polish_CI_AS;
GO

IF DB_ID(N'Survey') IS NULL
    CREATE DATABASE Survey COLLATE Polish_CI_AS;
GO

USE CEO;
GO

IF OBJECT_ID('dbo.Client', 'U') IS NULL
CREATE TABLE dbo.Client (
    FirstName            VARCHAR(50)  NOT NULL,   -- column A
    LastName             VARCHAR(50)  NOT NULL,   -- column B
    PESEL                CHAR(11)     NOT NULL CONSTRAINT PK_CEO_Client PRIMARY KEY,   -- column C
    Age                  SMALLINT     NULL,       -- column D (age on the day the sheet was saved)
    Gender               VARCHAR(10)  NOT NULL,   -- column E
    DriversLicenceNumber VARCHAR(20)  NULL,       -- column F (not loaded into the warehouse)
    PhoneNumber          VARCHAR(20)  NULL,       -- column G (not loaded into the warehouse)
    CONSTRAINT CK_CEO_Client_values CHECK (Age >= 0 AND Gender IN ('male', 'female')
        AND PESEL COLLATE Latin1_General_100_BIN2 NOT LIKE '%[^0-9]%' AND LEN(PESEL) = 11)
);
GO

IF OBJECT_ID('dbo.SourceLoad', 'U') IS NULL
CREATE TABLE dbo.SourceLoad (
    Source   VARCHAR(30)  NOT NULL,
    Snapshot VARCHAR(10)  NOT NULL,
    LoadedAt DATETIME2(0) NOT NULL CONSTRAINT DF_CEO_SourceLoad_LoadedAt DEFAULT SYSDATETIME(),
    CONSTRAINT PK_CEO_SourceLoad PRIMARY KEY (Source)
);
GO

USE Survey;
GO

IF OBJECT_ID('dbo.Answer', 'U') IS NULL
CREATE TABLE dbo.Answer (
    RentId                INT          NOT NULL CONSTRAINT PK_Survey_Answer PRIMARY KEY,   -- column A rent_id
    CarConditionRating    TINYINT      NOT NULL,   -- column B (1-5)
    ExperiencedIssues     VARCHAR(3)   NOT NULL,   -- column C (yes / no)
    LikelihoodToRentAgain TINYINT      NOT NULL,   -- column D (1-5)
    AdditionalComments    VARCHAR(200) NULL,       -- column E (free text, not loaded into the warehouse)
    CONSTRAINT CK_Survey_Answer_values CHECK (RentId > 0 AND CarConditionRating BETWEEN 1 AND 5
        AND LikelihoodToRentAgain BETWEEN 1 AND 5 AND ExperiencedIssues IN ('yes', 'no'))
);
GO
