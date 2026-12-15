# Explo with explo.patch: replacing last week's playlist only looks among that Jellyfin
# user's own playlists (otherwise one person's Explo can delete another's Discover
# Weekly, as they all have the same name), MAX_TRACKS keeps the first N songs, and a
# song already in Jellyfin is only looked for among the Music library's songs, with an
# empty artist or album no longer counting as a match (a TV episode with the song's
# title was put in the playlist in place of the song).
# Built by docker compose (bootstrap.sh) from Explo's source at EXPLO_VERSION; only the
# explo program is rebuilt, the rest is the published image of that version.
ARG EXPLO_VERSION=v1.2.0

FROM alpine/git AS source
ARG EXPLO_VERSION
RUN git clone --depth 1 --branch "$EXPLO_VERSION" https://github.com/LumePart/Explo.git /src
WORKDIR /src
COPY explo.patch /tmp/
# A Windows checkout may have given the patch CRLF line endings
RUN sed -i 's/\r$//' /tmp/explo.patch && git apply /tmp/explo.patch

FROM node:20-alpine AS ui
COPY --from=source /src/src/web/frontend /app/src/web/frontend
WORKDIR /app/src/web/frontend
RUN npm ci && npm run build

FROM golang:1.25-alpine AS build
ARG EXPLO_VERSION
COPY --from=source /src /app
COPY --from=ui /app/src/web/dist /app/src/web/dist
WORKDIR /app
RUN go build -ldflags "-X explo/src/config.Version=${EXPLO_VERSION}-patched" -o explo ./src/main/

FROM ghcr.io/lumepart/explo:${EXPLO_VERSION}
COPY --from=build /app/explo /opt/explo/explo
