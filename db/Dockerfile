FROM mcr.microsoft.com/mssql/server:2022-latest

ENV ACCEPT_EULA=Y

COPY schemas/rentmaster.sql /rentmaster.sql

EXPOSE 1433

CMD export SQLCMDPASSWORD="${MSSQL_SA_PASSWORD:?}"; /opt/mssql/bin/sqlservr & \
    until /opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -C -Q "SELECT 1" > /dev/null 2>&1; do sleep 2; done; \
    /opt/mssql-tools18/bin/sqlcmd -S localhost -U sa -C -i /rentmaster.sql; \
    wait
