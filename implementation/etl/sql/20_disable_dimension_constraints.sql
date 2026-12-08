-- ETL step 20 (initial load, step 1): disable the constraints of the dimension tables before they are loaded.
-- NOCHECK CONSTRAINT ALL switches off the CHECK constraints defined in the CREATE TABLE scripts (the foreign keys of the
-- dimensions - CAR / EMPLOYEE -> LOCATION - do not exist yet at this point, they are created in step 5 after the load).
-- Counterpart: 21_enable_dimension_constraints.sql.
USE SigmaPolDW;
GO

ALTER TABLE dbo.LOCATION NOCHECK CONSTRAINT ALL;
ALTER TABLE dbo.CAR      NOCHECK CONSTRAINT ALL;
ALTER TABLE dbo.EMPLOYEE NOCHECK CONSTRAINT ALL;
ALTER TABLE dbo.CLIENT   NOCHECK CONSTRAINT ALL;
ALTER TABLE dbo.[DATE]   NOCHECK CONSTRAINT ALL;
ALTER TABLE dbo.[TIME]   NOCHECK CONSTRAINT ALL;
ALTER TABLE dbo.JUNK     NOCHECK CONSTRAINT ALL;
GO
