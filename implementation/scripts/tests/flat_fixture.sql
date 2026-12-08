-- Used only in the disposable database created by test_flat_schema.py.
INSERT dbo.LOCATION VALUES ('point', 'city', 'district', 'street', 'open');
INSERT dbo.CAR VALUES (1, 'same-plate', 'brand', 'model', 'van', 'diesel', 'black', 2020, 'standard', 0),
                      (1, 'same-plate', 'brand', 'model', 'van', 'diesel', 'black', 2020, 'luxury',   1);
INSERT dbo.EMPLOYEE VALUES (1, 21, 'A', 'B', 'A B', 1);
INSERT dbo.CLIENT VALUES ('99010112345', 'C', 'D', 'C D', 'male', '19990101', '25-34', 1);
INSERT dbo.[TIME] VALUES (12, 'between 9 and 12');
INSERT dbo.JUNK VALUES ('late', '1 to 3 days', 'none', 'none', 'up to 50 000 km', 'over 5 years'),
                       ('not rented', 'not rented', 'routine', 'planned', 'up to 50 000 km', 'over 5 years');
INSERT dbo.[DATE] ([Date], [Year], [Quarter], [Month], MonthNo, DayOfWeek, DayOfWeekNo,
                   WorkingDay, Season, Vacation, Holiday, BeforeHolidayDay)
SELECT d, YEAR(d), 1, DATENAME(month, d), MONTH(d), 'Monday', 1,
       'working day', 'winter', 'non-holiday', 'none', 'none'
FROM (VALUES (CAST('20250101' AS date)), ('20250102'), ('20250103'), ('20250109'),
             ('20250203'), ('20250209'), ('20260103')) AS days(d);

-- A service before the first rental, a second rental, a late continuation day,
-- a month with no issue, and the same month number in the next year.
INSERT dbo.CAR_DAY (Id_Date, /*partition-column*/ Id_Car, Id_Employee, Id_Client, Id_IssueTime, Id_Junk,
    RentNo, ServiceNo, RentedDay, ServiceDay, AvailableDay, IdleDay, Mileage, KmDriven,
    RentStarted, RentCost, RentalDays, DelayDays, ServiceStarted, ServiceCost,
    KmSinceLastService, SurveyAnswered, CarConditionRating, IssuesReported, LikelihoodToRentAgain)
SELECT d.Id_Date, /*partition-value*/ x.car, 1, 1, 1, IIF(rent IS NULL, 2, 1), rent, service,
       IIF(rent IS NULL,0,1), svc, 1-svc, IIF(rent IS NULL,1-svc,0), mileage, 0,
       started, 0, 0, 0, svc, 0, 0, 0, 0, 0, 0
FROM (VALUES
    ('20250101', 1, NULL, 1,    1, 0,  49999),
    ('20250102', 2, 11,   NULL, 0, 1,  50000),
    ('20250103', 2, 11,   NULL, 0, 0,  60000),
    ('20250109', 2, 12,   NULL, 0, 1,  70000),
    ('20250203', 2, NULL, NULL, 0, 0,  90000),
    ('20250209', 2, NULL, NULL, 0, 0, 100000),
    ('20260103', 2, 13,   NULL, 0, 1, 200000)
) AS x(day, car, rent, service, svc, started, mileage)
JOIN dbo.[DATE] AS d ON d.[Date] = x.day;
