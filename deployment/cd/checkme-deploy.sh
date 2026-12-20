#!/usr/bin/env bash

set -euo pipefail

if [[ -r /etc/checkme/deploy.env ]]; then
    set -a
    . /etc/checkme/deploy.env
    set +a
fi

REPO="${REPO:-}"
APP_DIR="${APP_DIR:-/opt/checkme}"
SERVICE="${SERVICE:-checkme}"
KEEP_RELEASES="${KEEP_RELEASES:-5}"
GITHUB_API="${GITHUB_API:-https://api.github.com}"
HEALTH_PORT="${HEALTH_PORT:-}"
HEALTH_PATH="${HEALTH_PATH:-/health}"
HEALTH_CHECK_ATTEMPTS="${HEALTH_CHECK_ATTEMPTS:-60}"

MARKER_NAME=".deployed"
CURRENT_LINK="$APP_DIR/current"
RELEASES_DIR="$APP_DIR/releases"

FORCE=0
for arg in "$@"; do
    case "$arg" in
        --force)
            FORCE=1
            ;;
        -h|--help)
            cat <<'USAGE'
Usage: checkme-deploy.sh [--force]

  --force   переразвернуть последний релиз даже если он уже развёрнут

Переменные окружения (обычно в /etc/checkme/deploy.env):
  REPO                    owner/repo на GitHub (обязательно)
  APP_DIR                 каталог приложения (по умолчанию /opt/checkme)
  SERVICE                 имя systemd-сервиса (по умолчанию checkme)
  KEEP_RELEASES           сколько последних успешных релизов хранить (по умолчанию 5)
  GITHUB_TOKEN            токен для приватного репозитория (необязательно)
  HEALTH_PORT             порт health-check (по умолчанию берётся из app.properties)
  HEALTH_PATH             путь health-check (по умолчанию /health)
  HEALTH_CHECK_ATTEMPTS   сколько раз * 2 секунды ждать старта (по умолчанию 60)
USAGE
            exit 0
            ;;
        *)
            echo "Unknown argument: $arg" >&2
            exit 2
            ;;
    esac
done

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

die() {
    log "ERROR: $*" >&2
    exit 1
}

