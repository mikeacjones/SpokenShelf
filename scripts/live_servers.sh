#!/bin/bash
# Two throwaway Audiobookshelf servers with different libraries, the first
# with single sign-on, for the live tests and multi-account work by hand.
#
#   scripts/live_servers.sh run <command> [args...]
#
# Starts them on free ports, runs the command with the
# TEST_RUNNER_SPOKENSHELF_LIVE* variables pointing at them, and removes
# them with all their data when it ends, however it ends. The exit status
# is the command's. `scripts/live_servers.sh run bash` gives a shell.
# Needs Docker, curl, jq and macOS's tar (it reads mtree file lists).
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
AUDIO="${LIVE_SERVERS_AUDIO:-$REPO/SpokenShelf/Demo/Fixtures/Audio}"
# Pinned: the app's tests were written against what this version answers.
IMAGE="${LIVE_SERVERS_IMAGE:-ghcr.io/advplyr/audiobookshelf:2.38.0}"
PASSWORD="${LIVE_SERVERS_PASSWORD:-spokenshelf-test}"

if [ "${1:-}" != run ] || [ $# -lt 2 ]; then
  sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 2
fi
shift

for tool in docker jq curl; do
  command -v "$tool" >/dev/null || { echo "Needs $tool" >&2; exit 1; }
done
docker info >/dev/null 2>&1 || { echo "Docker is not running" >&2; exit 1; }

# shellcheck source=scripts/throwaway_containers.sh
. "$REPO/scripts/throwaway_containers.sh"
trap end_run EXIT

name() { echo "spokenshelf-live-$$-$1"; }

# A book a line: its server; its folder, which the server reads as
# Author/Title or Author/Series/"N - Title"; its number of files; its tags;
# its genres. A book seeded without genres has none: the server reads them
# only from an audio file's genre tag, and the clip has none.
# One title is on both servers. A's Sherlock Holmes is six files and over
# ten minutes long: the live tests want a book with three or more files
# and one longer than ten minutes. Every file is the demo library's
# public-domain Pride and Prejudice clip (SpokenShelf/Demo/SOURCES.md); the
# other titles are test data, not credits. Every cover is the app's icon.
BOOKS='a|Jane Austen/Pride and Prejudice|1|Classics,Romance,Book Club|Classics,Romance
a|Arthur Conan Doyle/Sherlock Holmes/1 - A Study in Scarlet|1||Mystery
a|Arthur Conan Doyle/Sherlock Holmes/3 - The Adventures of Sherlock Holmes|6|Classics,Mystery|Mystery,Short Stories
b|Jane Austen/Emma|1|Classics,Romance|Classics,Romance
b|Jane Austen/Persuasion|1||
b|Arthur Conan Doyle/Sherlock Holmes/3 - The Adventures of Sherlock Holmes|2|Mystery,Short Stories|Mystery'
clip=demo-audio-pride-and-prejudice.m4a

for s in a b; do
  # The sign-in rate limit (40 requests per 10 minutes by default) is
  # lifted: test runs sign in far more often than a person does.
  docker create --name "$(name $s)" --label "$RUN" -p 127.0.0.1::80 \
    -e RATE_LIMIT_AUTH_MAX=0 "$IMAGE" >/dev/null
  # The books as an mtree file list (a space written \040), from which tar
  # makes an archive of the repository's files under their names in the
  # library, straight into the container: nothing is staged on this Mac.
  { echo '#mtree'; echo '/set type=file mode=0644'
    grep "^$s|" <<<"$BOOKS" | while IFS='|' read -r _ dir files _; do
      echo "audiobooks/$dir/cover.png|$REPO/SpokenShelf/Assets.xcassets/AppIcon.appiconset/icon-1024.png"
      for n in $(seq -f %02g "$files"); do echo "audiobooks/$dir/$n - $clip|$AUDIO/$clip"; done
    done
  } | sed '/^audiobooks/s/ /\\040/g; s/|/ contents=/' | tar -cf - @- | docker cp - "$(name $s):/"
done
# Server A's single sign-on provider. It signs whoever asks in as its one
# user, with no page to fill in, so a test can follow the redirects where
# a person would use the browser. Its keys live only in the container.
SSO_USER=sso-listener
docker create --name "$(name sso)" --label "$RUN" -p 127.0.0.1::8080 -e JSON_CONFIG="$(jq -cn --arg u "$SSO_USER" \
  '{interactiveLogin: false, tokenCallbacks: [{issuerId: "sso", requestMappings: [{requestParam: "grant_type", match: "*",
    claims: {sub: $u, preferred_username: $u, email: "\($u)@example.com", email_verified: true}}]}]}')" \
  ghcr.io/navikt/mock-oauth2-server:7.0.2 >/dev/null
docker start "$(name a)" "$(name b)" "$(name sso)" >/dev/null
URL_A="http://$(docker port "$(name a)" 80/tcp | head -1)"
URL_B="http://$(docker port "$(name b)" 80/tcp | head -1)"
URL_SSO="http://$(docker port "$(name sso)" 8080/tcp | head -1)/sso"

# As root on server A, $base, with token $t.
user() { # name [JSON fields to add, each after a comma]
  # A new user is inactive, and cannot sign in, unless asked for otherwise.
  curl -fsS -X POST "$base/api/users" -H "Authorization: Bearer $t" -H 'Content-Type: application/json' \
    -d "{\"username\":\"$1\",\"password\":\"$PASSWORD\",\"isActive\":true${2:-}}" >/dev/null
}

