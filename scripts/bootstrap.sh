#!/usr/bin/env bash
# Sets up this machine's apps from .env (scripts/generate-env.sh) and templates/, and
# links them together:
#   Dispatcharr    admin login, and the user the Xtream Library plugin signs in with
#   Jellyfin       admin, settings, Live TV, plugins and their settings, libraries
#   qBittorrent    settings, categories, web login
#   Sonarr/Radarr  login, root folder, qBittorrent, Jellyfin updates, x265 custom format,
#                  size limits, quality profiles, naming and media management
#   Lidarr         login, music root folder, qBittorrent, naming and media management
#   Prowlarr       login, Sonarr, Radarr and Lidarr
#   ListenBrainz   the admin's plays to the ListenBrainz account; Explo's settings
#   Allstarr       its Jellyfin link and who may open its settings page
#   Bazarr         settings, Sonarr/Radarr/Jellyfin links, English profile
#   Seerr          admin (your Jellyfin admin), libraries, Radarr/Sonarr, 6 am full scan
#   Without music (COMPOSE_PROFILES in .env), Lidarr, ListenBrainz, Explo, Allstarr,
#   the Music library and their folders are skipped.
#   cron           the nightly job, artwork shrinking, after-boot and the two watchdogs
# Safe to run again: settings files are only created when missing (an app's own file is
# never overwritten), API steps skip what's already there, and existing logins are left
# alone. An app's preferences (Sonarr/Radarr/Lidarr quality profiles, custom formats,
# size limits, naming and media management, Lidarr's delay profiles, Bazarr's language
# profile, Seerr's libraries and scan times) are applied when the app is first set up
# and left as they are after that, so what you change in the app stays. (Until they're
# applied without a problem, config/<app>/.settings-pending marks them as still to do.) --reapply applies them again from .env and templates/, e.g. after changing
# QUALITIES or MUSIC_QUALITIES in .env. Links between apps (keys, URLs) always follow.
# Your accounts stay manual: the Prowlarr indexer, Dispatcharr's IPTV provider.
# Usage (as root, from the stack folder): scripts/bootstrap.sh [--reapply]
set -uo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh
REAPPLY=false
case ${1:-} in
  --reapply) REAPPLY=true ;;
  "") ;;
  *) echo "usage: scripts/bootstrap.sh [--reapply]"; exit 1 ;;