[[ -n "$REPO" ]] || die "REPO is not set (see /etc/checkme/deploy.env)"
[[ -d "$APP_DIR" ]] || die "APP_DIR $APP_DIR does not exist"
[[ -d "$RELEASES_DIR" ]] || die "Releases directory $RELEASES_DIR does not exist"
[[ "$HEALTH_CHECK_ATTEMPTS" =~ ^[1-9][0-9]*$ ]] || die "HEALTH_CHECK_ATTEMPTS must be a positive number"
[[ "$HEALTH_PATH" == /* ]] || die "HEALTH_PATH must start with /"

for cmd in curl jq tar unzip sha256sum flock systemctl awk; do
    command -v "$cmd" >/dev/null 2>&1 || die "$cmd is not installed"
done

if [[ -z "$HEALTH_PORT" && -f "$APP_DIR/run/app.properties" ]]; then
    HEALTH_PORT="$(sed -n \
        's/^[[:space:]]*web\.port[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' \
        "$APP_DIR/run/app.properties" | tail -n 1)"
fi
HEALTH_PORT="${HEALTH_PORT:-9999}"
[[ "$HEALTH_PORT" =~ ^[1-9][0-9]*$ ]] && (( HEALTH_PORT >= 1 && HEALTH_PORT <= 65535 )) \
    || die "HEALTH_PORT must be a TCP port number"

TMP_DIR="$(mktemp -d)"
TMP_RELEASE=""
CURL_AUTH_CONFIG=""

cleanup() {
    rm -rf -- "$TMP_DIR" 2>/dev/null || true
    if [[ -n "$TMP_RELEASE" && -d "$TMP_RELEASE" ]]; then
        rm -rf -- "$TMP_RELEASE" 2>/dev/null || true
    fi
    if [[ -n "$CURL_AUTH_CONFIG" ]]; then
        rm -f -- "$CURL_AUTH_CONFIG" 2>/dev/null || true
    fi
}
trap cleanup EXIT

exec 9>"$APP_DIR/.deploy.lock"
if ! flock -n 9; then
    log "Another deployment is already running; exiting."
    exit 0
fi

find "$RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d -name '.staging.*' \
    -exec rm -rf -- {} + 2>/dev/null || true

if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    [[ "$GITHUB_TOKEN" =~ ^[A-Za-z0-9_]+$ ]] || die "GITHUB_TOKEN contains unexpected characters"
    CURL_AUTH_CONFIG="$TMP_DIR/curl-auth.conf"
    (umask 077; printf 'header = "Authorization: Bearer %s"\n' "$GITHUB_TOKEN" > "$CURL_AUTH_CONFIG")
fi

curl_gh() {
    if [[ -n "$CURL_AUTH_CONFIG" ]]; then
        curl --config "$CURL_AUTH_CONFIG" "$@"
    else
        curl "$@"
    fi
}

release_tag() {
    local dir="$1" tag=""
    if [[ -f "$dir/VERSION" ]]; then
        tag="$(sed -n 's/^tag=//p' "$dir/VERSION" | head -n 1)"
    fi
    if [[ -z "$tag" ]]; then
        tag="$(basename "$dir")"
    fi
    printf '%s' "$tag"
}

find_previous_verified_dir() {
    local exclude="${1:-}" line dir newest=""
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        dir="${line#* }"
        [[ "$dir" == "$exclude" ]] && continue
        newest="$dir"
        break
    done < <(
        find "$RELEASES_DIR" -mindepth 2 -maxdepth 2 -type f -name "$MARKER_NAME" \
            -printf '%T@ %h\n' 2>/dev/null | sort -nr
    )
    printf '%s\n' "$newest"
}

LAST_HEALTH_CODE=""

http_health() {
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
        "http://127.0.0.1:${HEALTH_PORT}${HEALTH_PATH}" || true)"
    LAST_HEALTH_CODE="$code"
    [[ "$code" =~ ^2[0-9][0-9]$ ]]
}

wait_for_health() {
    local attempt
    LAST_HEALTH_CODE="000"
    for ((attempt = 1; attempt <= HEALTH_CHECK_ATTEMPTS; attempt++)); do
        if systemctl is-active --quiet "$SERVICE" && http_health; then
            return 0
        fi
        if (( attempt < HEALTH_CHECK_ATTEMPTS )); then
            sleep 2
        fi
    done
    log "Health check failed: http://127.0.0.1:${HEALTH_PORT}${HEALTH_PATH} (last HTTP ${LAST_HEALTH_CODE:-000})"
    return 1
}

switch_current() {
    local target="$1"
    ln -sfn "$target" "$APP_DIR/.current.new"
    mv -Tf "$APP_DIR/.current.new" "$CURRENT_LINK"
}

write_marker() {
    local dir="$1" tag="$2"
    printf 'tag=%s\ndeployed_at=%s\n' "$tag" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$dir/$MARKER_NAME"
}

validate_archive() {
    local archive="$1"
    local listing="$TMP_DIR/archive.list"
    if ! tar -tzf "$archive" > "$listing"; then
        die "Cannot list archive $archive"
    fi
    if grep -Eq '(^|/)\.\.(/|$)|^/' "$listing"; then
        die "Archive contains unsafe paths"
    fi
    if ! tar -tvzf "$archive" \
        | awk 'substr($1, 1, 1) !~ /^[d-]$/ { bad = 1 } END { exit bad ? 1 : 0 }'; then
        die "Archive contains unsupported entry types (symlinks, devices, etc.)"
    fi
}

cleanup_old_releases() {
    local current_real="$1" line old kept=1
    while IFS= read -r -d '' old; do
        log "Removing stale staging directory $(basename "$old")"
        rm -rf -- "$old" || log "Could not remove $(basename "$old")"
    done < <(find "$RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d -name '.staging.*' -print0 2>/dev/null)

    if [[ ! "$KEEP_RELEASES" =~ ^[0-9]+$ ]] || (( KEEP_RELEASES < 1 )); then
        return 0
    fi

    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        old="${line#* }"
        [[ "$old" == "$current_real" ]] && continue
        if [[ ! -f "$old/$MARKER_NAME" ]]; then
            log "Removing unverified release $(basename "$old")"
            rm -rf -- "$old" || log "Could not remove $(basename "$old")"
            continue
        fi
        if (( kept < KEEP_RELEASES )); then
            kept=$((kept + 1))
        else
            log "Removing old release $(basename "$old")"
            rm -rf -- "$old" || log "Could not remove $(basename "$old")"
        fi
    done < <(
        find "$RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d ! -name '.staging.*' \
            -printf '%T@ %p\n' 2>/dev/null | sort -nr
    )
}

log "Fetching latest release for ${REPO}"
RELEASE_JSON="$TMP_DIR/release.json"

if ! curl_gh -fsSL --retry 3 --retry-delay 5 \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "${GITHUB_API}/repos/${REPO}/releases/latest" \
    -o "$RELEASE_JSON"; then
    die "Cannot fetch the latest release. Check REPO, network and GITHUB_TOKEN (for private repos)."
fi

TAG="$(jq -r '.tag_name // empty' "$RELEASE_JSON")"
[[ -n "$TAG" ]] || die "The latest release has no tag_name"

[[ "$TAG" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "Unsafe tag name: $TAG"
[[ "$TAG" != *".."* ]] || die "Unsafe tag name: $TAG"

CURRENT_DIR=""
CURRENT_TAG=""
if [[ -L "$CURRENT_LINK" ]]; then
    resolved="$(readlink -f "$CURRENT_LINK" 2>/dev/null || true)"
    if [[ -n "$resolved" && -d "$resolved" ]]; then
        CURRENT_DIR="$resolved"
        CURRENT_TAG="$(release_tag "$CURRENT_DIR")"
    fi
fi

CURRENT_VERIFIED=0
if [[ -n "$CURRENT_DIR" && -f "$CURRENT_DIR/$MARKER_NAME" ]]; then
    CURRENT_VERIFIED=1
fi

if [[ "$FORCE" -ne 1 && "$CURRENT_VERIFIED" -eq 1 && "$CURRENT_TAG" == "$TAG" ]]; then
    if systemctl is-active --quiet "$SERVICE" && http_health; then
        log "Already running ${TAG} and service is healthy; nothing to do."
        exit 0
    fi
    log "Release ${TAG} is deployed but service is not healthy; trying to restart."
    if systemctl restart "$SERVICE" && wait_for_health; then
        log "Service restored on ${TAG}."
        exit 0
    fi

    PREVIOUS_DIR="$(find_previous_verified_dir "$CURRENT_DIR")"
    if [[ -n "$PREVIOUS_DIR" ]]; then
        log "Rolling back to $(basename "$PREVIOUS_DIR")"
        switch_current "$PREVIOUS_DIR"
        if systemctl restart "$SERVICE" && wait_for_health; then
            log "Rollback succeeded."
        else
            log "Rollback failed."
        fi
    fi
    die "Release ${TAG} is unhealthy."
fi

PREVIOUS_DIR=""
if [[ "$CURRENT_VERIFIED" -eq 1 && -n "$CURRENT_DIR" ]]; then
    PREVIOUS_DIR="$CURRENT_DIR"
else
    PREVIOUS_DIR="$(find_previous_verified_dir "${CURRENT_DIR:-}")"
fi

ASSET_NAME="checkme-${TAG}.tar.gz"
CHECKSUM_NAME="${ASSET_NAME}.sha256"

ASSET_URL="$(jq -r --arg name "$ASSET_NAME" \
    '.assets[]? | select(.name == $name) | .url' "$RELEASE_JSON")"
CHECKSUM_URL="$(jq -r --arg name "$CHECKSUM_NAME" \
    '.assets[]? | select(.name == $name) | .url' "$RELEASE_JSON")"

[[ -n "$ASSET_URL" && "$ASSET_URL" != "null" ]] || die "Release ${TAG} has no asset ${ASSET_NAME}"
[[ -n "$CHECKSUM_URL" && "$CHECKSUM_URL" != "null" ]] || die "Release ${TAG} has no asset ${CHECKSUM_NAME}"

log "Downloading ${TAG}"
if ! curl_gh -fsSL --retry 3 --retry-delay 5 \
    -H "Accept: application/octet-stream" \
    "$ASSET_URL" -o "$TMP_DIR/$ASSET_NAME"; then
    die "Cannot download ${ASSET_NAME}"
fi
if ! curl_gh -fsSL --retry 3 --retry-delay 5 \
    -H "Accept: application/octet-stream" \
    "$CHECKSUM_URL" -o "$TMP_DIR/$CHECKSUM_NAME"; then
    die "Cannot download ${CHECKSUM_NAME}"
fi

log "Verifying checksum"
(cd "$TMP_DIR" && sha256sum -c "$CHECKSUM_NAME") || die "Checksum verification failed"

validate_archive "$TMP_DIR/$ASSET_NAME"

TMP_RELEASE="$(mktemp -d "$RELEASES_DIR/.staging.XXXXXX")"
chmod 755 "$TMP_RELEASE"

log "Unpacking into $(basename "$TMP_RELEASE")"
tar -xzf "$TMP_DIR/$ASSET_NAME" -C "$TMP_RELEASE" --no-same-owner --no-same-permissions
rm -f -- "$TMP_RELEASE/$MARKER_NAME"

[[ -s "$TMP_RELEASE/server/checkme-all.jar" ]] || die "Archive does not contain server/checkme-all.jar"
[[ -s "$TMP_RELEASE/client/index.html" ]] || die "Archive does not contain client/index.html"

unzip -p "$TMP_RELEASE/server/checkme-all.jar" META-INF/MANIFEST.MF 2>/dev/null \
    | grep -F 'Main-Class: checkme.ServerKt' >/dev/null \
    || die "The jar has no Main-Class: checkme.ServerKt"

NEW_DIR="$RELEASES_DIR/$TAG"
if [[ -e "$NEW_DIR" || -L "$NEW_DIR" ]]; then
    NEW_DIR="$RELEASES_DIR/${TAG}-$(date -u +%Y%m%dT%H%M%SZ)-$$"
fi
[[ ! -e "$NEW_DIR" && ! -L "$NEW_DIR" ]] || die "Release directory already exists: $NEW_DIR"

mv "$TMP_RELEASE" "$NEW_DIR"
TMP_RELEASE=""

log "Switching current -> $(basename "$NEW_DIR")"
switch_current "$NEW_DIR"

log "Restarting $SERVICE"
HEALTHY=0
if systemctl restart "$SERVICE" && wait_for_health; then
    HEALTHY=1
else
    log "Deployment health check failed"
fi

if [[ "$HEALTHY" -eq 1 ]]; then
    write_marker "$NEW_DIR" "$TAG"
    log "Deployed ${TAG} successfully"
    cleanup_old_releases "$NEW_DIR"
    log "Done."
    exit 0
fi

if [[ -n "$PREVIOUS_DIR" && -d "$PREVIOUS_DIR" && -f "$PREVIOUS_DIR/$MARKER_NAME" ]]; then
    log "Rolling back to $(basename "$PREVIOUS_DIR")"
    switch_current "$PREVIOUS_DIR"
    if systemctl restart "$SERVICE" && wait_for_health; then
        log "Rollback succeeded"
    else
        log "Rollback failed"
    fi
else
    log "No previous verified release to roll back to; removing current and stopping $SERVICE"
    if [[ -L "$CURRENT_LINK" ]]; then
        rm -f -- "$CURRENT_LINK"
    fi
    systemctl stop "$SERVICE" || log "Could not stop $SERVICE"
fi

rm -rf -- "$NEW_DIR" || log "Could not remove failed release $(basename "$NEW_DIR")"
die "Deployment of ${TAG} failed"