setup() { # address library-name server
  local base=$1 t lib items total=0 deadline=$((SECONDS + 60))
  until curl -fsS "$base/status" >/dev/null 2>&1; do
    [ $SECONDS -lt $deadline ] || { echo "No server answered at $base" >&2; exit 1; }
    sleep 0.2
  done
  curl -fsS -X POST "$base/init" -H 'Content-Type: application/json' \
    -d "{\"newRoot\":{\"username\":\"root\",\"password\":\"$PASSWORD\"}}" >/dev/null
  t=$(curl -fsS -X POST "$base/login" -H 'Content-Type: application/json' -H 'x-return-tokens: true' \
    -d "{\"username\":\"root\",\"password\":\"$PASSWORD\"}" | jq -r '.user.accessToken // .user.token')
  lib=$(curl -fsS -X POST "$base/api/libraries" -H "Authorization: Bearer $t" -H 'Content-Type: application/json' \
    -d "{\"name\":\"$2\",\"folders\":[{\"fullPath\":\"/audiobooks\"}],\"mediaType\":\"book\",\"provider\":\"audible\"}" | jq -r .id)
  curl -fsS -X POST "$base/api/libraries/$lib/scan" -H "Authorization: Bearer $t" >/dev/null
  until [ "$total" -ge 3 ]; do
    [ $SECONDS -lt $deadline ] || { echo "$base lists $total books, expected 3" >&2; exit 1; }
    sleep 0.2
    # Counted from the list: a paged request's "total" is cached by the
    # server, so one asked for mid-scan can stay short for good.
    items=$(curl -fsS "$base/api/libraries/$lib/items" -H "Authorization: Bearer $t")
    total=$(jq -r ".results | length" <<<"$items")
  done
  grep "^$3|" <<<"$BOOKS" | while IFS='|' read -r _ dir _ tags genres; do
    [ -n "$tags$genres" ] || continue
    title=${dir##*/}; title=${title#* - }
    id=$(jq -r --arg title "$title" '.results[] | select(.media.metadata.title == $title) | .id' <<<"$items")
    [ -n "$id" ] || { echo "Server $3 ($base) has no book titled \"$title\" to label" >&2; exit 1; }
    curl -fsS -X PATCH "$base/api/items/$id/media" \
      -H "Authorization: Bearer $t" -H 'Content-Type: application/json' \
      -d "$(jq -cn --arg t "$tags" --arg g "$genres" '{tags: ($t / ","), metadata: {genres: ($g / ",")}}')" >/dev/null
  done
  [ "$3" = a ] || return 0
  user reader
  # May edit, but sees only the books tagged Classics.
  user limited ',"permissions":{"update":true,"accessAllTags":false},"itemTagsSelected":["Classics"]'
  # The browser reaches the provider at its published address, the server
  # through Docker's name for this Mac. The provider names its issuer
  # after the address it is asked at, which for tokens is the server's.
  local inside=${URL_SSO/127.0.0.1/host.docker.internal}
  curl -fsS -X PATCH "$base/api/auth-settings" -H "Authorization: Bearer $t" -H 'Content-Type: application/json' \
    -d "$(jq -cn --arg in "$inside" --arg out "$URL_SSO" '{authActiveAuthMethods: ["local", "openid"],
      authOpenIDIssuerURL: $in, authOpenIDAuthorizationURL: "\($out)/authorize", authOpenIDTokenURL: "\($in)/token",
      authOpenIDUserInfoURL: "\($in)/userinfo", authOpenIDJwksURL: "\($in)/jwks",
      authOpenIDClientID: "spokenshelf", authOpenIDClientSecret: "spokenshelf-test", authOpenIDAutoRegister: true,
      authOpenIDSubfolderForRedirectURLs: "", authOpenIDMobileRedirectURIs: ["spokenshelf://oauth"]}')" >/dev/null
  # Signing in fetches the provider's keys, so it must be answering.
  until curl -fsS "$URL_SSO/.well-known/openid-configuration" >/dev/null 2>&1; do
    [ $SECONDS -lt $deadline ] || { echo "No sign-on provider answered at $URL_SSO" >&2; exit 1; }
    sleep 0.2
  done
}
setup "$URL_A" "Shelf A" a & A=$!
setup "$URL_B" "Shelf B" b & B=$!
wait $A; wait $B

export TEST_RUNNER_SPOKENSHELF_LIVE_URL="$URL_A"
export TEST_RUNNER_SPOKENSHELF_LIVE_USER=root
export TEST_RUNNER_SPOKENSHELF_LIVE_PASS="$PASSWORD"
export TEST_RUNNER_SPOKENSHELF_LIVE_USER2=reader
export TEST_RUNNER_SPOKENSHELF_LIVE_PASS2="$PASSWORD"
export TEST_RUNNER_SPOKENSHELF_LIVE_USER3=limited
export TEST_RUNNER_SPOKENSHELF_LIVE_PASS3="$PASSWORD"
export TEST_RUNNER_SPOKENSHELF_LIVE_SSO_USER="$SSO_USER"
export TEST_RUNNER_SPOKENSHELF_LIVE2_URL="$URL_B"
export TEST_RUNNER_SPOKENSHELF_LIVE2_USER=root
export TEST_RUNNER_SPOKENSHELF_LIVE2_PASS="$PASSWORD"
echo "Server A: $URL_A (root, reader, limited; single sign-on as $SSO_USER at $URL_SSO)  Server B: $URL_B (root)  password $PASSWORD" >&2
"$@"