esac
T=templates
PROBLEMS=()
step()    { echo; echo "--- $* ---"; }
problem() { echo "PROBLEM: $*"; PROBLEMS+=("$*"); }
say()     { echo "  $*"; }
# An app's preferences are applied (APPLY=true) with --reapply or while
# config/<app>/.settings-pending exists: made when the app is first set up, removed once
# its step finished without a new problem.
PROBLEMS_BEFORE=-1
pending()     { touch "config/$1/.settings-pending"; }
settings_for() {  # app: sets APPLY and remembers the problem count
  APPLY=$REAPPLY; [ -e "config/$1/.settings-pending" ] && APPLY=true
  PROBLEMS_BEFORE=${#PROBLEMS[@]}
}
settings_done() {  # app: the step is over; its preferences are done if nothing went wrong
  [ ${#PROBLEMS[@]} -eq "$PROBLEMS_BEFORE" ] && rm -f "config/$1/.settings-pending"
  PROBLEMS_BEFORE=-1
}

# ---------------------------------------------------------------------------------
step "Checks"
# Packages the scripts use, installed when their command is missing.
need=()
have() { command -v "$1" >/dev/null; }
have docker      || need+=(docker.io)
docker compose version >/dev/null 2>&1 || need+=(docker-compose-v2)
have jq          || need+=(jq)
have curl        || need+=(curl)
have python3     || need+=(python3)
have magick || have convert || need+=(imagemagick)
have smartctl    || need+=(smartmontools)
have crontab     || need+=(cron)
have logrotate   || need+=(logrotate)
have flock       || need+=(util-linux)
[ -f /usr/share/zoneinfo/zone.tab ] || need+=(tzdata)
if [ ${#need[@]} -gt 0 ]; then
  have apt-get || { echo "install these first: ${need[*]}"; exit 1; }
  say "installing ${need[*]}"
  DEBIAN_FRONTEND=noninteractive apt-get -qq update
  # Ubuntu calls Compose v2 docker-compose-v2, Debian docker-compose.
  apt-cache show docker-compose-v2 >/dev/null 2>&1 || need=("${need[@]/#docker-compose-v2/docker-compose}")
  DEBIAN_FRONTEND=noninteractive apt-get -y -qq install "${need[@]}" >/dev/null \
    || { echo "could not install: ${need[*]}"; exit 1; }
  systemctl enable --now docker cron >/dev/null 2>&1
fi
for cmd in docker jq curl python3 md5sum; do
  have "$cmd" || { echo "$cmd is not installed (see README, Requirements)"; exit 1; }
done
missing=()
for v in PUID PGID DATA_ROOT MOVIES_DIR SERIES_DIR MUSIC_DIR TORRENTS_DIR MUSIC_IMPORT_DIR PLAYLISTS_DIR \
         ADMIN_USER ADMIN_PASSWORD \
         JELLYFIN_ADMIN_USER JELLYFIN_ADMIN_PASSWORD DISPATCHARR_ADMIN_USER DISPATCHARR_ADMIN_PASSWORD \
         QBIT_USERNAME QBIT_PASSWORD SONARR_API_KEY RADARR_API_KEY LIDARR_API_KEY PROWLARR_API_KEY BAZARR_API_KEY \
         SEERR_API_KEY QBIT_API_KEY DISPATCHARR_XC_USER DISPATCHARR_XC_PASSWORD QUALITY_PROFILE QUALITIES X265_SCORE; do
  [ -n "$(env_val "$v")" ] || missing+=("$v")
done
[ ${#missing[@]} -eq 0 ] || { echo "empty in .env: ${missing[*]} (fill them in; generate-env.sh fills in logins, keys and folders)"; exit 1; }

# Music on or off: COMPOSE_PROFILES in .env.
if music_on; then MUSIC=true; else MUSIC=false; say "music is off (COMPOSE_PROFILES in .env): its apps and steps are skipped"; fi

ADMIN_USER=$(env_val ADMIN_USER); ADMIN_PASSWORD=$(env_val ADMIN_PASSWORD)
D_USER=$(env_val DISPATCHARR_ADMIN_USER); D_PASS=$(env_val DISPATCHARR_ADMIN_PASSWORD)
PUID=$(env_val PUID); PGID=$(env_val PGID)
media_dirs
for d in "$MOVIES_DIR" "$SERIES_DIR" "$MUSIC_DIR" "$TORRENTS_DIR" "$MUSIC_IMPORT_DIR" "$PLAYLISTS_DIR"; do
  case $d in "$DATA_ROOT"/?*) ;; *)
    echo "$d isn't inside DATA_ROOT ($DATA_ROOT): the movies, series, music and downloads folders"
    echo "must be subfolders of it. Fix them in .env, or delete those lines and run scripts/generate-env.sh."
    exit 1 ;;
  esac
done
JELLYFIN_BULK=$(jellyfin_bulk_dir)
SERVER_NAME=$(env_val SERVER_NAME); SERVER_NAME=${SERVER_NAME:-jellyfin}
# Country for metadata and Seerr's streaming providers: TZ's, from the tz database.
REGION=$(awk -v tz="$(env_val TZ)" '$1 !~ /^#/ && $3 == tz {print $1; exit}' /usr/share/zoneinfo/zone.tab 2>/dev/null)
REGION=${REGION:-US}
# Hardware transcoding, best first: NVIDIA (NVENC, only when its driver and the NVIDIA
# Container Toolkit already work), Intel (QSV), AMD (VA-API); none otherwise.
HWACCEL=none RENDER_NODE=/dev/dri/renderD128 QSV_DEVICE= intel= amd= nodes=0
for v in /sys/class/drm/renderD*/device/vendor; do
  [ -r "$v" ] || continue
  node=${v%/device/vendor}; node=/dev/dri/${node##*/}; nodes=$((nodes + 1))
  case $(cat "$v") in
    0x8086) intel=${intel:-$node} ;;
    0x1002) amd=${amd:-$node} ;;
  esac
done
if command -v nvidia-smi >/dev/null && nvidia-smi -L >/dev/null 2>&1 \
   && docker info --format '{{json .Runtimes}}' 2>/dev/null | grep -q '"nvidia"'; then
  HWACCEL=nvenc
elif [ -n "$intel" ]; then
  HWACCEL=qsv RENDER_NODE=$intel
  [ $nodes -eq 1 ] || QSV_DEVICE=$intel   # with several GPUs, point QSV at the Intel one
elif [ -n "$amd" ]; then
  HWACCEL=vaapi RENDER_NODE=$amd
fi
# Quality profiles, each "name|qualities|x265 score"; the first is Seerr's default, and an
# empty QUALITY_PROFILE_4K means no 4K profile.
QUALITY_PROFILE=$(env_val QUALITY_PROFILE)
QUALITY_PROFILE_4K=$(env_val QUALITY_PROFILE_4K)
PROFILES=("$QUALITY_PROFILE|$(env_val QUALITIES)|$(env_val X265_SCORE)")
[ -z "$QUALITY_PROFILE_4K" ] || [ "$QUALITY_PROFILE_4K" = "$QUALITY_PROFILE" ] \
  || PROFILES+=("$QUALITY_PROFILE_4K|$(env_val QUALITIES_4K)|$(env_val X265_SCORE_4K)")
for p in "${PROFILES[@]}"; do
  [[ ${p##*|} =~ ^-?[0-9]+$ ]] || { echo "X265_SCORE and X265_SCORE_4K in .env must be whole numbers"; exit 1; }
done
say "ok"

# ---------------------------------------------------------------------------------
step "Folders"
# The media and download folders (and qBittorrent's incomplete folder). Only these
# folders are chowned, never what's already in them.
# Jellyfin mounts the two music folders either way, so they're made (empty) without
# music too; otherwise Docker would make them, owned by root.
dirs=("$MOVIES_DIR" "$SERIES_DIR" "$TORRENTS_DIR" "$TORRENTS_DIR/incomplete" "$MUSIC_DIR" "$MUSIC_IMPORT_DIR")
$MUSIC && dirs+=("$TORRENTS_DIR/lidarr-youtube" "$TORRENTS_DIR/slskd" "$TORRENTS_DIR/slskd/.incomplete" \
  "$MUSIC_IMPORT_DIR/Discover Weekly" "$MUSIC_IMPORT_DIR/Allstarr" "$PLAYLISTS_DIR")
mkdir -p "${dirs[@]}" && chown "$PUID:$PGID" "${dirs[@]}"
say "movies $MOVIES_DIR, series $SERIES_DIR, downloads $TORRENTS_DIR (as $MOVIES_PATH, $SERIES_PATH, $TORRENTS_PATH in the apps)"
! $MUSIC || say "music $MUSIC_DIR (as $MUSIC_PATH), songs saved one by one $MUSIC_IMPORT_DIR, playlist CSV drop folder $PLAYLISTS_DIR"
mkdir -p config/{sonarr,radarr,prowlarr,bazarr/config,qbittorrent/qBittorrent,seerr,dispatcharr} \
         config/jellyfin-cache config/jellyfin/{config,plugins/configurations} \
         "$JELLYFIN_BULK"/{metadata,xtream-library/Movies,xtream-library/Series}
say "ok"

# ---------------------------------------------------------------------------------
step "Settings files (created only when missing)"
KEPT=0
seed() {  # template destination format [owner]
  if [ -e "$2" ]; then KEPT=$((KEPT + 1)); return 0; fi
  if render "$1" "$3" > "$2.new"; then
    mv "$2.new" "$2"; say "created $2"
    [ -z "${4:-}" ] || chown "$4" "$2"
  else
    rm -f "$2.new"; problem "could not create $2"
  fi
}
seed $T/sonarr/config.xml   config/sonarr/config.xml   xml "$PUID:$PGID"
seed $T/radarr/config.xml   config/radarr/config.xml   xml "$PUID:$PGID"
if $MUSIC; then
mkdir -p config/{lidarr,metube,playlist-import}
seed $T/lidarr/config.xml   config/lidarr/config.xml   xml "$PUID:$PGID"
chown "$PUID:$PGID" config/metube config/playlist-import
mkdir -p config/explo/config config/allstarr/{cache,downloads/kept,valkey}
chown "$PUID:$PGID" config/allstarr/cache config/allstarr/downloads config/allstarr/downloads/kept
# Explo's and Allstarr's settings are mounted files; if the stack started before such a
# file existed, Docker made a folder in its place. Set that aside (with whatever the
# app's web page saved in it) and remove the container, so it starts on the real file.
for app in explo allstarr; do
  if [ -d "config/$app/.env" ]; then
    docker compose rm -sf "$app" >/dev/null 2>&1 || true
    mv "config/$app/.env" "config/$app/folder-made-by-docker.$(date +%Y%m%d%H%M%S)" \
      && say "config/$app/.env was a folder Docker made; set it aside"
  fi
done
seed $T/explo/explo.env       config/explo/.env          raw "$PUID:$PGID"
seed $T/allstarr/allstarr.env config/allstarr/.env       raw "$PUID:$PGID"
# slskd (Soulseek): its settings with a key of its own for Lidarr, made once
mkdir -p config/slskd && chown "$PUID:$PGID" config/slskd
[ -e config/slskd/slskd.yml ] || SLSKD_API_KEY=$(random_string 40)
seed $T/slskd/slskd.yml       config/slskd/slskd.yml     yaml "$PUID:$PGID"
SLSKD_API_KEY=$(sed -n "s/^ *key: '\(.*\)'$/\1/p" config/slskd/slskd.yml | head -1)
fi
SOULSEEK_USER=$(env_val SOULSEEK_USER)
seed $T/prowlarr/config.xml config/prowlarr/config.xml xml "$PUID:$PGID"

QCONF=config/qbittorrent/qBittorrent/qBittorrent.conf
if [ ! -e "$QCONF" ]; then
  # qBittorrent keeps only a salted PBKDF2-SHA512 hash of its web password.
  QBIT_PASSWORD_PBKDF2=$(python3 - "$(env_val QBIT_PASSWORD)" <<'EOF'
import base64, hashlib, os, sys
salt = os.urandom(16)
key = hashlib.pbkdf2_hmac('sha512', sys.argv[1].encode(), salt, 100000)
print('@ByteArray(%s:%s)' % (base64.b64encode(salt).decode(), base64.b64encode(key).decode()))
EOF
)
fi
seed $T/qbittorrent/qBittorrent.conf "$QCONF" raw "$PUID:$PGID"
seed $T/qbittorrent/categories.json config/qbittorrent/qBittorrent/categories.json raw "$PUID:$PGID"

seed $T/seerr/settings.json config/seerr/settings.json json
chown -R 1000:1000 config/seerr        # the Seerr image runs as its "node" user (uid 1000)

for f in $T/jellyfin/config/*.xml; do
  seed "$f" "config/jellyfin/config/${f##*/}" xml
done
for f in $T/jellyfin/plugins/*.xml; do
  seed "$f" "config/jellyfin/plugins/configurations/${f##*/}" xml
done
[ $KEPT -eq 0 ] || say "$KEPT already there, kept as they are"
if [ ! -e docker-compose.override.yml ]; then
  case $HWACCEL in
    nvenc) printf 'services:\n  jellyfin:\n    deploy:\n      resources:\n        reservations:\n          devices:\n            - driver: nvidia\n              count: all\n              capabilities: [gpu]\n' > docker-compose.override.yml ;;
    qsv|vaapi) printf 'services:\n  jellyfin:\n    devices:\n      - /dev/dri:/dev/dri\n' > docker-compose.override.yml ;;
  esac
fi
# Bazarr's file needs Jellyfin's library ids and key, so it's created further down.

# ---------------------------------------------------------------------------------
step "Starting the stack"
services=$(docker compose config --services)
[ -e config/bazarr/config/config.yaml ] || services=$(grep -vx bazarr <<<"$services")
# slskd only with a Soulseek login in .env
[ -n "$SOULSEEK_USER" ] || services=$(grep -vx slskd <<<"$services")
# Allstarr's and Explo's images are built here (their patches); say so, a first build
# takes minutes.
docker compose config --images 2>/dev/null | grep -E '^(allstarr-deezer-radio|explo-patched):' | while read -r img; do
  docker image inspect "$img" >/dev/null 2>&1 \
    || say "building ${img%%:*} from its source with its patch ($img, a few minutes, only this once)"
done
# shellcheck disable=SC2086
docker compose up -d $services || problem "docker compose up failed"

# ---------------------------------------------------------------------------------
step "Dispatcharr"
DAPI=http://localhost:9191/api/accounts
say "waiting for Dispatcharr (its first start takes a few minutes)"
if wait_for "$DAPI/initialize-superuser/" 600; then
  if [ "$(curl -fsS "$DAPI/initialize-superuser/" | jq -r .superuser_exists)" != true ]; then
    jq -n --arg u "$D_USER" --arg p "$D_PASS" '{username: $u, password: $p}' \
      | curl -fsS -H 'Content-Type: application/json' -d @- "$DAPI/initialize-superuser/" >/dev/null \
      && say "created admin $D_USER" || problem "could not create Dispatcharr's admin"
  fi
  DTOKEN=$(jq -n --arg u "$D_USER" --arg p "$D_PASS" '{username: $u, password: $p}' \
    | curl -fsS -H 'Content-Type: application/json' -d @- "$DAPI/token/" | jq -r '.access // empty')
  if [ -z "$DTOKEN" ]; then
    problem "Dispatcharr login as $D_USER failed: set DISPATCHARR_ADMIN_USER and DISPATCHARR_ADMIN_PASSWORD in .env to its admin login"
  else
    XC_USER=$(env_val DISPATCHARR_XC_USER); XC_PASS=$(env_val DISPATCHARR_XC_PASSWORD)
    if curl -fsS -H "Authorization: Bearer $DTOKEN" "$DAPI/users/" \
        | jq -e --arg u "$XC_USER" '(.results? // .) | any(.[]; .username == $u)' >/dev/null; then
      say "user $XC_USER already there"
    else
      # Streamer level: it can only play channels and VOD, through the Xtream API.
      jq -n --arg u "$XC_USER" --arg p "$XC_PASS" '{username: $u, password: $p, user_level: 0,
            custom_properties: {xc_password: $p, vod_movies_enabled: true, vod_series_enabled: true}}' \
        | curl -fsS -H "Authorization: Bearer $DTOKEN" -H 'Content-Type: application/json' -d @- "$DAPI/users/" >/dev/null \
        && say "created user $XC_USER for the Xtream Library plugin" || problem "could not create Dispatcharr user $XC_USER"
    fi
  fi
else
  problem "Dispatcharr didn't start (docker logs dispatcharr)"
fi

# ---------------------------------------------------------------------------------
step "Jellyfin"
JF=http://localhost:8096
JAUTH='MediaBrowser Client="media-stack", Device="bootstrap", DeviceId="media-stack-bootstrap", Version="1.0"'
JTOKEN=""
jf() {  # method path [body]: Jellyfin API call, signed in once JTOKEN is set
  curl -fsS -X "$1" -H "Authorization: $JAUTH${JTOKEN:+, Token=\"$JTOKEN\"}" \
    -H 'Content-Type: application/json' ${3:+-d "$3"} "$JF$2"
}
jf_login() {
  local body
  body=$(jq -n --arg u "$(env_val JELLYFIN_ADMIN_USER)" --arg p "$(env_val JELLYFIN_ADMIN_PASSWORD)" '{Username: $u, Pw: $p}')
  JTOKEN=""
  JTOKEN=$(jf POST /Users/AuthenticateByName "$body" | jq -r '.AccessToken // empty')
  [ -n "$JTOKEN" ]
}
jf_key() {  # app name: prints the API key Jellyfin keeps for it, creating it if needed
  local k
  k=$(jf GET /Auth/Keys | jq -r --arg a "$1" '[.Items[] | select(.AppName == $a)][0].AccessToken // empty')
  if [ -z "$k" ]; then
    jf POST "/Auth/Keys?app=$1" >/dev/null
    k=$(jf GET /Auth/Keys | jq -r --arg a "$1" '[.Items[] | select(.AppName == $a)][0].AccessToken // empty')
  fi
  printf '%s' "$k"
}

JELLYFIN_OK=false
say "waiting for Jellyfin"
if ! wait_for "$JF/System/Info/Public" 600; then
  problem "Jellyfin didn't start (docker logs jellyfin)"
else
  if [ "$(curl -fsS "$JF/System/Info/Public" | jq -r .StartupWizardCompleted)" != true ]; then
    # The first-run wizard, done through its API: language, admin user, finish.
    jf POST /Startup/Configuration "$(jq -n --arg n "$SERVER_NAME" --arg r "$REGION" '{ServerName: $n, UICulture: "en-US",
         MetadataCountryCode: $r, PreferredMetadataLanguage: "en"}')" >/dev/null \
      && jf GET /Startup/User >/dev/null \
      && jf POST /Startup/User "$(jq -n --arg n "$(env_val JELLYFIN_ADMIN_USER)" \
           --arg p "$(env_val JELLYFIN_ADMIN_PASSWORD)" '{Name: $n, Password: $p}')" >/dev/null \
      && jf POST /Startup/Complete >/dev/null \
      && say "created admin $(env_val JELLYFIN_ADMIN_USER)" || problem "Jellyfin's first-run setup failed"
  fi
  if ! jf_login; then
    problem "Jellyfin login as $(env_val JELLYFIN_ADMIN_USER) failed (check JELLYFIN_ADMIN_* in .env)"
  else
    JELLYFIN_OK=true
    # Without a server name Jellyfin shows its container's id.
    cfg=$(jf GET /System/Configuration)
    if [ -n "$cfg" ] && [ -z "$(jq -r '.ServerName // empty' <<<"$cfg")" ]; then
      jq --arg n "$SERVER_NAME" '.ServerName = $n' <<<"$cfg" | jf POST /System/Configuration @- >/dev/null || problem "could not set Jellyfin's server name"
    fi
    # Plugin repositories: Jellyfin replaces the list with only its own on a fresh
    # install, so the ones in templates/jellyfin/repositories.json are added here.
    repos=$(jf GET /Repositories)
    merged=$(jq -c --slurpfile want $T/jellyfin/repositories.json       '. as $have | $have + [$want[0][] | select(.Url as $u | ($have | map(.Url) | index($u)) == null)]' <<<"$repos")
    if [ -n "$merged" ] && [ "$(jq length <<<"$merged")" != "$(jq length <<<"$repos")" ]; then
      jf POST /Repositories "$merged" >/dev/null && say "added the plugin repositories"         || problem "could not add Jellyfin's plugin repositories"
    fi
    # Plugins. Their settings files are already in place, so each starts with your settings.
    installed=$(jf GET /Plugins | jq -r '.[].Id | gsub("-"; "")')
    added=0
    while IFS=$'\t' read -r name guid; do
      if grep -qx "${guid//-/}" <<<"$installed"; then
        say "plugin $name already installed"
      elif jf POST "/Packages/Installed/$(jq -rn --arg n "$name" '$n | @uri')?assemblyGuid=$guid" >/dev/null; then
        say "installed plugin $name"; added=$((added + 1))
      else
        problem "could not install Jellyfin plugin $name"
      fi
    done < <(jq -r --argjson music "$MUSIC" '.[] | select($music or .name != "ListenBrainz") | [.name, .guid] | @tsv' $T/jellyfin/plugins.json)
    if [ $added -gt 0 ]; then
      say "restarting Jellyfin to load the new plugins"
      docker compose restart jellyfin >/dev/null
      # It answers before it's ready and may drop the next connection, so sign in again
      # until that works.
      back=false
      for _ in $(seq 40); do
        sleep 5
        wait_for "$JF/System/Info/Public" 600 && jf_login 2>/dev/null && { back=true; break; }
      done
      $back || { problem "Jellyfin didn't come back after the restart"; JELLYFIN_OK=false; }
    fi
  fi
fi

if $JELLYFIN_OK; then
  # Libraries: names, folders and options as in templates/jellyfin/libraries.json.
  existing=$(jf GET /Library/VirtualFolders | jq -r '.[].Name')
  created=0
  while IFS= read -r lib; do
    name=$(jq -r .Name <<<"$lib")
    if grep -qxF "$name" <<<"$existing"; then say "library $name already there"; continue; fi
    if jf POST "/Library/VirtualFolders?name=$(jq -rn --arg n "$name" '$n | @uri')&collectionType=$(jq -r .CollectionType <<<"$lib")&refreshLibrary=false" \
         "$(jq -c '{LibraryOptions}' <<<"$lib")" >/dev/null; then
      say "created library $name"; created=$((created + 1))
    else
      problem "could not create Jellyfin library $name"
    fi
  done < <(render $T/jellyfin/libraries.json json | jq -c --argjson music "$MUSIC" '.[] | select($music or .Name != "Music")')
  [ $created -eq 0 ] || jf POST /Library/Refresh >/dev/null || true

  # Library scan daily at 4:30 instead of every 12 h (only while it's Jellyfin's default).
  task=$(jf GET /ScheduledTasks | jq -c '.[] | select(.Key == "RefreshLibrary")')
  [ "$(jq -c '[.Triggers[] | {Type, IntervalTicks}]' <<<"$task" 2>/dev/null)" != '[{"Type":"IntervalTrigger","IntervalTicks":432000000000}]' ] \
    || jf POST "/ScheduledTasks/$(jq -r .Id <<<"$task")/Triggers" '[{"Type":"DailyTrigger","TimeOfDayTicks":162000000000}]' >/dev/null \
    || problem "could not set Jellyfin's library scan time"

  # Keys for the apps that tell Jellyfin about new files (Seerr makes its own).
  JELLYFIN_KEY_SONARR=$(jf_key Sonarr)
  JELLYFIN_KEY_RADARR=$(jf_key Radarr)
  JELLYFIN_KEY_BAZARR=$(jf_key Bazarr)
  folders=$(jf GET /Library/VirtualFolders)
  lib_id() { jq -r --arg n "$1" '.[] | select(.Name == $n) | .ItemId' <<<"$folders"; }
  JF_ID_MOVIES=$(lib_id Movies); JF_ID_MOVIES_LOCAL=$(lib_id "Movies Local"); JF_ID_SHOWS_LOCAL=$(lib_id "Shows Local")
fi

# ---------------------------------------------------------------------------------
arr() {  # app method path [body, or @- for stdin]
  local port ver
  case $1 in sonarr) port=8989 ver=v3 ;; radarr) port=7878 ver=v3 ;; lidarr) port=8686 ver=v1 ;; prowlarr) port=9696 ver=v1 ;; esac
  curl "${ARR_FAIL:--f}" -sS -X "$2" -H "X-Api-Key: $(env_val "${1^^}_API_KEY")" -H 'Content-Type: application/json' \
    ${4:+--data-binary "$4"} "http://localhost:$port/api/$ver/$3"
}
# curl before 7.76 can't keep the body of an error answer; it then just fails.
curl --help all 2>/dev/null | grep -q -- --fail-with-body && BODYFAIL=--fail-with-body || BODYFAIL=-f
arr_error() {  # an app's error answer: its validation messages, else the answer itself
  jq -r 'if type == "array" then [.[] | .errorMessage // empty] | join("; ")
         else .message // tostring end' <<<"$1" 2>/dev/null || printf '%s' "$1"
}
arr_put() {  # app path json: saves a changed setting, reporting why the app refuses it
  local out
  out=$(ARR_FAIL=$BODYFAIL arr "$1" PUT "$2?forceSave=true" "$3" 2>/dev/null) \
    || { say "$1 says: $(arr_error "$out")"; return 1; }
}
arr_login() {  # app: sets the web login, unless it has one (a new login: settings pending)
  local host
  host=$(arr "$1" GET config/host) || { problem "$1 API not reachable"; return 1; }
  if [ -n "$(jq -r '.username // empty' <<<"$host")" ]; then say "login already set"; return 0; fi
  pending "$1"
  jq --arg u "$ADMIN_USER" --arg p "$ADMIN_PASSWORD" '.authenticationMethod = "forms"
      | .authenticationRequired = "enabled" | .username = $u | .password = $p | .passwordConfirmation = $p' <<<"$host" \
    | arr "$1" PUT config/host @- >/dev/null && say "login set ($ADMIN_USER)" || problem "could not set $1's login"
}
arr_add() {  # app endpoint json: adds it unless one with the same name exists
  local name out; name=$(jq -r .name <<<"$3")
  if arr "$1" GET "$2" | jq -e --arg n "$name" 'any(.[]; .name == $n)' >/dev/null; then
    say "$2 '$name' already there"
  elif out=$(ARR_FAIL=$BODYFAIL arr "$1" POST "$2?forceSave=true" "$3" 2>/dev/null); then
    say "added $2 '$name'"
  else
    problem "could not add $1 $2 '$name': $(arr_error "$out")"
  fi
}

