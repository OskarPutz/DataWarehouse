-- ETL step 21 (initial load, step 5): enable the constraints of the dimension tables again and validate the loaded rows.
-- WITH CHECK makes the constraints trusted (the optimizer can rely on them). Counterpart: 20_disable_dimension_constraints.sql.
USE SigmaPolDW;
GO

ALTER TABLE dbo.LOCATION WITH CHECK CHECK CONSTRAINT ALL;
ALTER TABLE dbo.CAR      WITH CHECK CHECK CONSTRAINT ALL;
ALTER TABLE dbo.EMPLOYEE WITH CHECK CHECK CONSTRAINT ALL;
ALTER TABLE dbo.CLIENT   WITH CHECK CHECK CONSTRAINT ALL;
ALTER TABLE dbo.[DATE]   WITH CHECK CHECK CONSTRAINT ALL;
ALTER TABLE dbo.[TIME]   WITH CHECK CHECK CONSTRAINT ALL;
ALTER TABLE dbo.JUNK     WITH CHECK CHECK CONSTRAINT ALL;
GO
