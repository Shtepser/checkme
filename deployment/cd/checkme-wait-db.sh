#!/usr/bin/env bash

set -euo pipefail

CONFIG="${DB_WAIT_CONFIG:-app.properties}"
TIMEOUT="${DB_WAIT_TIMEOUT:-120}"

if ! [[ "$TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
    echo "DB wait: DB_WAIT_TIMEOUT must be a positive number" >&2
    exit 1
fi

prop_get() {
    local key="$1" escaped
    escaped="${key//./\\.}"
    sed -n "s/^[[:space:]]*${escaped}[[:space:]]*=[[:space:]]*//p" "$CONFIG" 2>/dev/null \
        | sed -e 's/[[:space:]]*$//' -e '/^$/d' \
        | tail -n 1
}

is_tcp_up() {
    local host="$1" port="$2"
    timeout 2 bash -c 'exec 3<>/dev/tcp/"$1"/"$2"' _ "$host" "$port" >/dev/null 2>&1
}

wait_for() {
    local name="$1" host="$2" port="$3" deadline="$4" target="$2"
    if [[ "$target" == "localhost" ]]; then
        target="127.0.0.1"
    fi
    while (( SECONDS < deadline )); do
        if is_tcp_up "$target" "$port"; then
            return 0
        fi
        sleep 2
    done
    printf 'DB wait: %s (%s:%s) is unavailable after %s s\n' \
        "$name" "$host" "$port" "$TIMEOUT" >&2
    return 1
}

if [[ ! -f "$CONFIG" ]]; then
    echo "DB wait: config file $CONFIG not found" >&2
    exit 1
fi

PG_HOST="$(prop_get db.host)"
PG_HOST="${PG_HOST:-127.0.0.1}"
PG_PORT="$(prop_get db.port)"
PG_PORT="${PG_PORT:-5432}"
MY_HOST="$(prop_get check_db.host)"
MY_HOST="${MY_HOST:-127.0.0.1}"
MY_PORT="$(prop_get check_db.port)"
MY_PORT="${MY_PORT:-3306}"

if ! [[ "$PG_PORT" =~ ^[0-9]+$ ]] || ! [[ "$MY_PORT" =~ ^[0-9]+$ ]]; then
    echo "DB wait: invalid database port in $CONFIG" >&2
    exit 1
fi

DEADLINE=$((SECONDS + TIMEOUT))
wait_for "PostgreSQL" "$PG_HOST" "$PG_PORT" "$DEADLINE"
wait_for "MariaDB" "$MY_HOST" "$MY_PORT" "$DEADLINE"
