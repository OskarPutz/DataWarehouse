-- ETL step 12: (re)load the Excel sources with one snapshot of the workbooks.
-- Input: the runner's private $(WorkDir)/{clients,survey}.csv, Windows-1250 without lossy replacements.
-- Validate inside the same outer transaction as RentMaster, before publishing *any* of the three sources.
-- Counts refer to actual workbook records, including answers that do not match a rental.
:on error exit
USE CEO;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;

IF @@TRANCOUNT = 0 THROW 50010, 'Source refresh requires the workflow transaction.', 1;
IF COLLATIONPROPERTY(CONVERT(sysname, DATABASEPROPERTYEX('CEO', 'Collation')), 'CodePage') <> 1250
OR COLLATIONPROPERTY(CONVERT(sysname, DATABASEPROPERTYEX('Survey', 'Collation')), 'CodePage') <> 1250
    THROW 50010, 'Excel RAW input requires Windows-1250 source databases.', 1;

DROP TABLE IF EXISTS #RawClient, #RawAnswer, #ClientBirth;

CREATE TABLE #RawClient (FirstName VARCHAR(100) COLLATE DATABASE_DEFAULT, LastName VARCHAR(100) COLLATE DATABASE_DEFAULT,
                         PESEL VARCHAR(20) COLLATE DATABASE_DEFAULT, Age VARCHAR(10) COLLATE DATABASE_DEFAULT,
                         Gender VARCHAR(20) COLLATE DATABASE_DEFAULT, DriversLicenceNumber VARCHAR(50) COLLATE DATABASE_DEFAULT,
                         PhoneNumber VARCHAR(50) COLLATE DATABASE_DEFAULT);
CREATE TABLE #RawAnswer (RentId VARCHAR(20) COLLATE DATABASE_DEFAULT, CarConditionRating VARCHAR(10) COLLATE DATABASE_DEFAULT,
                         ExperiencedIssues VARCHAR(10) COLLATE DATABASE_DEFAULT, LikelihoodToRentAgain VARCHAR(10) COLLATE DATABASE_DEFAULT,
                         AdditionalComments VARCHAR(400) COLLATE DATABASE_DEFAULT);

BULK INSERT #RawClient FROM '$(WorkDir)/clients.csv'
WITH (FORMAT = 'CSV', FIRSTROW = 2, ROWTERMINATOR = '0x0a', CODEPAGE = 'RAW', TABLOCK);
BULK INSERT #RawAnswer FROM '$(WorkDir)/survey.csv'
WITH (FORMAT = 'CSV', FIRSTROW = 2, ROWTERMINATOR = '0x0a', CODEPAGE = 'RAW', TABLOCK);

