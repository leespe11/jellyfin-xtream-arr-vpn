# Allstarr with deezer-radio.patch: Instant Mix and similar songs (apps' Track radio,
# Artist radio) are Deezer's artist radio, songs you don't have by similar artists, and
# Add to playlist on a song you don't have keeps it and adds the kept copy, and each
# person's ListenBrainz plays go to the token in Jellyfin's ListenBrainz plugin. Built
# by docker compose (bootstrap.sh) from Allstarr's source at ALLSTARR_VERSION. To drop
# the patch, use the published image in docker-compose.yml instead (see README, Allstarr).
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
ARG ALLSTARR_VERSION=v2.0.5
RUN git clone --depth 1 --branch "$ALLSTARR_VERSION" https://github.com/SoPat712/allstarr.git /src
WORKDIR /src
COPY deezer-radio.patch /tmp/
# A Windows checkout may have given the patch CRLF line endings
RUN sed -i 's/\r$//' /tmp/deezer-radio.patch && git apply /tmp/deezer-radio.patch
RUN dotnet restore allstarr/allstarr.csproj \
 && dotnet publish allstarr/allstarr.csproj -c Release -o /app/publish \
 && cp .env.example /app/publish/

FROM mcr.microsoft.com/dotnet/aspnet:10.0
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /app/downloads
COPY --from=build /app/publish .
EXPOSE 8080
ENTRYPOINT ["dotnet", "allstarr.dll"]
