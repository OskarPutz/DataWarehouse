-- Widen existing warehouses in place before loading dimensions or publishing the
-- refreshed FlatTable view. The runner owns the transaction, including publication.
USE SigmaPolDW;
GO

-- Only increase the length of an existing VARCHAR; keep type, collation and
-- nullability identical. SQL Server 2022 supports this change on the indexed
-- business keys and on non-order columns of the (possibly partitioned) ordered
-- FLAT_TABLE CCI. No index, rowgroup, version history or surrogate key is dropped.
-- Staging tables are recreated by their respective loaders.
DECLARE @alter nvarchar(max);
SELECT @alter = STRING_AGG(CONVERT(nvarchar(max),
           N'ALTER TABLE ' + QUOTENAME(s.name) + N'.' + QUOTENAME(t.name)
         + N' ALTER COLUMN ' + QUOTENAME(c.name)
         + N' VARCHAR(' + CONVERT(nvarchar(5), w.width) + N') COLLATE ' + c.collation_name
         + CASE WHEN c.is_nullable = 1 THEN N' NULL;' ELSE N' NOT NULL;' END), NCHAR(10))
           WITHIN GROUP (ORDER BY t.object_id, c.column_id)
FROM (VALUES
    ('dbo', 'LOCATION', 'LocationName', 255),
    ('dbo', 'LOCATION', 'City', 255),
    ('dbo', 'LOCATION', 'District', 255),
    ('dbo', 'LOCATION', 'Street', 255),
    ('dbo', 'CAR', 'LicencePlate', 255),
    ('dbo', 'CAR', 'Brand', 255),
    ('dbo', 'CAR', 'Model', 255),
    ('dbo', 'CAR', 'Type', 255),
    ('dbo', 'CAR', 'FuelType', 255),
    ('dbo', 'CAR', 'Color', 255),
    ('dbo', 'EMPLOYEE', 'Name', 255),
    ('dbo', 'EMPLOYEE', 'Surname', 255),
    ('dbo', 'EMPLOYEE', 'NameAndSurname', 511), -- 255 + space + 255
    ('dbo', 'CLIENT', 'Name', 50),
    ('dbo', 'CLIENT', 'Surname', 50),
    ('dbo', 'CLIENT', 'NameAndSurname', 101),   -- 50 + space + 50
    ('etl', 'CarVersion', 'LicencePlate', 255),
    ('dbo', 'FLAT_TABLE', 'LicencePlate', 255),
    ('dbo', 'FLAT_TABLE', 'Brand', 255),
    ('dbo', 'FLAT_TABLE', 'Model', 255),
    ('dbo', 'FLAT_TABLE', 'Type', 255),
    ('dbo', 'FLAT_TABLE', 'FuelType', 255),
    ('dbo', 'FLAT_TABLE', 'Color', 255),
    ('dbo', 'FLAT_TABLE', 'CarLocationName', 255),
    ('dbo', 'FLAT_TABLE', 'CarCity', 255),
    ('dbo', 'FLAT_TABLE', 'CarDistrict', 255),
    ('dbo', 'FLAT_TABLE', 'CarStreet', 255),
    ('dbo', 'FLAT_TABLE', 'EmployeeNameAndSurname', 511),
    ('dbo', 'FLAT_TABLE', 'EmployeeLocationName', 255),
    ('dbo', 'FLAT_TABLE', 'EmployeeCity', 255),
    ('dbo', 'FLAT_TABLE', 'ClientNameAndSurname', 101)
) AS w(schema_name, table_name, column_name, width)
JOIN sys.schemas AS s ON s.name = w.schema_name
JOIN sys.tables AS t ON t.schema_id = s.schema_id AND t.name = w.table_name
JOIN sys.columns AS c ON c.object_id = t.object_id AND c.name = w.column_name
WHERE c.user_type_id = TYPE_ID(N'varchar') AND c.max_length BETWEEN 1 AND w.width - 1;

IF @alter IS NOT NULL EXEC sys.sp_executesql @alter;
GO