IF (SELECT COUNT_BIG(*) FROM #RawClient) <> $(ClientRows) OR (SELECT COUNT_BIG(*) FROM #RawAnswer) <> $(SurveyRows)
    THROW 50010, 'Workbook-to-staging row count mismatch.', 1;

-- Check normalized strings before narrowing types. Also covers existing source
-- databases from older releases which did not have value CHECK constraints.
IF EXISTS (SELECT 1 FROM #RawClient WHERE NULLIF(TRIM(FirstName), '') IS NULL OR NULLIF(TRIM(LastName), '') IS NULL
    OR DATALENGTH(FirstName) > 50 OR DATALENGTH(LastName) > 50 OR DATALENGTH(DriversLicenceNumber) > 20 OR DATALENGTH(PhoneNumber) > 20
    OR NULLIF(TRIM(PESEL), '') IS NULL OR DATALENGTH(PESEL) <> 11 OR PESEL COLLATE Latin1_General_100_BIN2 LIKE '%[^0-9]%'
    OR Gender IS NULL OR Gender NOT IN ('male', 'female')
    OR (NULLIF(Age, '') IS NOT NULL AND (TRY_CONVERT(SMALLINT, Age) IS NULL OR TRY_CONVERT(SMALLINT, Age) < 0)))
    THROW 50010, 'CEO Excel: missing or invalid client fields.', 1;
IF EXISTS (SELECT PESEL FROM #RawClient GROUP BY PESEL HAVING COUNT_BIG(*) > 1)
    THROW 50010, 'CEO Excel: duplicate client key.', 1;

-- Validate the full encoded calendar date (including leap years) and all digits.
-- Checksum weights include the final check digit so that the sum must be 0 mod 10.
SELECT c.PESEL, TRY_CONVERT(DATE, CONCAT(
    (CASE m.MM / 20 WHEN 0 THEN 1900 WHEN 1 THEN 2000 WHEN 2 THEN 2100 WHEN 3 THEN 2200 WHEN 4 THEN 1800 END) + CONVERT(INT, LEFT(c.PESEL, 2)),
    RIGHT('0' + CONVERT(VARCHAR(2), m.MM % 20), 2), SUBSTRING(c.PESEL, 5, 2)), 112) AS BirthDate
INTO #ClientBirth
FROM #RawClient c
CROSS APPLY (VALUES (CONVERT(INT, SUBSTRING(c.PESEL, 3, 2)))) m(MM);
CREATE UNIQUE CLUSTERED INDEX IX_ClientBirth ON #ClientBirth(PESEL);
IF EXISTS (SELECT 1 FROM #ClientBirth WHERE BirthDate IS NULL)
OR EXISTS (SELECT 1 FROM #RawClient c
    CROSS JOIN (VALUES (1,1),(2,3),(3,7),(4,9),(5,1),(6,3),(7,7),(8,9),(9,1),(10,3),(11,1)) w(pos, weight)
    GROUP BY c.PESEL HAVING SUM((ASCII(SUBSTRING(c.PESEL, w.pos, 1)) - 48) * w.weight) % 10 <> 0)
OR EXISTS (SELECT 1 FROM #RawClient c
    WHERE Gender <> CASE WHEN CONVERT(INT, SUBSTRING(c.PESEL, 10, 1)) % 2 = 1 THEN 'male' ELSE 'female' END)
    THROW 50010, 'CEO Excel: invalid PESEL birth date, checksum, or gender.', 1;

IF EXISTS (SELECT 1 FROM #RawAnswer WHERE NULLIF(RentId, '') IS NULL OR ISNULL(TRY_CONVERT(INT, RentId), 0) <= 0
    OR ISNULL(TRY_CONVERT(TINYINT, CarConditionRating), 0) NOT BETWEEN 1 AND 5
    OR ISNULL(TRY_CONVERT(TINYINT, LikelihoodToRentAgain), 0) NOT BETWEEN 1 AND 5
    OR ExperiencedIssues IS NULL OR ExperiencedIssues NOT IN ('yes', 'no') OR DATALENGTH(AdditionalComments) > 200)
    THROW 50011, 'Survey Excel: missing or invalid survey fields.', 1;
IF EXISTS (SELECT TRY_CONVERT(INT, RentId) FROM #RawAnswer GROUP BY TRY_CONVERT(INT, RentId) HAVING COUNT_BIG(*) > 1)
    THROW 50011, 'Survey Excel: duplicate rental key.', 1;
IF EXISTS (SELECT 1 FROM #RawAnswer a WHERE NOT EXISTS (SELECT 1 FROM RentMaster.dbo.Rent r WHERE r.rent_id = CONVERT(INT, a.RentId)))
    THROW 50011, 'Survey Excel: answer refers to a rental absent from this snapshot.', 1;

IF EXISTS (SELECT 1 FROM RentMaster.dbo.Rent r LEFT JOIN #ClientBirth c ON c.PESEL = r.client_PESEL
    WHERE c.PESEL IS NULL OR DATEADD(YEAR, 18, c.BirthDate) > CONVERT(DATE, r.date_issued))
    THROW 50010, 'RentMaster: missing client or client younger than 18 at issue.', 1;

DELETE FROM dbo.Client;
INSERT dbo.Client (FirstName, LastName, PESEL, Age, Gender, DriversLicenceNumber, PhoneNumber)
SELECT FirstName, LastName, PESEL, CONVERT(SMALLINT, NULLIF(Age, '')), Gender, NULLIF(DriversLicenceNumber, ''), NULLIF(PhoneNumber, '')
FROM #RawClient;
DELETE FROM Survey.dbo.Answer;
INSERT Survey.dbo.Answer (RentId, CarConditionRating, ExperiencedIssues, LikelihoodToRentAgain, AdditionalComments)
SELECT CONVERT(INT, RentId), CONVERT(TINYINT, CarConditionRating), ExperiencedIssues, CONVERT(TINYINT, LikelihoodToRentAgain),
       NULLIF(AdditionalComments, '') FROM #RawAnswer;

IF (SELECT COUNT_BIG(*) FROM dbo.Client) <> $(ClientRows) OR (SELECT COUNT_BIG(*) FROM Survey.dbo.Answer) <> $(SurveyRows)
    THROW 50010, 'Workbook-to-source row count mismatch.', 1;

DELETE FROM dbo.SourceLoad WHERE Source IN ('CEO Excel', 'Survey Excel');
INSERT dbo.SourceLoad (Source, Snapshot) VALUES ('CEO Excel', '$(Snapshot)'), ('Survey Excel', '$(Snapshot)');
IF (SELECT COUNT(*) FROM dbo.SourceLoad WHERE Source IN ('RentMaster','CEO Excel','Survey Excel') AND Snapshot = '$(Snapshot)') <> 3
    THROW 50010, 'Source systems do not describe the same snapshot.', 1;

DROP TABLE #RawClient, #RawAnswer, #ClientBirth;
SELECT $(ClientRows) AS Clients, $(SurveyRows) AS SurveyAnswers;
GO
