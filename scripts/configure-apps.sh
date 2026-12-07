#!/usr/bin/env bash
# Wires the apps together through their APIs: the README's "Connect the apps" steps,
# done for you. Safe to run again: anything already there is updated, not duplicated.
#
#   scripts/configure-apps.sh            everything, in order
#   scripts/configure-apps.sh sonarr     just some: qbittorrent sonarr radarr prowlarr
#                                        bazarr jellyfin introskipper seerr
#
# Passwords come from the environment, or it asks (nothing is written to disk):
#   QBIT_USER (default admin), QBIT_PASS        qBittorrent's Web UI login
#   JELLYFIN_USER, JELLYFIN_PASS                Jellyfin admin. On a fresh Jellyfin this
#                                               creates that account; Seerr signs in with it.
#   OPENSUBTITLESCOM_USER, OPENSUBTITLESCOM_PASS optional. Sent to Bazarr only when set;
#                                               otherwise its saved login is left alone.
# API keys are read from each app's own config under config/.
#
# It never adds indexers to Prowlarr; those are your choice.
set -uo pipefail

cd "$(dirname "$0")/.."
[ -f .env ] && { set -a; . ./.env; set +a; }

QBIT=http://127.0.0.1:8081
SONARR=http://127.0.0.1:8989
RADARR=http://127.0.0.1:7878
PROWLARR=http://127.0.0.1:9696
BAZARR=http://127.0.0.1:6767
JELLYFIN=http://127.0.0.1:8096
SEERR=http://127.0.0.1:5055

JAR=$(mktemp -d)
trap 'rm -rf "$JAR"' EXIT

ok()   { printf '  \033[32mok\033[0m    %s\n' "$1"; }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; failed=1; }
failed=0

