# Chiseled: no shell, package manager or curl, so far fewer packages to carry CVEs. The -extra
# variant keeps tzdata, which recurring expenses and stats need for IANA time zones, and ICU.
# It already runs as the non-root app user.
FROM mcr.microsoft.com/dotnet/aspnet:10.0-noble-chiseled-extra AS base
USER $APP_UID
WORKDIR /app
EXPOSE 8080
EXPOSE 8081

FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
ARG BUILD_CONFIGURATION=Release
WORKDIR /src
COPY ["Splitty.sln", "."]
COPY ["Splitty.API/Splitty.API.csproj", "Splitty.API/"]
COPY ["Splitty.Domain/Splitty.Domain.csproj", "Splitty.Domain/"]
COPY ["Splitty.Infrastructure/Splitty.Infrastructure.csproj", "Splitty.Infrastructure/"]
COPY ["Splitty.Repository/Splitty.Repository.csproj", "Splitty.Repository/"]
COPY ["Splitty.Service/Splitty.Service.csproj", "Splitty.Service/"]
COPY ["Splitty.DTO/Splitty.DTO.csproj", "Splitty.DTO/"]
COPY ["Splitty.Background/Splitty.Background.csproj", "Splitty.Background/"]
COPY ["Splitty.Seeder/Splitty.Seeder.csproj", "Splitty.Seeder/"]
RUN dotnet restore "Splitty.API/Splitty.API.csproj"
COPY . .
WORKDIR "/src/Splitty.API"
# Publish compiles the project itself; a separate build step compiled it twice.
RUN dotnet publish "Splitty.API.csproj" -c $BUILD_CONFIGURATION -o /app/publish --no-restore /p:UseAppHost=false

FROM base AS final
WORKDIR /app
COPY --from=build /app/publish .
# Liveness only: a database outage should not restart a container that cannot fix it.
# The start period covers migrations, which run before Kestrel listens. Exec form, as there
# is no shell; the app probes itself (see the top of Program.cs).
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
    CMD ["dotnet", "Splitty.API.dll", "healthcheck"]
ENTRYPOINT ["dotnet", "Splitty.API.dll"]