for app in sonarr radarr; do
  step "${app^}"
  port=$([ $app = sonarr ] && echo 8989 || echo 7878)
  wait_for "http://localhost:$port/ping" 300 || { problem "$app didn't start"; continue; }
  arr_login $app || continue
  settings_for $app
  $APPLY || say "its profiles and settings are left as they are (--reapply applies them again)"
  if ! $JELLYFIN_OK; then problem "$app: skipped, Jellyfin isn't set up"; continue; fi
  S=$(render $T/$app/settings.json json) || { problem "$app: template"; continue; }

  have=$(arr $app GET rootfolder | jq -r '.[].path')
  while IFS= read -r p; do
    grep -qxF "$p" <<<"$have" && { say "root folder $p already there"; continue; }
    arr $app POST rootfolder "$(jq -n --arg p "$p" '{path: $p}')" >/dev/null \
      && say "added root folder $p" || problem "$app: could not add root folder $p"
  done < <(jq -r '.rootFolders[]' <<<"$S")

  arr_add $app downloadclient "$(jq -c .downloadClient <<<"$S")"
  arr_add $app notification "$(jq -c .notification <<<"$S")"
  # Custom formats from templates/: missing ones added; existing ones updated with APPLY.
  formats=$(arr $app GET customformat)
  while IFS= read -r cf; do
    name=$(jq -r .name <<<"$cf")
    id=$(jq -r --arg n "$name" '.[] | select(.name == $n) | .id' <<<"$formats" | head -1)
    if [ -n "$id" ] && ! $APPLY; then
      say "customformat '$name' already there"
    elif [ -n "$id" ]; then
      arr $app PUT "customformat/$id" "$(jq --argjson id "$id" '.id = $id' <<<"$cf")" >/dev/null         && say "customformat '$name' applied" || problem "$app: could not update customformat '$name'"
    else
      arr_add $app customformat "$cf"
    fi
  done < <(jq -c '.customFormats[]' <<<"$S")

  # Size limits per quality (MB per minute), from templates/.
  if $APPLY; then
    arr $app GET qualitydefinition \
      | jq --slurpfile want $T/$app/qualitydefinitions.json 'map(. as $d | $want[0][$d.quality.name] as $w
          | if $w then .minSize = $w.min | .preferredSize = $w.preferred | .maxSize = $w.max else . end)' \
      | arr $app PUT qualitydefinition/update @- >/dev/null \
      && say "size limits applied" || problem "$app: could not apply the size limits"
  fi

  # The PROFILES (QUALITY_PROFILE and QUALITY_PROFILE_4K in .env), built by
  # scripts/quality-profile.jq: the listed qualities as one group, x265 scored, upgrades
  # as in templates/. A missing one is made; with APPLY, existing ones are rebuilt and
  # every other profile is removed, unless something uses it.
  if schema=$(arr $app GET qualityprofile/schema) && cfs=$(arr $app GET customformat) \
     && profiles=$(arr $app GET qualityprofile); then
    known=$(jq -c '[.items[] | if .quality then .quality.name else .items[].quality.name end]' <<<"$schema")
    keep=()
    for p in "${PROFILES[@]}"; do
      IFS='|' read -r name quals x265 <<<"$p"
      keep+=("$name")
      q=$(jq -cn --arg q "$quals" '$q | split(",") | map(gsub("^ +| +$"; "")) | map(select(. != ""))')
      unknown=$(jq -rn --argjson q "$q" --argjson k "$known" '[$q[] | select(IN($k[]) | not)] | join(", ")')
      if [ -n "$unknown" ] || [ "$q" = "[]" ]; then
        problem "$app: profile $name: no quality named '$unknown' (check the QUALITIES settings in .env)"; continue
      fi
      body=$(jq --arg name "$name" --argjson q "$q" --argjson x265 "$x265" --argjson cfs "$cfs" \
               --argjson want "$(jq -c .qualityProfile <<<"$S")" -f scripts/quality-profile.jq <<<"$schema")
      id=$(jq -r --arg n "$name" '.[] | select(.name == $n) | .id' <<<"$profiles" | head -1)
      if [ -n "$id" ] && ! $APPLY; then
        say "profile $name already there"; continue
      elif [ -n "$id" ]; then
        arr $app PUT "qualityprofile/$id" "$(jq --argjson id "$id" '.id = $id' <<<"$body")" >/dev/null
      else
        arr $app POST qualityprofile "$body" >/dev/null
      fi && say "profile $name: $(jq -r 'join(", ")' <<<"$q") as one group, x265 $x265" \
         || problem "$app: could not save profile $name"
    done
    $APPLY && while IFS=$'\t' read -r id name; do
      printf '%s\n' "${keep[@]}" | grep -qxF "$name" && continue
      arr $app DELETE "qualityprofile/$id" >/dev/null 2>&1 \
        && say "removed profile $name" || say "kept profile $name (something uses it)"
    done < <(jq -r '.[] | "\(.id)\t\(.name)"' <<<"$profiles")
  else
    problem "$app: could not read its quality profiles"
  fi

  $APPLY && for section in naming mediamanagement downloadclient indexer; do
    jq -s '.[0] * .[1]' <(arr $app GET "config/$section") <(jq ".config.$section" <<<"$S") \
      | arr $app PUT "config/$section" @- >/dev/null \
      && say "$section settings applied" || problem "$app: could not apply $section settings"
  done
  settings_done $app
