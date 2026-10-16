# ============================================================================
# Forge Control Plane — Multi-stage .NET 10 Dockerfile
# ============================================================================

# Stage 1: Build
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src

# Override on networks that block nuget.org, e.g. --build-arg NUGET_SOURCE=<URL of your package feed's NuGet v3 index>
ARG NUGET_SOURCE=https://api.nuget.org/v3/index.json

# Copy project files first for layer caching
COPY Directory.Build.props Directory.Packages.props ./
COPY src/Forge.ControlPlane/Forge.ControlPlane.csproj src/Forge.ControlPlane/
RUN dotnet restore src/Forge.ControlPlane/Forge.ControlPlane.csproj --source "${NUGET_SOURCE}"

# Copy full source and publish
COPY . .
WORKDIR /src/src/Forge.ControlPlane
RUN dotnet publish -c Release -o /app/publish --no-restore

# Stage 2: Runtime
FROM mcr.microsoft.com/dotnet/aspnet:10.0 AS runtime
WORKDIR /app

COPY --from=build /app/publish .

# Run as the image's built-in non-root "app" user. The numeric UID lets Kubernetes runAsNonRoot verify it.
USER $APP_UID

# Expose port (.NET 8+ base images already set ASPNETCORE_HTTP_PORTS=8080)
EXPOSE 8080

# No image HEALTHCHECK: orchestrators own probing (Container Apps probes /health per control-plane.bicep).

ENTRYPOINT ["dotnet", "Forge.ControlPlane.dll"]