# req METHOD URL [curl args]: prints the body; on a non-2xx answer prints why and fails.
req() {
  local method=$1 url=$2 out code; shift 2
  out=$(curl -sS -X "$method" -w $'\n%{http_code}' "$@" "$url" 2>&1) || {
    echo "        $method $url: no answer (${out:0:200})" >&2; return 1; }
  code=${out##*$'\n'}; out=${out%$'\n'*}
  if [[ $code != 2* ]]; then
    echo "        $method ${url%%\?*} -> HTTP $code: ${out:0:300}" >&2; return 1
  fi
  printf '%s' "$out"
}
json() { req "$1" "$2" -H 'Content-Type: application/json' --data "$3" "${@:4}"; }

ask() { # ask VAR "prompt" [secret]
  [ -n "${!1:-}" ] && return
  [ -t 0 ] || { echo "Set $1 in the environment (no terminal to ask on)."; exit 1; }
  if [ "${3:-}" = secret ]; then read -rsp "$2: " "$1"; echo; else read -rp "$2: " "$1"; fi
}

arr_key() { sed -nE 's#.*<ApiKey>(.*)</ApiKey>.*#\1#p' "config/$1/config.xml"; }
SONARR_KEY=$(arr_key sonarr)
RADARR_KEY=$(arr_key radarr)
PROWLARR_KEY=$(arr_key prowlarr)
QBIT_USER=${QBIT_USER:-admin}

# ------------------------------------------------------------------ qBittorrent
qbittorrent() {
  echo "qBittorrent"
  ask QBIT_PASS "qBittorrent password for $QBIT_USER" secret
  local r=(-b "$JAR/qbit" -c "$JAR/qbit" -H "Referer: $QBIT")
  local login
  login=$(req POST "$QBIT/api/v2/auth/login" "${r[@]}" \
    --data-urlencode "username=$QBIT_USER" --data-urlencode "password=$QBIT_PASS") || { bad "login"; return 1; }
  # Older qBittorrent says "Ok."; 5.x answers 204 with no body. Either way it sets a session cookie.
  { [ "$login" = "Ok." ] || [ -z "$login" ]; } && grep -q QBT_SID "$JAR/qbit" \
    || { bad "login refused: wrong qBittorrent password?"; return 1; }

  local cats cat
  cats=$(req GET "$QBIT/api/v2/torrents/categories" "${r[@]}") || { bad "read categories"; return 1; }
  for cat in tv movies; do
    local verb=createCategory
    jq -e --arg c "$cat" 'has($c)' <<<"$cats" >/dev/null && verb=editCategory
    req POST "$QBIT/api/v2/torrents/$verb" "${r[@]}" \
      --data-urlencode "category=$cat" --data-urlencode "savePath=/data/torrents/$cat" >/dev/null \
      || { bad "category $cat"; continue; }
  done
  cats=$(req GET "$QBIT/api/v2/torrents/categories" "${r[@]}")
  for cat in tv movies; do
    [ "$(jq -r --arg c "$cat" '.[$c].savePath' <<<"$cats")" = "/data/torrents/$cat" ] \
      && ok "category $cat -> /data/torrents/$cat" || bad "category $cat not saved"
  done

  req POST "$QBIT/api/v2/app/setPreferences" "${r[@]}" \
    --data-urlencode 'json={"bypass_local_auth":true}' >/dev/null || { bad "set preferences"; return 1; }
  local prefs
  prefs=$(req GET "$QBIT/api/v2/app/preferences" "${r[@]}")
  [ "$(jq -r .bypass_local_auth <<<"$prefs")" = true ] \
    && ok "bypass authentication for clients on localhost" || bad "localhost bypass not saved"
  ok "default save path is $(jq -r .save_path <<<"$prefs")"

  # Gluetun only hands over the forwarded port when it changes, and that hand-off fails
  # until the localhost bypass is on. Push the current port now, the same way Gluetun
  # does: from inside its network, with no login, which also proves the bypass works.
  local port iface
  port=$(docker exec gluetun cat /tmp/gluetun/forwarded_port 2>/dev/null | tr -dc 0-9)
  if [ -z "$port" ]; then
    ok "no VPN forwarded port yet (Gluetun will hand it over when it gets one)"
  else
    iface=$(docker exec gluetun sh -c 'ls /sys/class/net' | grep -E '^(tun|wg)' | head -1)
    docker exec gluetun wget -qO- --post-data \
      "json={\"listen_port\":$port,\"current_network_interface\":\"$iface\",\"random_port\":false,\"upnp\":false}" \
      http://127.0.0.1:8081/api/v2/app/setPreferences >/dev/null 2>&1 \
      || { bad "Gluetun couldn't reach qBittorrent without a login (is the bypass on?)"; return 1; }
    prefs=$(req GET "$QBIT/api/v2/app/preferences" "${r[@]}")
    [ "$(jq -r '"\(.listen_port) \(.current_network_interface)"' <<<"$prefs")" = "$port $iface" ] \
      && ok "listening on the VPN's forwarded port $port, bound to $iface" \
      || bad "forwarded port $port not taken"
  fi
}

# ------------------------------------------------------------- Sonarr / Radarr
# arr NAME URL KEY ROOT CATEGORY_FIELD CATEGORY
arr() {
  local name=$1 url=$2 key=$3 root=$4 catfield=$5 cat=$6
  local h=(-H "X-Api-Key: $key")
  echo "$name"
  ask QBIT_PASS "qBittorrent password for $QBIT_USER (for $name's download client)" secret

  if req GET "$url/api/v3/rootfolder" "${h[@]}" | jq -e --arg p "$root" 'any(.[]; .path==$p)' >/dev/null; then
    ok "root folder $root (already there)"
  else
    json POST "$url/api/v3/rootfolder" "{\"path\":\"$root\"}" "${h[@]}" >/dev/null \
      && ok "root folder $root" || bad "root folder $root"
  fi

  local mm
  mm=$(req GET "$url/api/v3/config/mediamanagement" "${h[@]}") || { bad "read media management"; return 1; }
  mm=$(json PUT "$url/api/v3/config/mediamanagement/$(jq .id <<<"$mm")" \
    "$(jq '.copyUsingHardlinks=true' <<<"$mm")" "${h[@]}") || { bad "turn on hardlinks"; return 1; }
  [ "$(jq .copyUsingHardlinks <<<"$mm")" = true ] && ok "use hardlinks instead of copy" || bad "hardlinks not saved"

  local schema existing body
  schema=$(req GET "$url/api/v3/downloadclient/schema" "${h[@]}") || { bad "read client schema"; return 1; }
  existing=$(req GET "$url/api/v3/downloadclient" "${h[@]}" | jq '[.[] | select(.implementation=="QBittorrent")][0].id // empty')
  body=$(jq --arg u "$QBIT_USER" --arg p "$QBIT_PASS" --arg cf "$catfield" --arg c "$cat" --arg id "$existing" '
    [.[] | select(.implementation=="QBittorrent")][0]
    | .name="qBittorrent" | .enable=true | .priority=1
    | (if $id != "" then .id=($id|tonumber) else del(.id) end)
    | .fields |= map(
        if   .name=="host"     then .value="gluetun"
        elif .name=="port"     then .value=8081
        elif .name=="useSsl"   then .value=false
        elif .name=="username" then .value=$u
        elif .name=="password" then .value=$p
        elif .name==$cf        then .value=$c
        else . end)' <<<"$schema")
  json POST "$url/api/v3/downloadclient/test" "$body" "${h[@]}" >/dev/null \
    && ok "qBittorrent connection test passed (gluetun:8081)" \
    || { bad "qBittorrent connection test failed"; return 1; }
  if [ -n "$existing" ]; then
    json PUT "$url/api/v3/downloadclient/$existing" "$body" "${h[@]}" >/dev/null
  else
    json POST "$url/api/v3/downloadclient" "$body" "${h[@]}" >/dev/null
  fi && ok "download client qBittorrent, category $cat" || bad "save download client"
}
sonarr() { arr Sonarr "$SONARR" "$SONARR_KEY" /data/media/tv     tvCategory    tv; }
radarr() { arr Radarr "$RADARR" "$RADARR_KEY" /data/media/movies movieCategory movies; }

# ---------------------------------------------------------------------- Prowlarr
prowlarr() {
  echo "Prowlarr"
  local h=(-H "X-Api-Key: $PROWLARR_KEY") schema apps app body id
  schema=$(req GET "$PROWLARR/api/v1/applications/schema" "${h[@]}") || { bad "read app schema"; return 1; }
  apps=$(req GET "$PROWLARR/api/v1/applications" "${h[@]}") || { bad "read apps"; return 1; }
  for app in "Sonarr http://sonarr:8989 $SONARR_KEY" "Radarr http://radarr:7878 $RADARR_KEY"; do
    set -- $app
    id=$(jq --arg i "$1" '[.[] | select(.implementation==$i)][0].id // empty' <<<"$apps")
    body=$(jq --arg i "$1" --arg url "$2" --arg key "$3" --arg id "$id" '
      [.[] | select(.implementation==$i)][0]
      | .name=$i | .syncLevel="fullSync"
      | (if $id != "" then .id=($id|tonumber) else del(.id) end)
      | .fields |= map(
          if   .name=="prowlarrUrl" then .value="http://prowlarr:9696"
          elif .name=="baseUrl"     then .value=$url
          elif .name=="apiKey"      then .value=$key
          else . end)' <<<"$schema")
    json POST "$PROWLARR/api/v1/applications/test" "$body" "${h[@]}" >/dev/null \
      || { bad "$1 connection test failed"; continue; }
    if [ -n "$id" ]; then
      json PUT "$PROWLARR/api/v1/applications/$id" "$body" "${h[@]}" >/dev/null
    else
      json POST "$PROWLARR/api/v1/applications" "$body" "${h[@]}" >/dev/null
    fi && ok "$1 at $2, full sync, connection tested" || bad "save $1"
  done
  ok "indexers: $(req GET "$PROWLARR/api/v1/indexer" "${h[@]}" | jq length) (left for you to add)"
}

# ------------------------------------------------------------------------ Bazarr
# Subtitle sites Bazarr searches. opensubtitlescom needs an account (OPENSUBTITLESCOM_USER
# and _PASS, only sent when set, never stored here); the rest need none. embeddedsubtitles
# uses English text subtitles already inside the video file.
BAZARR_PROVIDERS=(opensubtitlescom gestdown tvsubtitles yifysubtitles embeddedsubtitles)

# bz_task ID: start one of Bazarr's scheduled tasks and wait (up to 10 min) for it to finish.
bz_task() {
  req POST "$BAZARR/api/system/tasks" "${h[@]}" --data-urlencode "taskid=$1" >/dev/null || return 1
  local i
  for i in $(seq 1 120); do
    sleep 5
    req GET "$BAZARR/api/system/tasks?taskid=$1" "${h[@]}" | jq -e '.data[0].job_running' >/dev/null || return 0
  done
}

bazarr() {
  echo "Bazarr"
  local key h profiles english status
  key=$(awk '/^auth:/{s=1;next} /^[^ ]/{s=0} s && $1=="apikey:"{print $2}' config/bazarr/config/config.yaml | tr -d "'\"")
  [ -n "$key" ] || { bad "no API key in config/bazarr/config/config.yaml"; return 1; }
  h=(-H "X-API-KEY: $key")

  # The English profile, rebuilt every run so it always matches this script:
  #   1. English, hi False: "hearing-impaired not required". Bazarr scores normal subtitles
  #      above HI ones, so it takes normal when it can and HI when that's all there is.
  #   2. English forced: just the foreign-language lines (a film's alien or Spanish scenes).
  # Bazarr deletes any profile left out of what we send, so the others are sent back as-is.
  profiles=$(req GET "$BAZARR/api/system/languages/profiles" "${h[@]}") || { bad "read language profiles"; return 1; }
  profiles=$(jq -c '
    ((map(select(.name=="English"))[0].profileId) // ((map(.profileId) | max // 0) + 1)) as $id
    | map(select(.name != "English"))
    + [{profileId: $id, name: "English", cutoff: null,
        items: [{id: 1, language: "en", audio_exclude: "False", audio_only_include: "False",
                 hi: "False", forced: "False"},
                {id: 2, language: "en", audio_exclude: "False", audio_only_include: "False",
                 hi: "False", forced: "True"}],
        mustContain: [], mustNotContain: [], originalFormat: 0, tag: null}]' <<<"$profiles")
  english=$(jq '[.[] | select(.name=="English")][0].profileId' <<<"$profiles")

  local p providers=()
  for p in "${BAZARR_PROVIDERS[@]}"; do providers+=(--data-urlencode "settings-general-enabled_providers=$p"); done
  local login=()
  [ -n "${OPENSUBTITLESCOM_USER:-}" ] && [ -n "${OPENSUBTITLESCOM_PASS:-}" ] && login=(
    --data-urlencode "settings-opensubtitlescom-username=$OPENSUBTITLESCOM_USER"
    --data-urlencode "settings-opensubtitlescom-password=$OPENSUBTITLESCOM_PASS")

  req POST "$BAZARR/api/system/settings" "${h[@]}" \
    --data-urlencode "settings-general-use_sonarr=true" \
    --data-urlencode "settings-sonarr-ip=sonarr" \
    --data-urlencode "settings-sonarr-port=8989" \
    --data-urlencode "settings-sonarr-base_url=/" \
    --data-urlencode "settings-sonarr-ssl=false" \
    --data-urlencode "settings-sonarr-apikey=$SONARR_KEY" \
    --data-urlencode "settings-general-use_radarr=true" \
    --data-urlencode "settings-radarr-ip=radarr" \
    --data-urlencode "settings-radarr-port=7878" \
    --data-urlencode "settings-radarr-base_url=/" \
    --data-urlencode "settings-radarr-ssl=false" \
    --data-urlencode "settings-radarr-apikey=$RADARR_KEY" \
    --data-urlencode "languages-enabled=en" \
    --data-urlencode "languages-profiles=$profiles" \
    --data-urlencode "settings-general-serie_default_enabled=true" \
    --data-urlencode "settings-general-serie_default_profile=$english" \
    --data-urlencode "settings-general-movie_default_enabled=true" \
    --data-urlencode "settings-general-movie_default_profile=$english" \
    --data-urlencode "settings-general-ignore_pgs_subs=true" \
    --data-urlencode "settings-general-ignore_vobsub_subs=true" \
    "${providers[@]}" "${login[@]}" >/dev/null \
    || { bad "save settings"; return 1; }
  ok "English profile (id $english): normal subs, HI as fallback, forced; default for new shows and movies"
  ok "providers: ${BAZARR_PROVIDERS[*]}"
  if [ ${#login[@]} -gt 0 ]; then ok "OpenSubtitles.com login sent"
  else ok "OpenSubtitles.com login left as it is (set OPENSUBTITLESCOM_USER/_PASS to change it)"; fi
  # Image subtitles (PGS, VobSub) inside a file don't count as "has English", because
  # most TV apps can't draw them and Jellyfin has to burn them in, re-encoding the video.
  ok "embedded PGS/VobSub subtitles ignored, so a text .srt is fetched instead"

  # Bazarr reports the Sonarr/Radarr versions once it has reached them.
  local i
  for i in $(seq 1 15); do
    status=$(req GET "$BAZARR/api/system/status" "${h[@]}" 2>/dev/null) || true
    jq -e '.data.sonarr_version != "" and .data.radarr_version != ""' <<<"$status" >/dev/null 2>&1 && break
    sleep 2
  done
  local sv rv
  sv=$(jq -r '.data.sonarr_version // ""' <<<"$status" 2>/dev/null)
  rv=$(jq -r '.data.radarr_version // ""' <<<"$status" 2>/dev/null)
  [ -n "$sv" ] && ok "connected to Sonarr $sv at sonarr:8989" || { bad "Bazarr can't reach Sonarr"; return 1; }
  [ -n "$rv" ] && ok "connected to Radarr $rv at radarr:7878" || { bad "Bazarr can't reach Radarr"; return 1; }

  # Pull the full library in, then give everything the English profile. The default
  # profile only applies to shows and movies added after it was set.
  bz_task update_series && bz_task update_movies || { bad "sync from Sonarr/Radarr"; return 1; }
  local kind idf ids args n
  for kind in series movies; do
    [ $kind = series ] && idf=sonarrSeriesId || idf=radarrId
    ids=$(req GET "$BAZARR/api/$kind" "${h[@]}" | jq -r ".data[].$idf") || { bad "list $kind"; continue; }
    args=(); n=0
    for i in $ids; do
      args+=(--data-urlencode "$([ $kind = series ] && echo seriesid || echo radarrid)=$i"
             --data-urlencode "profileid=$english"); n=$((n+1))
    done
    if [ $n -gt 0 ]; then
      req POST "$BAZARR/api/$kind" "${h[@]}" "${args[@]}" >/dev/null || { bad "set profile on $kind"; continue; }
    fi
    ok "synced $n $kind, all on the English profile"
  done

  # Search now rather than waiting for the six-hourly run. Downloads keep going in the
  # background; Bazarr's History page shows them arrive.
  req POST "$BAZARR/api/system/tasks" "${h[@]}" --data-urlencode taskid=wanted_search_missing_subtitles_series >/dev/null &&
  req POST "$BAZARR/api/system/tasks" "${h[@]}" --data-urlencode taskid=wanted_search_missing_subtitles_movies >/dev/null \
    && ok "search for missing subtitles started (episodes and movies)" || bad "start missing-subtitles search"
}

# ---------------------------------------------------------------------- Jellyfin
jf_auth() { echo "MediaBrowser Client=\"netflixx-configure\", Device=\"stx-server\", DeviceId=\"netflixx-configure\", Version=\"1.0\"${1:+, Token=\"$1\"}"; }

# jf_signin: sign in as the Jellyfin admin; sets JF_H to the header for later calls.
jf_signin() {
  local token
  token=$(json POST "$JELLYFIN/Users/AuthenticateByName" \
    "$(jq -n --arg u "$JELLYFIN_USER" --arg p "$JELLYFIN_PASS" '{Username:$u, Pw:$p}')" \
    -H "Authorization: $(jf_auth)" | jq -r .AccessToken) || { bad "sign in as $JELLYFIN_USER"; return 1; }
  JF_H=(-H "Authorization: $(jf_auth "$token")")
}

jellyfin() {
  echo "Jellyfin"
  ask JELLYFIN_USER "Jellyfin admin username"
  ask JELLYFIN_PASS "Jellyfin admin password" secret
  local done_ creds h
  done_=$(req GET "$JELLYFIN/System/Info/Public" | jq -r .StartupWizardCompleted) || { bad "not answering"; return 1; }
  creds=$(jq -n --arg n "$JELLYFIN_USER" --arg p "$JELLYFIN_PASS" '{Name:$n, Password:$p}')
  if [ "$done_" != true ]; then
    json POST "$JELLYFIN/Startup/Configuration" \
      '{"UICulture":"en-US","MetadataCountryCode":"US","PreferredMetadataLanguage":"en"}' >/dev/null &&
    req GET "$JELLYFIN/Startup/User" >/dev/null &&
    json POST "$JELLYFIN/Startup/User" "$creds" >/dev/null &&
    json POST "$JELLYFIN/Startup/RemoteAccess" '{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}' >/dev/null &&
    req POST "$JELLYFIN/Startup/Complete" >/dev/null || { bad "startup wizard"; return 1; }
    ok "startup wizard finished, admin $JELLYFIN_USER created"
  else
    ok "startup wizard was already finished"
  fi

  jf_signin || return 1
  h=("${JF_H[@]}")

  local folders lib name type path
  folders=$(req GET "$JELLYFIN/Library/VirtualFolders" "${h[@]}") || { bad "read libraries"; return 1; }
  for lib in "Movies movies /data/media/movies" "Shows tvshows /data/media/tv"; do
    read -r name type path <<<"$lib"
    if jq -e --arg p "$path" 'any(.[]; .Locations | index($p))' <<<"$folders" >/dev/null; then
      ok "library $name -> $path (already there)"; continue
    fi
    json POST "$JELLYFIN/Library/VirtualFolders?name=$name&collectionType=$type&refreshLibrary=true" \
      "{\"LibraryOptions\":{\"PathInfos\":[{\"Path\":\"$path\"}]}}" "${h[@]}" >/dev/null \
      && ok "library $name -> $path" || bad "library $name"
  done

  # The Intel render node, found the same way check.sh does.
  local node intel="" enc
  for node in /sys/class/drm/renderD*; do
    [ "$(cat "$node/device/vendor" 2>/dev/null)" = 0x8086 ] && intel="/dev/dri/$(basename "$node")"
  done
  [ -n "$intel" ] || { bad "no Intel render node on this machine"; return 1; }
  enc=$(req GET "$JELLYFIN/System/Configuration/encoding" "${h[@]}") || { bad "read transcoding"; return 1; }
  enc=$(jq --arg d "$intel" '.HardwareAccelerationType="qsv" | .QsvDevice=$d
        | .HardwareDecodingCodecs=["h264","hevc","vp9"]' <<<"$enc")
  json POST "$JELLYFIN/System/Configuration/encoding" "$enc" "${h[@]}" >/dev/null || { bad "save transcoding"; return 1; }
  enc=$(req GET "$JELLYFIN/System/Configuration/encoding" "${h[@]}")
  if [ "$(jq -r '[.HardwareAccelerationType, .QsvDevice, (.HardwareDecodingCodecs|sort|join(","))] | join(" ")' <<<"$enc")" \
       = "qsv $intel h264,hevc,vp9" ]; then
    ok "Intel QuickSync on $intel, hardware decoding H264, HEVC, VP9 (not AV1)"
  else
    bad "transcoding settings didn't stick"
  fi
  req POST "$JELLYFIN/Sessions/Logout" "${h[@]}" >/dev/null || true
}

# ------------------------------------------------------------- Intro Skipper
# Finds intros, recaps, credits and previews by comparing the audio of episodes in a
# season, and saves them as Jellyfin "media segments" that the TV app can skip.
# Repository URL from the project's README; it answers each Jellyfin with the builds made
# for that version (10.11.x gets the 1.10.11.x line).
INTRO_SKIPPER_REPO=https://intro-skipper.org/manifest.json
INTRO_SKIPPER_NAME="Intro Skipper"

jf_wait() { # jf_wait: wait up to 3 min for Jellyfin to answer again after a restart
  local i
  sleep 10
  for i in $(seq 1 36); do
    req GET "$JELLYFIN/System/Info/Public" >/dev/null 2>&1 && return 0
    sleep 5
  done
  return 1
}

introskipper() {
  echo "Intro Skipper"
  ask JELLYFIN_USER "Jellyfin admin username"
  ask JELLYFIN_PASS "Jellyfin admin password" secret
  jf_signin || return 1
  local h=("${JF_H[@]}") repos ver abi pkg pick plugins

  ver=$(req GET "$JELLYFIN/System/Info/Public" | jq -r .Version) || { bad "not answering"; return 1; }
  abi=$(cut -d. -f1-2 <<<"$ver")   # 10.11.3 -> 10.11

  # 1. Plugin repository, added next to whatever is there already.
  repos=$(req GET "$JELLYFIN/Repositories" "${h[@]}") || { bad "read repositories"; return 1; }
  if jq -e --arg u "$INTRO_SKIPPER_REPO" 'any(.[]; .Url==$u)' <<<"$repos" >/dev/null; then
    ok "repository $INTRO_SKIPPER_REPO (already there)"
  else
    json POST "$JELLYFIN/Repositories" \
      "$(jq -c --arg u "$INTRO_SKIPPER_REPO" '. + [{Name:"Intro Skipper", Url:$u, Enabled:true}]' <<<"$repos")" \
      "${h[@]}" >/dev/null && ok "repository $INTRO_SKIPPER_REPO" || { bad "add repository"; return 1; }
  fi

  # 2. Install the newest build made for this Jellyfin (targetAbi 10.11.x), unless it's in.
  plugins=$(req GET "$JELLYFIN/Plugins" "${h[@]}") || { bad "read plugins"; return 1; }
  if jq -e --arg n "$INTRO_SKIPPER_NAME" 'any(.[]; .Name==$n)' <<<"$plugins" >/dev/null; then
    ok "plugin installed: $(jq -r --arg n "$INTRO_SKIPPER_NAME" '.[] | select(.Name==$n) | "\(.Version), \(.Status)"' <<<"$plugins")"
  else
    pkg=$(req GET "$JELLYFIN/Packages" "${h[@]}") || { bad "read plugin catalogue"; return 1; }
    pick=$(jq -c --arg n "$INTRO_SKIPPER_NAME" --arg abi "$abi." '
      [.[] | select(.name==$n)][0] as $p | $p.versions
      | map(select(.targetAbi | startswith($abi)))
      | sort_by(.version | split(".") | map(tonumber)) | last
      | if . then {guid: $p.guid, version, repositoryUrl} else empty end' <<<"$pkg")
    [ -n "$pick" ] || { bad "no $INTRO_SKIPPER_NAME build for Jellyfin $abi in the catalogue"; return 1; }
    req POST "$JELLYFIN/Packages/Installed/$(jq -rn --arg n "$INTRO_SKIPPER_NAME" '$n|@uri')?$(jq -r '
        "assemblyGuid=\(.guid)&version=\(.version)&repositoryUrl=\(.repositoryUrl|@uri)"' <<<"$pick")" \
      "${h[@]}" >/dev/null || { bad "install $INTRO_SKIPPER_NAME"; return 1; }
    ok "installing $INTRO_SKIPPER_NAME $(jq -r .version <<<"$pick") for Jellyfin $ver"
    local i
    for i in $(seq 1 30); do   # it downloads in the background; wait for it to land
      sleep 2
      req GET "$JELLYFIN/Plugins" "${h[@]}" | jq -e --arg n "$INTRO_SKIPPER_NAME" 'any(.[]; .Name==$n)' >/dev/null && break
    done
    req POST "$JELLYFIN/System/Restart" "${h[@]}" >/dev/null || { bad "restart Jellyfin"; return 1; }
    jf_wait || { bad "Jellyfin didn't come back after the restart"; return 1; }
    jf_signin || return 1; h=("${JF_H[@]}")
    plugins=$(req GET "$JELLYFIN/Plugins" "${h[@]}")
    [ "$(jq -r --arg n "$INTRO_SKIPPER_NAME" '.[] | select(.Name==$n) | .Status' <<<"$plugins")" = Active ] \
      && ok "Jellyfin restarted, plugin active" || { bad "plugin not active after restart (Dashboard > Plugins)"; return 1; }
  fi

  # 3. Only the TV library. It has no library list of its own; Jellyfin's per-library
  #    "media segment providers" setting decides. 10.11 matches a provider by its id,
  #    newer versions by its name, so both go in. The id is Jellyfin's GetProviderId:
  #    MD5 of the lower-case name as UTF-16, read as a .NET Guid (not a plain md5sum).
  local folders movies opts pid=b0338b450421c081992860f1d02f261f
  folders=$(req GET "$JELLYFIN/Library/VirtualFolders" "${h[@]}") || { bad "read libraries"; return 1; }
  movies=$(jq -c '[.[] | select(.CollectionType=="movies")][]' <<<"$folders")
  while IFS= read -r lib; do
    [ -n "$lib" ] || continue
    opts=$(jq -c --arg n "$INTRO_SKIPPER_NAME" --arg pid "$pid" '{Id: .ItemId, LibraryOptions: (.LibraryOptions
      | .DisabledMediaSegmentProviders = (((.DisabledMediaSegmentProviders // []) + [$n, $pid]) | unique))}' <<<"$lib")
    json POST "$JELLYFIN/Library/VirtualFolders/LibraryOptions" "$opts" "${h[@]}" >/dev/null \
      && ok "off for the $(jq -r .Name <<<"$lib") library (TV only)" || bad "turn off for $(jq -r .Name <<<"$lib")"
  done <<<"$movies"

  # 4. Run the detection now; afterwards it runs on its own for new episodes. A whole
  #    library takes a while (it reads each episode's audio), so this doesn't wait.
  local task
  task=$(req GET "$JELLYFIN/ScheduledTasks" "${h[@]}" | jq -r '.[] | select(.Key=="IntroSkipperDetectSegmentsTask") | .Id')
  [ -n "$task" ] || { bad "detection task not found"; return 1; }
  req POST "$JELLYFIN/ScheduledTasks/Running/$task" "${h[@]}" >/dev/null \
    && ok "detection started (Dashboard > Scheduled Tasks > Detect and Analyze Media Segments)" \
    || bad "start detection"
  req POST "$JELLYFIN/Sessions/Logout" "${h[@]}" >/dev/null || true
}

# ------------------------------------------------------------------------- Seerr
seerr() {
  echo "Seerr"
  local key h ip
  key=$(jq -r .main.apiKey config/seerr/settings.json)
  ip=$(jq -r .jellyfin.ip config/seerr/settings.json)
  h=(-H "X-Api-Key: $key")

  if [ -z "$ip" ]; then
    ask JELLYFIN_USER "Jellyfin admin username"
    ask JELLYFIN_PASS "Jellyfin admin password" secret
    json POST "$SEERR/api/v1/auth/jellyfin" "$(jq -n --arg u "$JELLYFIN_USER" --arg p "$JELLYFIN_PASS" \
      '{username:$u, password:$p, hostname:"jellyfin", port:8096, useSsl:false, urlBase:"", email:"", serverType:2}')" \
      -c "$JAR/seerr" >/dev/null || { bad "sign in with Jellyfin at http://jellyfin:8096"; return 1; }
    ok "signed in with Jellyfin at http://jellyfin:8096 as $JELLYFIN_USER (Seerr admin)"
  else
    ok "Jellyfin already connected at $ip"
  fi

  local libs id
  libs=$(req POST "$SEERR/api/v1/settings/jellyfin/library/sync" "${h[@]}") || { bad "sync Jellyfin libraries"; return 1; }
  for id in $(jq -r '.[] | select(.type=="movie" or .type=="show") | .id' <<<"$libs"); do
    json PUT "$SEERR/api/v1/settings/jellyfin/library/$id" '{"enabled":true}' "${h[@]}" >/dev/null || bad "enable library $id"
  done
  ok "libraries enabled: $(req GET "$SEERR/api/v1/settings/jellyfin/library" "${h[@]}" | jq -r '[.[] | select(.enabled) | .name] | join(", ")')"

  seerr_arr Sonarr sonarr 8989 "$SONARR_KEY" /data/media/tv
  seerr_arr Radarr radarr 7878 "$RADARR_KEY" /data/media/movies

  local init
  init=$(req POST "$SEERR/api/v1/settings/initialize" "${h[@]}" | jq -r .initialized)
  [ "$init" = true ] && ok "setup marked finished" || bad "couldn't mark setup finished"
}

# seerr_arr NAME HOST PORT KEY ROOT  (uses h from seerr)
seerr_arr() {
  local name=$1 host=$2 port=$3 key=$4 root=$5 path=${2}
  local conn test profile body
  if req GET "$SEERR/api/v1/settings/$path" "${h[@]}" | jq -e --arg h "$host" 'any(.[]; .hostname==$h)' >/dev/null; then
    ok "$name already added"; return 0
  fi
  conn=$(jq -n --arg h "$host" --argjson p "$port" --arg k "$key" '{hostname:$h, port:$p, apiKey:$k, useSsl:false, baseUrl:""}')
  test=$(json POST "$SEERR/api/v1/settings/$path/test" "$conn" "${h[@]}") || { bad "$name connection test failed"; return 1; }
  jq -e --arg r "$root" 'any(.rootFolders[]; .path==$r)' <<<"$test" >/dev/null || { bad "$name has no root folder $root"; return 1; }
  # HD-1080p if it exists, else the first quality profile.
  profile=$(jq -c '.profiles | (map(select(.name=="HD-1080p")) + .)[0] | {id, name}' <<<"$test")
  body=$(jq --arg n "$name" --arg r "$root" --argjson pr "$profile" --arg ext "http://stx-server:$port" '. + {
      name:$n, activeProfileId:$pr.id, activeProfileName:$pr.name, activeDirectory:$r,
      tags:[], is4k:false, isDefault:true, externalUrl:$ext, syncEnabled:true, preventSearch:false,
      tagRequests:false}
    + (if $n=="Sonarr" then {activeAnimeProfileId:$pr.id, activeAnimeProfileName:$pr.name,
         activeAnimeDirectory:$r, animeTags:[], enableSeasonFolders:true,
         seriesType:"standard", animeSeriesType:"anime", monitorNewItems:"all"}
       else {minimumAvailability:"released"} end)' <<<"$conn")
  json POST "$SEERR/api/v1/settings/$path" "$body" "${h[@]}" >/dev/null \
    && ok "$name at http://$host:$port, profile $(jq -r .name <<<"$profile"), folder $root" || bad "save $name"
}

# ---------------------------------------------------------------------------------
steps=("$@")
[ ${#steps[@]} -eq 0 ] && steps=(qbittorrent sonarr radarr prowlarr bazarr jellyfin introskipper seerr)
for s in "${steps[@]}"; do
  case "$s" in
    qbittorrent|sonarr|radarr|prowlarr|bazarr|jellyfin|introskipper|seerr) "$s" || failed=1 ;;
    *) echo "Unknown step: $s"; failed=1 ;;
  esac
done

echo
[ "$failed" = 0 ] && echo "All connected." || echo "Something didn't take; see FAIL above."
exit "$failed"