done

# ---------------------------------------------------------------------------------
step "Lidarr"
# Music: the MUSIC_PATH root folder with the quality profile from MUSIC_QUALITY_PROFILE
# and MUSIC_QUALITIES in .env (followed every run), Lidarr's own metadata one, qBittorrent,
# naming and media management from templates/lidarr/settings.json. Then YouTube as a
# second source through the Tubifarry plugin: torrents stay first (higher qualities win,
# and the YouTube indexer has the lowest priority), YouTube fills in what torrents don't
# have. Jellyfin picks new albums up through the Music library's real-time monitoring.
if ! $MUSIC; then
  say "skipped, music is off"
elif ! wait_for http://localhost:8686/ping 300; then
  problem "lidarr didn't start"
elif arr_login lidarr; then
  settings_for lidarr
  $APPLY || say "its profile and settings are left as they are (--reapply applies them again)"
  if S=$(render $T/lidarr/settings.json json); then
    want=$(env_val MUSIC_QUALITY_PROFILE); want=${want:-Music}
    # MUSIC_QUALITIES builds that profile, rebuilt every run: tiers best first, separated
    # by commas, qualities sharing a tier by /. Empty: use the profile as it is in Lidarr.
    tiers=$(jq -cn --arg q "$(env_val MUSIC_QUALITIES)" '$q | split(",")
              | map(split("/") | map(gsub("^ +| +$"; "")) | map(select(. != ""))) | map(select(. != []))')
    if [ "$tiers" != "[]" ] && schema=$(arr lidarr GET qualityprofile/schema) \
       && profiles=$(arr lidarr GET qualityprofile); then
      unknown=$(jq -r --argjson t "$tiers" '[.items[] | if .quality then .quality.name else .items[].quality.name end] as $k
                  | [$t | flatten | .[] | select(IN($k[]) | not)] | join(", ")' <<<"$schema")
      if [ -n "$unknown" ]; then
        problem "lidarr: no quality named '$unknown' (check MUSIC_QUALITIES in .env)"
      else
        body=$(jq --arg name "$want" --argjson tiers "$tiers" -f scripts/music-profile.jq <<<"$schema")
        id=$(jq -r --arg n "$want" '.[] | select(.name == $n) | .id' <<<"$profiles" | head -1)
        if [ -n "$id" ] && ! $APPLY; then
          say "profile $want already there"
        elif [ -n "$id" ]; then
          arr lidarr PUT "qualityprofile/$id" "$(jq --argjson id "$id" '.id = $id' <<<"$body")" >/dev/null
        else
          arr lidarr POST qualityprofile "$body" >/dev/null
        fi && say "profile $want: $(jq -r 'map(join("/")) | join(", then ")' <<<"$tiers")" \
           || problem "lidarr: could not save profile $want"
      fi
    fi
    qp=$(arr lidarr GET qualityprofile | jq -r --arg n "$want" '(map(select(.name == $n)) + .)[0].id // empty')
    mp=$(arr lidarr GET metadataprofile | jq -r '(map(select(.name == "Standard")) + .)[0].id // empty')
    root=$(arr lidarr GET rootfolder | jq -c --arg p "$MUSIC_PATH" '.[] | select(.path == $p)' | head -1)
    if [ -z "$qp" ] || [ -z "$mp" ]; then
      problem "lidarr: could not read its quality and metadata profiles"
    elif [ -z "$root" ]; then
      jq -n --arg p "$MUSIC_PATH" --argjson qp "$qp" --argjson mp "$mp" '{name: "Music", path: $p,
          defaultQualityProfileId: $qp, defaultMetadataProfileId: $mp, defaultMonitorOption: "all",
          defaultNewItemMonitorOption: "all", defaultTags: []}' \
        | arr lidarr POST rootfolder @- >/dev/null \
        && say "added root folder $MUSIC_PATH (quality profile $want)" \
        || problem "lidarr: could not add root folder $MUSIC_PATH"
    elif $APPLY && [ "$(jq -r .defaultQualityProfileId <<<"$root")" != "$qp" ]; then
      jq --argjson qp "$qp" '.defaultQualityProfileId = $qp' <<<"$root" \
        | arr lidarr PUT "rootfolder/$(jq -r .id <<<"$root")" @- >/dev/null \
        && say "new artists now get quality profile $want" || problem "lidarr: could not set the root folder's profile"
    else
      say "root folder $MUSIC_PATH already there (quality profile $want)"
    fi
    arr_add lidarr downloadclient "$(jq -c .downloadClient <<<"$S")"

    # Tubifarry: installed from its GitHub releases by Lidarr itself, then a restart.
    tubifarry() { arr lidarr GET system/plugins | jq -e 'any(.[]; (.name // "" | test("tubifarry"; "i"))
                    or (.githubUrl // "" | test("TypNull/Tubifarry"; "i")))' >/dev/null; }
    if ! tubifarry; then
      cmd=$(arr lidarr POST command '{"name":"InstallPlugin","githubUrl":"https://github.com/TypNull/Tubifarry"}' | jq -r '.id // empty')
      st=
      for _ in $(seq 60); do
        [ -n "$cmd" ] || break
        st=$(arr lidarr GET "command/$cmd" | jq -r '.status // empty')
        case $st in completed|failed|aborted) break ;; esac
        sleep 5
      done
      if [ "$st" = completed ]; then
        say "installed the Tubifarry plugin; restarting Lidarr"
        docker compose restart lidarr >/dev/null
        sleep 10
        wait_for http://localhost:8686/ping 300 || problem "lidarr didn't come back after installing Tubifarry"
      else
        problem "lidarr: could not install Tubifarry (${st:-no answer}; System -> Plugins shows why)"
      fi
    fi
    if tubifarry; then
      # Lidarr adds a plugin's new protocol to delay profiles as not allowed; allow
      # YouTube, after torrents: when its indexer is new, or with APPLY.
      yt_new=false
      arr lidarr GET indexer | jq -e 'any(.[]; .name == "YouTube")' >/dev/null || yt_new=true
      { $APPLY || $yt_new; } && while IFS= read -r dp; do
        new=$(jq -c '.items |= (if any(.[]; .protocol == "YoutubeDownloadProtocol")
              then map(if .protocol == "YoutubeDownloadProtocol" then .allowed = true else . end)
              else . + [{name: "Youtube", protocol: "YoutubeDownloadProtocol", allowed: true, delay: 0}] end)' <<<"$dp")
        [ "$new" = "$dp" ] && continue
        arr lidarr PUT "delayprofile/$(jq -r .id <<<"$dp")" "$new" >/dev/null \
          && say "delay profile: YouTube allowed (after torrents)" || problem "lidarr: could not allow YouTube in the delay profile"
      done < <(arr lidarr GET delayprofile | jq -c '.[]')
      # Its YouTube indexer and download client, built from Lidarr's own schema.
      yt=$(arr lidarr GET indexer/schema | jq -c '[.[] | select(.implementationName == "Youtube")][0] // empty
            | .name = "YouTube" | .priority = 50 | .enableRss = false
            | .enableAutomaticSearch = true | .enableInteractiveSearch = true
            | .fields |= map(if .name == "trustedSessionGeneratorUrl" then .value = "http://bgutil:4416" else . end)')
      [ -n "$yt" ] && arr_add lidarr indexer "$yt" || problem "lidarr: Tubifarry's YouTube indexer isn't in its list"
      # The YouTube client needs ffmpeg, which Lidarr's image lacks: Tubifarry's FFmpeg
      # provider (Settings -> Metadata) downloads it when switched on.
      ff=$(arr lidarr GET metadata | jq -c '[.[] | select(.implementation == "FFmpegMetadata" or .name == "FFmpeg")][0] // empty')
      if [ -z "$ff" ]; then
        problem "lidarr: Tubifarry's FFmpeg provider isn't in Settings -> Metadata"
      elif [ "$(jq -r .enable <<<"$ff")" = true ]; then
        say "FFmpeg provider already on"
      else
        say "switching on the FFmpeg provider (downloads ffmpeg, a minute or two)"
        arr_put lidarr "metadata/$(jq -r .id <<<"$ff")" "$(jq -c '.enable = true' <<<"$ff")" \
          && say "FFmpeg provider on" || problem "lidarr: could not switch on the FFmpeg provider"
      fi
      yt=$(arr lidarr GET downloadclient/schema | jq -c --arg p "$TORRENTS_PATH/lidarr-youtube" \
            '[.[] | select(.implementationName == "Youtube")][0] // empty
            | .name = "YouTube" | .enable = true | .priority = 1
            | .fields |= map(if .name == "downloadPath" then .value = $p
                             elif .name == "trustedSessionGeneratorUrl" then .value = "http://bgutil:4416" else . end)')
      [ -n "$yt" ] && arr_add lidarr downloadclient "$yt" || problem "lidarr: Tubifarry's YouTube download client isn't in its list"
      # Soulseek (slskd), with a Soulseek login in .env: first in the delay profile and
      # the indexer Lidarr prefers, so its FLAC/320 copies win over torrents and YouTube
      # at equal quality.
      if [ -n "$SOULSEEK_USER" ] && [ -n "$SLSKD_API_KEY" ]; then
        sk_new=false
        arr lidarr GET indexer | jq -e 'any(.[]; .name == "Soulseek")' >/dev/null || sk_new=true
        { $APPLY || $sk_new; } && while IFS= read -r dp; do
          new=$(jq -c '.items |= ([(map(select(.protocol == "SoulseekDownloadProtocol"))[0]
                    // {name: "Soulseek", protocol: "SoulseekDownloadProtocol", delay: 0}) + {allowed: true}]
                  + map(select(.protocol != "SoulseekDownloadProtocol")))' <<<"$dp")
          [ "$new" = "$(jq -c . <<<"$dp")" ] && continue
          arr lidarr PUT "delayprofile/$(jq -r .id <<<"$dp")" "$new" >/dev/null \
            && say "delay profile: Soulseek allowed, first" || problem "lidarr: could not allow Soulseek in the delay profile"
        done < <(arr lidarr GET delayprofile | jq -c '.[]')
        sk=$(arr lidarr GET indexer/schema | jq -c --arg k "$SLSKD_API_KEY" '[.[] | select(.implementationName == "Slskd")][0] // empty
              | .name = "Soulseek" | .priority = 10 | .enableRss = false
              | .enableAutomaticSearch = true | .enableInteractiveSearch = true
              | .fields |= map(if .name == "baseUrl" then .value = "http://gluetun:5030"
                               elif .name == "apiKey" then .value = $k else . end)')
        [ -n "$sk" ] && arr_add lidarr indexer "$sk" || problem "lidarr: Tubifarry's Soulseek indexer isn't in its list"
        sk=$(arr lidarr GET downloadclient/schema | jq -c --arg k "$SLSKD_API_KEY" '[.[] | select(.implementationName == "Slskd")][0] // empty
              | .name = "Soulseek" | .enable = true | .priority = 1
              | .fields |= map(if .name == "baseUrl" then .value = "http://gluetun:5030"
                               elif .name == "apiKey" then .value = $k else . end)')
        [ -n "$sk" ] && arr_add lidarr downloadclient "$sk" || problem "lidarr: Tubifarry's Soulseek download client isn't in its list"
      fi
    fi
    $APPLY && for section in naming mediamanagement downloadclient; do
      jq -s '.[0] * .[1]' <(arr lidarr GET "config/$section") <(jq ".config.$section" <<<"$S") \
        | arr lidarr PUT "config/$section" @- >/dev/null \
        && say "$section settings applied" || problem "lidarr: could not apply $section settings"
    done
  else
    problem "lidarr: template"
  fi
  settings_done lidarr
fi

# ---------------------------------------------------------------------------------
step "ListenBrainz and Explo"
# Discovery: the ListenBrainz Jellyfin plugin sends the admin's plays (and favourites)
# to the ListenBrainz account in .env, which turns them into a weekly playlist of new
# songs; Explo downloads those and makes it a Jellyfin playlist. Both follow .env every
# run: Explo's settings file gets the Jellyfin admin, an API key Jellyfin makes for it
# and the account (written in place: the container has that very file mounted).
LB_USER=$(env_val LISTENBRAINZ_USER); LB_TOKEN=$(env_val LISTENBRAINZ_TOKEN)
EXPLO_ENV=config/explo/.env
# file key value: sets it in an app's KEY=value settings file, written in place (the
# container has that very file mounted); FILE_CHANGED=true if it changed
file_set() {
  [ "$(grep -m1 "^$2=" "$1" | cut -d= -f2-)" != "$3" ] || return 0
  K=$2 V=$3 awk 'BEGIN { k = ENVIRON["K"]; v = ENVIRON["V"] }
      index($0, k "=") == 1 { if (!done) print k "=" v; done = 1; next } { print }
      END { if (!done) print k "=" v }' "$1" > "$1.new" \
    && cat "$1.new" > "$1" && rm -f "$1.new" && FILE_CHANGED=true
}
if ! $MUSIC; then
  say "skipped, music is off"
elif ! $JELLYFIN_OK; then
  problem "listenbrainz, explo: skipped, Jellyfin isn't set up"
elif [ ! -f "$EXPLO_ENV" ]; then
  problem "explo: $EXPLO_ENV is missing"
else
  if [ -z "$LB_USER" ] || [ -z "$LB_TOKEN" ]; then
    say "no ListenBrainz account in .env (LISTENBRAINZ_USER, LISTENBRAINZ_TOKEN): plays aren't sent and Explo has nothing to fetch"
  else
    # The plugin keeps one entry per Jellyfin user, its token in base64.
    LB_PLUGIN=/Plugins/59b20823aafe454ca39317427f518631/Configuration
    me=$(jf GET /Users/Me | jq -r .Id)
    token64=$(printf '%s' "$LB_TOKEN" | base64 | tr -d '\n')
    if ! cfg=$(jf GET "$LB_PLUGIN"); then
      problem "listenbrainz: its Jellyfin plugin isn't loaded yet (run bootstrap.sh again once Jellyfin has restarted)"
    else
      want=$(jq -c --arg u "$me" --arg t "$token64" --arg n "$LB_USER" '
          def mine: (.JellyfinUserId // "" | gsub("-"; "") | ascii_downcase) == ($u | gsub("-"; "") | ascii_downcase);
          .UserConfigs = ([.UserConfigs[]? | select(mine | not)]
            + [([.UserConfigs[]? | select(mine)][0] // {JellyfinUserId: $u})
               + {ApiToken: $t, UserName: $n,
                  IsListenSubmitEnabled: true, IsFavoritesSyncEnabled: true}])' <<<"$cfg")
      if [ "$(jq -S . <<<"$want")" = "$(jq -S . <<<"$cfg")" ]; then
        say "ListenBrainz: $(env_val JELLYFIN_ADMIN_USER)'s plays already go to $LB_USER"
      elif jf POST "$LB_PLUGIN" "$want" >/dev/null; then
        say "ListenBrainz: $(env_val JELLYFIN_ADMIN_USER)'s plays and favourites now go to $LB_USER"
      else
        problem "listenbrainz: could not save its Jellyfin plugin's settings"
      fi
    fi
  fi
  FILE_CHANGED=false
  file_set "$EXPLO_ENV" SYSTEM_USERNAME "$(env_val JELLYFIN_ADMIN_USER)"
  file_set "$EXPLO_ENV" API_KEY "$(jf_key Explo)"
  file_set "$EXPLO_ENV" LISTENBRAINZ_USER "$LB_USER"
  file_set "$EXPLO_ENV" LISTENBRAINZ_USER_TOKEN "$LB_TOKEN"
  # With a Deezer account, songs come from Deezer through Allstarr (exact, fully
  # tagged); YouTube gets what Deezer doesn't have.
  if [ -n "$(env_val DEEZER_ARL)" ]; then
    file_set "$EXPLO_ENV" DOWNLOAD_SERVICES deezer,youtube
  else
    file_set "$EXPLO_ENV" DOWNLOAD_SERVICES youtube
  fi

  # Everyone else with a ListenBrainz token in the plugin (Dashboard -> Plugins ->
  # ListenBrainz, "Enable submitting listens" ticked) gets their own Discover Weekly
  # from this same Explo: a settings file each in config/explo/config/users/, run by
  # Explo's scheduler from a USER_<NAME>_SCHEDULE/_FLAGS pair in its settings file, an
  # hour apart on Tuesday so YouTube doesn't get them all at once, with their songs in
  # MUSIC_IMPORT_DIR/Discover Weekly/<their Jellyfin name>. Someone whose token is gone is
  # taken off the schedule (their folder and settings file stay).
  EXPLO_USERS=config/explo/config/users
  mkdir -p "$EXPLO_USERS" && chown "$PUID:$PGID" config/explo/config "$EXPLO_USERS"
  me=$(jf GET /Users/Me | jq -r '.Id' | tr -d - | tr '[:upper:]' '[:lower:]')
  jobs=()
  hour=1
  if lbcfg=$(jf GET /Plugins/59b20823aafe454ca39317427f518631/Configuration 2>/dev/null); then
    explo_key=$(jf_key Explo)
    while IFS=$'\t' read -r uid tok64; do
      [ "$uid" = "$me" ] && continue
      name=$(jf GET "/Users/$uid" 2>/dev/null | jq -r '.Name // empty')
      [ -n "$name" ] || continue
      tok=$(printf '%s' "$tok64" | base64 -d 2>/dev/null | tr -d '[:space:]')
      lbname=$(curl -s -m 20 -H "Authorization: Token $tok" https://api.listenbrainz.org/1/validate-token \
        | jq -r 'select(.valid == true) | .user_name // empty')
      if [ -z "$lbname" ]; then
        problem "explo: $name's ListenBrainz token isn't valid (check it in the plugin); no Discover Weekly for them"
        continue
      fi
      job=USER_$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]' | tr -c 'A-Z0-9' '_')
      low=$(printf '%s' "$job" | tr '[:upper:]' '[:lower:]')
      ucfg="$EXPLO_USERS/$low.env"
      seed $T/explo/explo.env "$ucfg" raw "$PUID:$PGID"
      file_set "$ucfg" SYSTEM_USERNAME "$name"
      file_set "$ucfg" API_KEY "$explo_key"
      file_set "$ucfg" LISTENBRAINZ_USER "$lbname"
      file_set "$ucfg" LISTENBRAINZ_USER_TOKEN "$tok"
      file_set "$ucfg" DOWNLOAD_DIR "/data/$name/"
      # Its own playlist cache (and covers), apart from the web page's
      file_set "$ucfg" WEB_DATA_PATH "/opt/explo/config/users/$low/"
      mkdir -p "$MUSIC_IMPORT_DIR/Discover Weekly/$name" && chown "$PUID:$PGID" "$MUSIC_IMPORT_DIR/Discover Weekly/$name"
      file_set "$EXPLO_ENV" "${job}_SCHEDULE" "15 $hour * * 2"
      file_set "$EXPLO_ENV" "${job}_FLAGS" "--playlist=weekly-exploration --clean-downloads --config /opt/explo/config/users/$low.env"
      jobs+=("$job")
      say "Discover Weekly for $name (ListenBrainz $lbname): Tuesdays at $hour:15, into Discover Weekly/$name"
      hour=$((hour + 1))
    done < <(jq -r '.UserConfigs[]? | select(.IsListenSubmitEnabled == true and (.ApiToken // "") != "")
                    | [(.JellyfinUserId | gsub("-"; "") | ascii_downcase), .ApiToken] | @tsv' <<<"$lbcfg")
    # Off the schedule: anyone no longer listed above
    stale=$(grep -oE '^USER_[A-Z0-9_]+_(SCHEDULE|FLAGS)=' "$EXPLO_ENV" | sed -E 's/_(SCHEDULE|FLAGS)=$//' | sort -u)
    for job in $stale; do
      [[ " ${jobs[*]} " == *" $job "* ]] && continue
      J=$job awk 'index($0, ENVIRON["J"] "_SCHEDULE=") != 1 && index($0, ENVIRON["J"] "_FLAGS=") != 1' \
        "$EXPLO_ENV" > "$EXPLO_ENV.new" && cat "$EXPLO_ENV.new" > "$EXPLO_ENV" && rm -f "$EXPLO_ENV.new" \
        && FILE_CHANGED=true && say "Discover Weekly: $job has no ListenBrainz token any more; taken off Explo's schedule"
    done
  fi
  if $FILE_CHANGED; then
    docker compose restart explo >/dev/null && say "Explo's settings updated; restarted it" \
      || problem "explo: could not restart it"
  else
    say "Explo's settings already up to date"
  fi
fi

# ---------------------------------------------------------------------------------
step "Allstarr"
# Search any song from Finamp or Feishin. Its settings file gets an API key Jellyfin
# makes for it, the admin whose library it searches, and LAN_SUBNETS (who may open its
# settings page), every run, like Explo's.
ALLSTARR_ENV=config/allstarr/.env
if ! $MUSIC; then
  say "skipped, music is off"
elif ! $JELLYFIN_OK; then
  problem "allstarr: skipped, Jellyfin isn't set up"
elif [ ! -f "$ALLSTARR_ENV" ]; then
  problem "allstarr: $ALLSTARR_ENV is missing"
else
  FILE_CHANGED=false
  file_set "$ALLSTARR_ENV" JELLYFIN_API_KEY "$(jf_key Allstarr)"
  file_set "$ALLSTARR_ENV" JELLYFIN_USER_ID "$(jf GET /Users/Me | jq -r .Id)"
  # Apps search inside the library you picked; Allstarr only adds songs you don't have
  # when that library is this one (it doesn't use its own auto-detection there).
  file_set "$ALLSTARR_ENV" JELLYFIN_LIBRARY_ID "$(lib_id Music)"
  # Its kept folder as Jellyfin sees it (MUSIC_IMPORT_DIR is /media/youtube there): a song
  # added to a playlist has Jellyfin look at just that folder, so it's in within seconds.
  file_set "$ALLSTARR_ENV" JELLYFIN_KEPT_PATH /media/youtube/Allstarr
  # A song you don't have that you add to a playlist or favourite comes from Lidarr
  # first, its whole album, into MUSIC_DIR (Jellyfin's /media/music); only when Lidarr
  # can't get it does Allstarr keep its own copy (the patch).
  file_set "$ALLSTARR_ENV" LIDARR_URL http://lidarr:8686
  file_set "$ALLSTARR_ENV" LIDARR_API_KEY "$(env_val LIDARR_API_KEY)"
  file_set "$ALLSTARR_ENV" LIDARR_JELLYFIN_PATH /media/music
  file_set "$ALLSTARR_ENV" ADMIN_TRUSTED_SUBNETS "$(env_val LAN_SUBNETS)"
  # A Deezer account in .env makes Deezer its source; without one, the file decides
  # (SquidWTF unless you changed it).
  DEEZER_ARL=$(env_val DEEZER_ARL)
  if [ -n "$DEEZER_ARL" ]; then
    file_set "$ALLSTARR_ENV" DEEZER_ARL "$DEEZER_ARL"
    file_set "$ALLSTARR_ENV" MUSIC_SERVICE Deezer
  fi
  say "Allstarr's source: $(grep -m1 '^MUSIC_SERVICE=' "$ALLSTARR_ENV" | cut -d= -f2-)"
  # Plays of songs you don't have ([D]) never reach Jellyfin, so its ListenBrainz plugin
  # can't send them; Allstarr does, and only those (the plugin sends the library's). Each
  # person's go to the token they entered in that plugin (the patch). Allstarr keeps no
  # token of its own, so nobody's plays land in someone else's account.
  file_set "$ALLSTARR_ENV" SCROBBLING_ENABLED true
  file_set "$ALLSTARR_ENV" SCROBBLING_LISTENBRAINZ_ENABLED true
  file_set "$ALLSTARR_ENV" SCROBBLING_LISTENBRAINZ_USER_TOKEN ""
  file_set "$ALLSTARR_ENV" SCROBBLING_LOCAL_TRACKS_ENABLED false
  say "Allstarr sends each person's plays of songs you don't have to their own ListenBrainz account"
  if $FILE_CHANGED; then
    docker compose restart allstarr >/dev/null && say "Allstarr's settings updated; restarted it" \
      || problem "allstarr: could not restart it"
  else
    say "Allstarr's settings already up to date"
  fi
fi

# ---------------------------------------------------------------------------------
step "Prowlarr"
if wait_for http://localhost:9696/ping 300; then
  arr_login prowlarr && settings_for prowlarr
  apps=$(render $T/prowlarr/applications.json json) || problem "prowlarr: template"
  while IFS= read -r a; do arr_add prowlarr applications "$a"; done \
    < <(jq -c --argjson music "$MUSIC" '.[] | select($music or .name != "Lidarr")' <<<"${apps:-[]}")
  say "add your indexer by hand (Indexers -> Add); it syncs to Sonarr, Radarr$($MUSIC && echo " and Lidarr")"
  settings_done prowlarr   # it has no preferences here; this just clears the marker
else
  problem "prowlarr didn't start"
fi

# ---------------------------------------------------------------------------------
step "Bazarr"
BYAML=config/bazarr/config/config.yaml
if [ ! -e "$BYAML" ]; then
  if $JELLYFIN_OK; then
    BAZARR_PASSWORD_MD5=$(printf '%s' "$ADMIN_PASSWORD" | md5sum | cut -d' ' -f1)   # how Bazarr stores it
    seed $T/bazarr/config.yaml "$BYAML" yaml && pending bazarr
    # OpenSubtitles.com only works with an account: without one, leave it off.
    [ -n "$(env_val OPENSUBTITLES_USERNAME)" ] && [ -n "$(env_val OPENSUBTITLES_PASSWORD)" ]       || sed -i '/^  - opensubtitlescom$/d' "$BYAML"
    chown -R "$PUID:$PGID" config/bazarr
    docker compose up -d bazarr >/dev/null || problem "could not start bazarr"
  else
    problem "bazarr: skipped, Jellyfin isn't set up"
  fi
fi
settings_for bazarr
if [ -e "$BYAML" ] && $APPLY && wait_for http://localhost:6767/ 300; then
  sleep 5
  curl -fsS -H "X-API-KEY: $(env_val BAZARR_API_KEY)" --data-urlencode "languages-enabled=en" \
    --data-urlencode "languages-profiles=$(jq -c . $T/bazarr/languages-profiles.json)" \
    http://localhost:6767/api/system/settings >/dev/null \
    && say "English language profile set" || problem "bazarr: could not set the language profile"
  settings_done bazarr
fi

# ---------------------------------------------------------------------------------
step "Seerr"
SAPI=http://localhost:5055/api/v1
seerr() {  # method path [body]
  curl -fsS -X "$1" -H "X-Api-Key: $(env_val SEERR_API_KEY)" -H 'Content-Type: application/json' \
    ${3:+-d "$3"} "$SAPI$2"
}
say "waiting for Seerr"
if ! wait_for "$SAPI/status" 300; then
  problem "Seerr didn't start (docker logs seerr)"
elif ! $JELLYFIN_OK; then
  problem "seerr: skipped, Jellyfin isn't set up"
else
  if [ "$(curl -fsS "$SAPI/settings/public" | jq -r .mediaServerType)" != 2 ]; then
    pending seerr
    # Signing in with the Jellyfin admin makes it Seerr's admin and links Jellyfin.
    email=$(env_val SEERR_ADMIN_EMAIL); email=${email:-$(env_val JELLYFIN_ADMIN_USER)}
    jq -n --arg u "$(env_val JELLYFIN_ADMIN_USER)" --arg p "$(env_val JELLYFIN_ADMIN_PASSWORD)" --arg e "$email" \
        '{username: $u, password: $p, email: $e, hostname: "gluetun", port: 8096, useSsl: false, urlBase: "", serverType: 2}' \
      | curl -fsS -H 'Content-Type: application/json' -d @- "$SAPI/auth/jellyfin" >/dev/null \
      && say "linked Jellyfin, admin $(env_val JELLYFIN_ADMIN_USER)" || problem "Seerr's Jellyfin sign-in failed"
  fi
  settings_for seerr
  seerr POST /settings/jellyfin/library/sync >/dev/null || true
  $APPLY && seerr GET /settings/jellyfin/library | jq -r '.[] | select(.enabled | not) | .id' | while read -r lib; do
    seerr PUT "/settings/jellyfin/library/$lib" '{"enabled":true}' >/dev/null && say "enabled library $lib"
  done
  for app in radarr sonarr; do
    count=$(seerr GET "/settings/$app" | jq length) || { problem "seerr: could not read its $app settings"; continue; }
    if [ "$count" != 0 ]; then say "$app already linked"; continue; fi
    want=$(render $T/seerr/$app.json json) || { problem "seerr: $app template"; continue; }
    want=$(jq --arg n "$QUALITY_PROFILE" '.activeProfileName = $n' <<<"$want")
    # Profile ids differ per machine; look up QUALITY_PROFILE's.
    pid=$(arr $app GET qualityprofile | jq -r --arg n "$QUALITY_PROFILE" '.[] | select(.name == $n) | .id')
    [ -z "$pid" ] || want=$(jq --argjson id "$pid" '.activeProfileId = $id' <<<"$want")
    seerr POST "/settings/$app" "$want" >/dev/null && say "linked $app" || problem "seerr: could not link $app"
  done
  if $APPLY; then
    seerr POST /settings/jobs/jellyfin-recently-added-scan/schedule '{"schedule":"0 * * * * *"}' >/dev/null || problem "seerr: could not set the recently-added scan schedule"
    seerr POST /settings/jobs/jellyfin-full-scan/schedule '{"schedule":"0 0 6 * * *"}' >/dev/null \
      && say "full library scan every day at 6:00" || problem "seerr: could not set the scan schedule"
  fi
  seerr POST /settings/initialize >/dev/null || problem "seerr: could not finish setup"
  settings_done seerr
fi

# ---------------------------------------------------------------------------------
step "Cron jobs"
# The jobs README's Maintenance section describes, in root's crontab. Earlier lines
# for these scripts are replaced; other cron jobs are kept. A secondary machine sharing
# a Windscribe port runs its nightly job at 04:05, after the primary renewed the port.
JOBS='port-sync.sh|nightly.sh|after-boot.sh|qbit-watchdog.sh|livetv-watchdog.sh|shrink-images.sh'
minute=0
[ "$(env_val PORT_REFRESH)" = yes ] && [ "$(env_val ROLE)" = secondary ] && minute=5
want="$minute 4 * * * $PWD/scripts/nightly.sh --reboot >> /var/log/nightly.log 2>&1
@reboot $PWD/scripts/after-boot.sh >> /var/log/nightly.log 2>&1
*/5 * * * * $PWD/scripts/qbit-watchdog.sh >> /var/log/nightly.log 2>&1
* * * * * $PWD/scripts/livetv-watchdog.sh >> /var/log/nightly.log 2>&1
0 6 * * * $PWD/scripts/shrink-images.sh >> /var/log/shrink-images.log 2>&1"
if ! command -v crontab >/dev/null; then
  problem "crontab isn't installed (apt install cron; systemctl enable --now cron)"
else
  have=$(crontab -l 2>/dev/null)
  if [ "$(grep -E "$JOBS" <<<"$have")" = "$want" ]; then
    say "already installed"
  elif { grep -vE "$JOBS" <<<"$have" | grep -v '^$'; printf '%s\n' "$want"; } | crontab -; then
    say "installed: nightly at 04:0$minute, artwork shrinking at 06:00, after-boot, qBittorrent and Live TV watchdogs"
  else
    problem "could not install the cron jobs"
  fi
fi

# ---------------------------------------------------------------------------------
step "Done"
if [ ${#PROBLEMS[@]} -gt 0 ]; then
  echo "Problems (fix them, then run this again; finished steps are skipped):"
  printf '  - %s\n' "${PROBLEMS[@]}"
fi
HOST=$(hostname -I 2>/dev/null | awk '{print $1}'); HOST=${HOST:-<this machine>}
JF_USER=$(env_val JELLYFIN_ADMIN_USER)
cat <<EOF

Left to do by hand, in this order:
  1. Prowlarr (http://$HOST:9696, login $ADMIN_USER): add your indexer.
  2. Dispatcharr (http://$HOST:9191, login $D_USER): add the IPTV provider
     under M3U & EPG Manager and the EPG source, then refresh both.
  3. Dispatcharr: pick what you want. Live TV: add the channels and run Auto-match
     EPG on them. Movies and series: turn on their groups in the provider's account.
     Whatever you leave off stays out of Jellyfin.
  4. Jellyfin (http://$HOST:8096, login $JF_USER):
     Dashboard -> Live TV -> Refresh Guide Data, so the channels and guide show up.
  5. Jellyfin: Dashboard -> Plugins -> Xtream Library: pick the movie/series
     categories, then Sync. Wait for it to finish.
  6. Jellyfin: Dashboard -> Libraries -> Scan All Libraries. Wait for it to finish.
  7. Seerr (http://$HOST:5055, login $JF_USER):
     Settings -> Jellyfin -> Start Scan, so it knows what you already have.
  8. Tailscale: open the login link from \`docker logs tailscale\`.
EOF
if $MUSIC; then
  cat <<EOF
  9. Music: in Finamp or Feishin, use http://$HOST:5274 as the server instead of
     :8096 (same login). Search then finds songs you don't have too: play one to hear
     it, favourite it or add it to a playlist to keep it. Its settings:
     http://$HOST:5275 (login $JF_USER). Importing playlists: README, Music.
EOF
  [ -n "$(env_val LISTENBRAINZ_USER)" ] || cat <<EOF
 10. Optional, Discover Weekly: put your ListenBrainz account in .env (LISTENBRAINZ_USER
     and LISTENBRAINZ_TOKEN, from listenbrainz.org -> Settings) and run this again.
EOF
fi
[ ${#PROBLEMS[@]} -eq 0 ]
