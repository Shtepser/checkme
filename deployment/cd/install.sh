#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="/etc/checkme"
SERVICE_NAME="checkme"
APP_USER="checkme"
DEFAULT_APP_DIR="/opt/checkme"
PG_IMAGE="postgres:18.1"
MARIADB_IMAGE="mariadb:11"

# Values filled in by the prompts.
APP_DIR=""
REPO=""
GITHUB_TOKEN=""
WEB_PORT=""
DEPLOY_TIME="02:00"
DEPLOY_TZ="Europe/Moscow"

PG_HOST=""
PG_PORT=""
PG_BASE=""
PG_USER=""
PG_PASS=""
MY_HOST=""
MY_PORT=""
MY_USER=""
MY_PASS=""

PG_CONTAINER=""
PG_VOLUME=""
MARIADB_CONTAINER=""
MARIADB_VOLUME=""

ADMIN_PASS=""
ADMIN_GENERATED=0
AUTH_SECRET=""
AUTH_SALT=""
AUTH_SEED=""

JAVA_BIN=""
LATEST_TAG=""
RELEASE_OK=0

# Values from an existing installation.
OLD_APP=""
OLD_DEPLOY=""
OLD_REPO=""
OLD_TOKEN=""
OLD_DEPLOY_TIME=""
OLD_DEPLOY_TZ=""
OLD_WEB_PORT=""
OLD_PG_HOST=""
OLD_PG_PORT=""
OLD_PG_BASE=""
OLD_PG_USER=""
OLD_PG_PASS=""
OLD_MY_HOST=""
OLD_MY_PORT=""
OLD_MY_USER=""
OLD_MY_PASS=""
OLD_PG_CONTAINER=""
OLD_PG_VOLUME=""
OLD_MARIADB_CONTAINER=""
OLD_MARIADB_VOLUME=""
OLD_ADMIN_PASS=""
OLD_AUTH_SECRET=""
OLD_AUTH_SALT=""
OLD_AUTH_SEED=""

TMP_DIR=""
BACKUP_DIR=""

say() { printf '%s\n' "$*"; }
step() { printf '\n=== %s ===\n' "$*"; }
warn() { printf 'ВНИМАНИЕ: %s\n' "$*" >&2; }
die() { printf '\nОШИБКА: %s\n' "$*" >&2; exit 1; }

cleanup_temp() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

ask() {
    local prompt="$1" default="${2:-}" answer
    if [[ -n "$default" ]]; then
        printf '%s [%s]: ' "$prompt" "$default" >&2
    else
        printf '%s: ' "$prompt" >&2
    fi
    if ! IFS= read -r answer; then
        printf '\n' >&2
        die "Установка прервана."
    fi
    trim "${answer:-$default}"
}

ask_secret() {
    local prompt="$1" default="${2:-}" answer
    if [[ -n "$default" ]]; then
        printf '%s [оставить прежний]: ' "$prompt" >&2
    else
        printf '%s: ' "$prompt" >&2
    fi
    if ! IFS= read -r -s answer; then
        printf '\n' >&2
        die "Установка прервана."
    fi
    printf '\n' >&2
    trim "${answer:-$default}"
}

confirm() {
    local prompt="$1" default="${2:-n}" hint answer
    case "$default" in
        y|Y) hint="[Y/n]" ;;
        *) hint="[y/N]" ;;
    esac
    printf '%s %s: ' "$prompt" "$hint" >&2
    if ! IFS= read -r answer; then
        printf '\n' >&2
        die "Установка прервана."
    fi
    answer="${answer:-$default}"
    [[ "$answer" =~ ^[YyДд] ]]
}

validate_prop_value() {
    local v="$1"
    if [[ -z "$v" ]]; then
        warn "Значение не может быть пустым."
        return 1
    fi
    if [[ "$v" =~ [[:cntrl:]\\] ]]; then
        warn "Значение не должно содержать управляющие символы (переводы строк, табуляцию) и обратный слэш."
        return 1
    fi
    return 0
}

ask_port() {
    local prompt="$1" default="${2:-}" value
    while :; do
        value=$(ask "$prompt" "$default")
        if [[ "$value" =~ ^[0-9]+$ ]] && (( value >= 1 && value <= 65535 )); then
            printf '%s\n' "$value"
            return 0
        fi
        warn "Нужно число от 1 до 65535."
    done
}

ask_host() {
    local prompt="$1" default="${2:-}" value
    while :; do
        value=$(ask "$prompt" "$default")
        if [[ "$value" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$ ]]; then
            printf '%s\n' "$value"
            return 0
        fi
        warn "Некорректный адрес хоста. Пример: 127.0.0.1"
    done
}

ask_identifier() {
    local prompt="$1" default="${2:-}" value
    while :; do
        value=$(ask "$prompt" "$default")
        if [[ "$value" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]]; then
            printf '%s\n' "$value"
            return 0
        fi
        warn "Допустимы латинские буквы, цифры, '_' и '-', первый символ — буква или '_'."
    done
}

ask_container_name() {
    local prompt="$1" default="${2:-}" value
    while :; do
        value=$(ask "$prompt" "$default")
        if [[ "$value" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
            printf '%s\n' "$value"
            return 0
        fi
        warn "Имя контейнера: латинские буквы, цифры, '.', '_', '-'; начинается с буквы или цифры."
    done
}

ask_volume_name() {
    local prompt="$1" default="${2:-}" value
    while :; do
        value=$(ask "$prompt" "$default")
        if [[ "$value" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
            printf '%s\n' "$value"
            return 0
        fi
        warn "Имя volume: латинские буквы, цифры, '.', '_', '-'; начинается с буквы или цифры."
    done
}

ask_secret_required() {
    local prompt="$1" default="${2:-}" value
    while :; do
        value=$(ask_secret "$prompt" "$default")
        if validate_prop_value "$value"; then
            printf '%s\n' "$value"
            return 0
        fi
    done
}

add_word() {
    local list="$1" word="$2"
    case " $list " in
        *" $word "*) printf '%s' "$list" ;;
        *)
            if [[ -n "$list" ]]; then
                printf '%s %s' "$list" "$word"
            else
                printf '%s' "$word"
            fi
            ;;
    esac
}

prop_get() {
    local file="$1" key="$2" esc
    [[ -f "$file" ]] || return 0
    esc="${key//./\\.}"
    grep -E "^[[:space:]]*${esc}[[:space:]]*=" "$file" 2>/dev/null \
        | tail -n 1 \
        | cut -d= -f2- \
        | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
        || true
}

env_get() {
    local file="$1" key="$2"
    [[ -f "$file" ]] || return 0
    sed -n "s/^${key}=//p" "$file" 2>/dev/null | tail -n 1 || true
}

gen_secret() {
    local value=""
    if command -v openssl >/dev/null 2>&1; then
        value="$(openssl rand -hex 24)"
    else
        value="$(head -c 24 /dev/urandom 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n' || true)"
    fi
    if [[ -z "$value" ]]; then
        die "Не удалось сгенерировать секрет."
    fi
    printf '%s\n' "$value"
}

normalize_repo() {
    local r
    r="$(trim "${1:-}")"
    r="${r#https://github.com/}"
    r="${r#http://github.com/}"
    r="${r#git@github.com:}"
    r="${r#ssh://git@github.com/}"
    r="${r%.git}"
    r="${r%/}"
    if [[ "$r" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
        printf '%s\n' "$r"
        return 0
    fi
    return 1
}

detect_repo_from_git() {
    command -v git >/dev/null 2>&1 || return 0
    local url repo
    url=$(git -C "$SCRIPT_DIR/../.." remote get-url origin 2>/dev/null || true)
    [[ -n "$url" ]] || return 0
    repo=$(normalize_repo "$url" || true)
    if [[ -n "$repo" ]]; then
        printf '%s\n' "$repo"
    fi
    return 0
}

# Environment checks.

require_source_files() {
    local f
    for f in checkme-deploy.sh checkme-wait-db.sh checkme.service checkme-deploy.service checkme-deploy.timer; do
        [[ -f "$SCRIPT_DIR/$f" ]] || die "Рядом с install.sh нет файла $f. Запускайте установщик из каталога deployment/cd."
    done
}

check_root_and_systemd() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        die "Запустите установщик от root: sudo bash $0"
    fi
    if [[ ! -d /run/systemd/system ]]; then
        die "systemd не обнаружен или не запущен. Установщик рассчитан на Linux с systemd."
    fi
    command -v systemctl >/dev/null 2>&1 || die "Команда systemctl не найдена."
}

java_major() {
    local bin="$1" line
    if [[ ! -x "$bin" ]]; then
        printf '0\n'
        return 0
    fi
    line="$("$bin" -version 2>&1 | sed -n '1p' || true)"
    if [[ "$line" =~ version\ \"([0-9]+) ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}"
    else
        printf '0\n'
    fi
}

find_java21() {
    local cand jmaj
    if command -v java >/dev/null 2>&1; then
        cand="$(command -v java)"
        jmaj="$(java_major "$cand")"
        if [[ "$jmaj" =~ ^[0-9]+$ ]] && (( jmaj >= 21 )); then
            printf '%s\n' "$cand"
            return 0
        fi
    fi
    if [[ -n "${JAVA_HOME:-}" && -x "$JAVA_HOME/bin/java" ]]; then
        jmaj="$(java_major "$JAVA_HOME/bin/java")"
        if [[ "$jmaj" =~ ^[0-9]+$ ]] && (( jmaj >= 21 )); then
            printf '%s\n' "$JAVA_HOME/bin/java"
            return 0
        fi
    fi
    for cand in \
        /usr/lib/jvm/*/bin/java \
        /usr/lib/jvm/*/*/bin/java \
        /usr/lib64/jvm/*/bin/java \
        /usr/java/*/bin/java \
        /opt/java/*/bin/java \
        /opt/*/bin/java \
        /opt/*jdk*/bin/java; do
        [[ -x "$cand" ]] || continue
        jmaj="$(java_major "$cand")"
        if [[ "$jmaj" =~ ^[0-9]+$ ]] && (( jmaj >= 21 )); then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

tool_present() {
    local t="$1"
    if [[ "$t" == "mysql" ]]; then
        command -v mysql >/dev/null 2>&1 || command -v mariadb >/dev/null 2>&1
    else
        command -v "$t" >/dev/null 2>&1
    fi
}

detect_pm() {
    local p
    for p in apt-get dnf yum zypper pacman apk; do
        if command -v "$p" >/dev/null 2>&1; then
            printf '%s\n' "$p"
            return 0
        fi
    done
    return 1
}

package_for() {
    local pm="$1" tool="$2"
    case "$pm:$tool" in
        *:java)
            case "$pm" in
                apt-get) printf 'openjdk-21-jre-headless\n' ;;
                dnf|yum) printf 'java-21-openjdk-headless\n' ;;
                zypper) printf 'java-21-openjdk\n' ;;
                pacman) printf 'jre21-openjdk\n' ;;
                apk) printf 'openjdk21-jre\n' ;;
            esac
            ;;
        *:mysql)
            case "$pm" in
                apt-get) printf 'mariadb-client\n' ;;
                dnf|yum) printf 'mariadb\n' ;;
                zypper) printf 'mariadb-client\n' ;;
                pacman) printf 'mariadb-clients\n' ;;
                apk) printf 'mariadb-client\n' ;;
            esac
            ;;
        *:python3) printf 'python3\n' ;;
        *:curl) printf 'curl\n' ;;
        *:jq) printf 'jq\n' ;;
        *:tar) printf 'tar\n' ;;
        *:unzip) printf 'unzip\n' ;;
        *:sha256sum|*:timeout) printf 'coreutils\n' ;;
        *:flock) printf 'util-linux\n' ;;
        *) return 0 ;;
    esac
}

run_pkg_install() {
    local pm="$1" pkgs="$2"
    local -a args
    read -r -a args <<< "$pkgs"
    case "$pm" in
        apt-get)
            DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
            DEBIAN_FRONTEND=noninteractive apt-get install -y "${args[@]}"
            ;;
        dnf|yum)
            "$pm" install -y "${args[@]}"
            ;;
        zypper)
            zypper --non-interactive install "${args[@]}"
            ;;
        pacman)
            pacman -Sy --noconfirm "${args[@]}"
            ;;
        apk)
            apk add --no-cache "${args[@]}"
            ;;
        *)
            return 1
            ;;
    esac
}

ensure_mysql_alias() {
    if command -v mysql >/dev/null 2>&1; then
        return 0
    fi
    if command -v mariadb >/dev/null 2>&1; then
        install -d -m 755 /usr/local/bin
        ln -sf "$(command -v mariadb)" /usr/local/bin/mysql
        say "Создана ссылка /usr/local/bin/mysql -> $(command -v mariadb) (код проверок вызывает mysql)."
    fi
}

check_dependencies() {
    local c tool missing="" pm pkg pkgs="" jmaj
    for c in install useradd groupadd awk sed grep mktemp chown chmod tr head ln rm cat date od; do
        command -v "$c" >/dev/null 2>&1 || die "Не найдена базовая команда $c."
    done

    for tool in curl jq tar unzip sha256sum flock python3 mysql timeout; do
        tool_present "$tool" || missing="${missing:+$missing }$tool"
    done

    JAVA_BIN="$(find_java21 || true)"
    if [[ -z "$JAVA_BIN" ]]; then
        if command -v java >/dev/null 2>&1; then
            jmaj="$(java_major "$(command -v java)")"
            say "Найдена Java $jmaj, но нужна версия 21 или новее."
        else
            say "Java не найдена."
        fi
        missing="${missing:+$missing }java"
    fi

    if [[ -n "$missing" ]]; then
        say "Не хватает инструментов: $missing"
        pm="$(detect_pm || true)"
        if [[ -z "$pm" ]]; then
            die "Не удалось определить пакетный менеджер. Установите вручную: $missing и Java 21, затем запустите установщик снова."
        fi
        for tool in $missing; do
            pkg="$(package_for "$pm" "$tool" || true)"
            if [[ -z "$pkg" ]]; then
                die "Не знаю имя пакета для '$tool' в $pm. Установите его вручную и запустите установщик снова."
            fi
            pkgs="$(add_word "$pkgs" "$pkg")"
        done
        say "Пакетный менеджер: $pm. Будут установлены: $pkgs"
        if ! confirm "Установить недостающие пакеты сейчас?" y; then
            die "Установите вручную: $pkgs и Java 21, затем запустите установщик снова."
        fi
        if ! run_pkg_install "$pm" "$pkgs"; then
            die "Не удалось установить пакеты. Установите вручную: $pkgs и Java 21, затем повторите."
        fi
        say "Пакеты установлены."
    fi

    ensure_mysql_alias

    for tool in curl jq tar unzip sha256sum flock python3; do
        command -v "$tool" >/dev/null 2>&1 || die "После установки всё ещё нет команды $tool."
    done
    tool_present mysql || die "Не найден клиент mysql/mariadb (нужен для SQL-проверок)."
    command -v timeout >/dev/null 2>&1 || die "Не найдена команда timeout."

    JAVA_BIN="$(find_java21 || true)"
    if [[ -z "$JAVA_BIN" ]]; then
        die "Java 21 не найдена. Установите JDK/JRE 21 вручную (например, Temurin 21) и запустите установщик снова."
    fi
    if [[ ! "$JAVA_BIN" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
        die "Путь к Java содержит необычные символы: $JAVA_BIN. Установите Java 21 в стандартный каталог."
    fi
    say "Java: $JAVA_BIN"
}

# Network checks.

check_tcp() {
    local host="$1" port="$2"
    if [[ "$host" == "localhost" ]]; then
        host="127.0.0.1"
    fi
    timeout 3 bash -c "exec 3<>/dev/tcp/${host}/${port}" >/dev/null 2>&1
}

port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        if ss -ltnH 2>/dev/null | awk '{print $4}' | grep -E "[:.]${port}$" >/dev/null; then
            return 0
        fi
        return 1
    fi
    timeout 1 bash -c "exec 3<>/dev/tcp/127.0.0.1/${port}" >/dev/null 2>&1
}

github_api() {
    local path="$1" out="$2" code cfg=""
    local -a curl_args=(
        -sS -o "$out" -w '%{http_code}'
        -H 'Accept: application/vnd.github+json'
        -H 'X-GitHub-Api-Version: 2022-11-28'
    )
    if [[ -n "${GITHUB_TOKEN:-}" ]]; then
        if [[ -n "${TMP_DIR:-}" ]]; then
            cfg="$TMP_DIR/github-curl-auth.conf"
        else
            cfg="$(mktemp)"
        fi
        (umask 077; printf 'header = "Authorization: Bearer %s"\n' "$GITHUB_TOKEN" > "$cfg")
        curl_args+=(--config "$cfg")
    fi
    code=$(curl "${curl_args[@]}" "https://api.github.com/${path}" 2>/dev/null || true)
    if [[ -n "$cfg" ]]; then
        rm -f "$cfg"
    fi
    printf '%s\n' "${code:-000}"
}

wait_for_pg() {
    local name="$1" user="$2" db="$3" i
    for ((i = 1; i <= 60; i++)); do
        if docker exec "$name" pg_isready -U "$user" -d "$db" >/dev/null 2>&1; then
            return 0
        fi
        sleep 2
    done
    return 1
}

wait_for_tcp() {
    local host="$1" port="$2" i
    for ((i = 1; i <= 60; i++)); do
        if check_tcp "$host" "$port"; then
            return 0
        fi
        sleep 2
    done
    return 1
}

# Installation directory.

validate_app_dir() {
    local d
    d="$(trim "$1")"
    if [[ -z "$d" ]]; then
        warn "Путь не может быть пустым."
        return 1
    fi
    if [[ "$d" != /* ]]; then
        warn "Путь должен быть абсолютным и начинаться с /."
        return 1
    fi
    if [[ "$d" == "/" ]]; then
        warn "Нельзя устанавливать прямо в /."
        return 1
    fi
    d="${d%/}"
    if [[ ! "$d" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
        warn "В пути допустимы только латинские буквы, цифры, '.', '_', '-' и '/'."
        return 1
    fi
    if [[ "$d" == *"/.."* || "$d" == *"/./"* ]]; then
        warn "Путь не должен содержать '..' или '/./'."
        return 1
    fi
    case "$d" in
        /bin|/sbin|/lib|/lib64|/usr|/usr/*|/etc|/etc/*|/boot|/boot/*|/dev|/dev/*|\
        /proc|/proc/*|/sys|/sys/*|/run|/run/*|/tmp|/tmp/*|/var|/var/lib|/var/opt|\
        /home|/root|/root/*|/opt|/srv|/mnt|/media)
            warn "Нельзя устанавливать в $d — выберите подкаталог, например /opt/checkme."
            return 1
            ;;
    esac
    APP_DIR="$d"
    return 0
}

choose_app_dir() {
    local ans
    while :; do
        ans=$(ask "Каталог установки" "$DEFAULT_APP_DIR")
        if validate_app_dir "$ans"; then
            break
        fi
    done
    say "Каталог установки: $APP_DIR"
}

init_existing_fields() {
    OLD_APP=""
    if [[ -f "$APP_DIR/run/app.properties" ]]; then
        OLD_APP="$APP_DIR/run/app.properties"
    fi
    OLD_DEPLOY=""
    if [[ -f "$CONFIG_DIR/deploy.env" ]]; then
        OLD_DEPLOY="$CONFIG_DIR/deploy.env"
    fi

    OLD_REPO="$(env_get "$OLD_DEPLOY" REPO)"
    OLD_TOKEN="$(env_get "$OLD_DEPLOY" GITHUB_TOKEN)"
    OLD_DEPLOY_TIME="$(env_get "$OLD_DEPLOY" DEPLOY_TIME)"
    OLD_DEPLOY_TZ="$(env_get "$OLD_DEPLOY" DEPLOY_TZ)"
    OLD_PG_CONTAINER="$(env_get "$OLD_DEPLOY" PG_CONTAINER)"
    OLD_PG_VOLUME="$(env_get "$OLD_DEPLOY" PG_VOLUME)"
    OLD_MARIADB_CONTAINER="$(env_get "$OLD_DEPLOY" MARIADB_CONTAINER)"
    OLD_MARIADB_VOLUME="$(env_get "$OLD_DEPLOY" MARIADB_VOLUME)"

    OLD_WEB_PORT="$(prop_get "$OLD_APP" web.port)"
    OLD_PG_HOST="$(prop_get "$OLD_APP" db.host)"
    OLD_PG_PORT="$(prop_get "$OLD_APP" db.port)"
    OLD_PG_BASE="$(prop_get "$OLD_APP" db.base)"
    OLD_PG_USER="$(prop_get "$OLD_APP" db.user)"
    OLD_PG_PASS="$(prop_get "$OLD_APP" db.password)"
    OLD_MY_HOST="$(prop_get "$OLD_APP" check_db.host)"
    OLD_MY_PORT="$(prop_get "$OLD_APP" check_db.port)"
    OLD_MY_USER="$(prop_get "$OLD_APP" check_db.user)"
    OLD_MY_PASS="$(prop_get "$OLD_APP" check_db.password)"
    OLD_ADMIN_PASS="$(prop_get "$OLD_APP" auth.generalPass)"
    OLD_AUTH_SECRET="$(prop_get "$OLD_APP" auth.secret)"
    OLD_AUTH_SALT="$(prop_get "$OLD_APP" auth.salt)"
    OLD_AUTH_SEED="$(prop_get "$OLD_APP" auth.seed)"

    if [[ -n "$OLD_APP" ]]; then
        say "Найдена существующая установка в $APP_DIR: текущие значения предложены по умолчанию."
    fi
}

# GitHub.

choose_repo_auth() {
    local raw def code cand
    def="${OLD_REPO:-}"
    if [[ -z "$def" ]]; then
        def="$(detect_repo_from_git || true)"
    fi
    while :; do
        raw=$(ask "GitHub-репозиторий (owner/repo или ссылка)" "$def")
        REPO="$(normalize_repo "$raw" || true)"
        if [[ -n "$REPO" ]]; then
            break
        fi
        warn "Ожидается owner/repo или ссылка вида https://github.com/owner/repo."
    done
    say "Репозиторий: $REPO"
    if [[ -z "$OLD_REPO" ]]; then
        say "Релизы создаются workflow Release после успешного CI в ветке master."
    fi

    while :; do
        cand=$(ask_secret "Токен GitHub (Enter — оставить прежний, если есть)" "${OLD_TOKEN:-}")
        cand="$(printf '%s' "$cand" | tr -d '[:space:]')"
        if [[ -n "$cand" && ! "$cand" =~ ^[A-Za-z0-9_]+$ ]]; then
            warn "Токен должен состоять из латинских букв, цифр и символа '_'."
            continue
        fi
        GITHUB_TOKEN="$cand"
        code=$(github_api "repos/$REPO" "$TMP_DIR/repo.json")
        case "$code" in
            200)
                break
                ;;
            401)
                warn "GitHub отклонил токен (HTTP 401). Проверьте, что токен действителен и не истёк."
                ;;
            403)
                warn "Доступ запрещён (HTTP 403). Проверьте права токена: для приватного репозитория нужно Contents: read."
                ;;
            404)
                if [[ -z "$GITHUB_TOKEN" ]]; then
                    warn "Репозиторий не найден. Если он приватный, без токена доступа не будет."
                else
                    warn "Репозиторий не найден или у токена нет к нему доступа (HTTP 404)."
                fi
                ;;
            000)
                die "Не удалось связаться с api.github.com. Проверьте доступ в интернет и прокси."
                ;;
            *)
                warn "Неожиданный ответ GitHub: HTTP $code."
                ;;
        esac
    done
    say "Доступ к репозиторию проверен."

    code=$(github_api "repos/$REPO/releases/latest" "$TMP_DIR/release.json")
    case "$code" in
        200)
            LATEST_TAG="$(jq -r '.tag_name // empty' "$TMP_DIR/release.json" 2>/dev/null || true)"
            if [[ -n "$LATEST_TAG" ]]; then
                RELEASE_OK=1
                say "Последний релиз: $LATEST_TAG"
            else
                warn "GitHub вернул релиз без tag_name."
            fi
            ;;
        404)
            say "Опубликованных релизов пока нет. CI должен опубликовать первый релиз после зелёного пайплайна."
            ;;
        *)
            warn "Не удалось проверить релизы (HTTP $code)."
            ;;
    esac
}

# Port and schedule.

choose_web_port() {
    local def value
    def="${OLD_WEB_PORT:-9999}"
    while :; do
        value=$(ask_port "Порт приложения (TCP)" "$def")
        if port_in_use "$value"; then
            if [[ -n "$OLD_WEB_PORT" && "$value" == "$OLD_WEB_PORT" ]] \
                && systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
                say "Порт $value занят текущей установкой $SERVICE_NAME — это нормально."
            else
                warn "Порт $value уже занят на этом сервере."
                if ! confirm "Использовать его всё равно?" n; then
                    def="$value"
                    continue
                fi
            fi
        fi
        WEB_PORT="$value"
        break
    done
}

choose_deploy_time() {
    local value def_time def_tz
    def_time="${OLD_DEPLOY_TIME:-02:00}"
    if [[ ! "$def_time" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
        def_time="02:00"
    fi
    while :; do
        value=$(ask "Время ежедневного деплоя (ЧЧ:ММ)" "$def_time")
        if [[ "$value" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
            DEPLOY_TIME="$value"
            break
        fi
        warn "Неверный формат времени. Пример: 02:00"
    done

    def_tz="${OLD_DEPLOY_TZ:-Europe/Moscow}"
    if [[ ! "$def_tz" =~ ^[A-Za-z0-9_+./-]+$ ]] \
        || [[ -d /usr/share/zoneinfo && ! -f "/usr/share/zoneinfo/$def_tz" ]]; then
        def_tz="Europe/Moscow"
    fi
    while :; do
        value=$(ask "Часовой пояс (IANA, например Europe/Moscow)" "$def_tz")
        if [[ "$value" =~ ^[A-Za-z0-9_+./-]+$ ]] \
            && [[ -f "/usr/share/zoneinfo/$value" || ! -d /usr/share/zoneinfo ]]; then
            DEPLOY_TZ="$value"
            break
        fi
        warn "Часовой пояс '$value' не найден в /usr/share/zoneinfo."
    done
    say "Деплой: ежедневно в $DEPLOY_TIME ($DEPLOY_TZ)."
}

# Database setup and verification.

configure_existing_db() {
    local confirmed
    PG_CONTAINER=""
    PG_VOLUME=""
    MARIADB_CONTAINER=""
    MARIADB_VOLUME=""

    PG_HOST=$(ask_host "PostgreSQL: хост" "${OLD_PG_HOST:-127.0.0.1}")
    PG_PORT=$(ask_port "PostgreSQL: порт" "${OLD_PG_PORT:-5432}")
    PG_BASE=$(ask_identifier "PostgreSQL: имя базы" "${OLD_PG_BASE:-checkmedb}")
    PG_USER=$(ask_identifier "PostgreSQL: пользователь" "${OLD_PG_USER:-postgres}")
    PG_PASS=$(ask_secret_required "PostgreSQL: пароль пользователя $PG_USER" "${OLD_PG_PASS:-}")

    confirmed=0
    while [[ "$confirmed" -eq 0 ]]; do
        MY_HOST=$(ask_host "MariaDB: хост" "${OLD_MY_HOST:-127.0.0.1}")
        MY_PORT=$(ask_port "MariaDB: порт" "${OLD_MY_PORT:-3306}")
        MY_USER=$(ask_identifier "MariaDB: пользователь" "${OLD_MY_USER:-root}")
        MY_PASS=$(ask_secret_required "MariaDB: пароль пользователя $MY_USER" "${OLD_MY_PASS:-}")
        if [[ "$MY_HOST" == "127.0.0.1" || "$MY_HOST" == "localhost" ]] && [[ "$MY_PORT" == "3306" ]]; then
            confirmed=1
        else
            warn "Код SQL-проверок жёстко вызывает: mysql -h localhost -P 3306."
            warn "При MariaDB на $MY_HOST:$MY_PORT SQL-проверки не заработают без изменения кода."
            if confirm "Использовать эти параметры MariaDB всё равно?" n; then
                confirmed=1
            fi
        fi
    done
    verify_db_connections
}

configure_docker_db() {
    local pg_name pg_img="" pg_exists=0 pg_envf mapped
    local my_name my_img="" my_exists=0 my_envf
    command -v docker >/dev/null 2>&1 \
        || die "Docker не установлен. Установите Docker или выберите вариант 1 (существующие БД)."
    docker info >/dev/null 2>&1 \
        || die "Docker-демон недоступен. Запустите Docker или выберите вариант 1 (существующие БД)."

    PG_HOST="127.0.0.1"
    MY_HOST="127.0.0.1"

    # PostgreSQL
    while :; do
        pg_name=$(ask_container_name "Имя контейнера PostgreSQL" "${OLD_PG_CONTAINER:-checkme-postgres}")
        if docker inspect "$pg_name" >/dev/null 2>&1; then
            pg_exists=1
            pg_img=$(docker inspect -f '{{.Config.Image}}' "$pg_name" 2>/dev/null || true)
            case "$pg_img" in
                *postgres*) ;;
                *)
                    warn "Контейнер $pg_name существует, но его образ '$pg_img' не похож на PostgreSQL."
                    confirm "Использовать этот контейнер?" n || die "Установка прервана."
                    ;;
            esac
        else
            pg_exists=0
        fi
        break
    done
    PG_CONTAINER="$pg_name"

    if [[ "$pg_exists" -eq 1 ]]; then
        say "Контейнер $pg_name уже существует (образ $pg_img) — не пересоздаю, данные сохраняются."
        if [[ "$(docker inspect -f '{{.State.Running}}' "$pg_name" 2>/dev/null || true)" != "true" ]]; then
            say "Запускаю существующий контейнер $pg_name..."
            docker start "$pg_name" >/dev/null || die "Не удалось запустить контейнер $pg_name."
        fi
        mapped=$(docker port "$pg_name" 5432/tcp 2>/dev/null | sed -n '1p' | sed 's/.*://' || true)
        [[ -n "$mapped" ]] || mapped="${OLD_PG_PORT:-5432}"
        PG_PORT=$(ask_port "PostgreSQL: порт на хосте" "$mapped")
        PG_BASE=$(ask_identifier "PostgreSQL: имя базы" "${OLD_PG_BASE:-checkmedb}")
        PG_USER=$(ask_identifier "PostgreSQL: пользователь" "${OLD_PG_USER:-postgres}")
        PG_PASS=$(ask_secret_required "PostgreSQL: пароль пользователя $PG_USER" "${OLD_PG_PASS:-}")
        PG_VOLUME="${OLD_PG_VOLUME:-}"
    else
        while :; do
            PG_PORT=$(ask_port "Порт PostgreSQL на хосте (будет слушать 127.0.0.1)" "${OLD_PG_PORT:-5432}")
            if ! port_in_use "$PG_PORT"; then
                break
            fi
            warn "Порт $PG_PORT уже занят на хосте."
        done
        PG_VOLUME=$(ask_volume_name "PostgreSQL: имя docker volume" "${OLD_PG_VOLUME:-checkme_pgdata}")
        if docker volume inspect "$PG_VOLUME" >/dev/null 2>&1; then
            say "Volume $PG_VOLUME уже существует — данные в нём сохранятся."
            say "Укажите существующие учётные данные PostgreSQL: пароль не будет заменён."
            PG_BASE=$(ask_identifier "PostgreSQL: имя базы" "${OLD_PG_BASE:-checkmedb}")
            PG_USER=$(ask_identifier "PostgreSQL: пользователь" "${OLD_PG_USER:-postgres}")
            PG_PASS=$(ask_secret_required "PostgreSQL: пароль пользователя $PG_USER" "${OLD_PG_PASS:-}")
        else
            PG_BASE=$(ask_identifier "PostgreSQL: имя базы" "${OLD_PG_BASE:-checkmedb}")
            PG_USER=$(ask_identifier "PostgreSQL: пользователь" "${OLD_PG_USER:-checkme}")
            PG_PASS="$(gen_secret)"
        fi
        say "Создаю контейнер PostgreSQL $pg_name..."
        pg_envf="$TMP_DIR/pg.env"
        (
            umask 077
            printf 'POSTGRES_USER=%s\nPOSTGRES_PASSWORD=%s\nPOSTGRES_DB=%s\n' \
                "$PG_USER" "$PG_PASS" "$PG_BASE" > "$pg_envf"
        )
        if ! docker run -d --name "$pg_name" --restart unless-stopped \
            -p "127.0.0.1:${PG_PORT}:5432" \
            --env-file "$pg_envf" \
            -v "${PG_VOLUME}:/var/lib/postgresql/data" \
            "$PG_IMAGE" >/dev/null; then
            rm -f "$pg_envf"
            die "docker run для PostgreSQL не удался. Смотрите: docker logs $pg_name"
        fi
        rm -f "$pg_envf"
        say "Пароль PostgreSQL сохранён в app.properties (пользователь $PG_USER)."
    fi

    # MariaDB
    my_name=$(ask_container_name "Имя контейнера MariaDB" "${OLD_MARIADB_CONTAINER:-checkme-mariadb}")
    if docker inspect "$my_name" >/dev/null 2>&1; then
        my_exists=1
        my_img=$(docker inspect -f '{{.Config.Image}}' "$my_name" 2>/dev/null || true)
        case "$my_img" in
            *mariadb*|*mysql*) ;;
            *)
                warn "Контейнер $my_name существует, но его образ '$my_img' не похож на MariaDB/MySQL."
                confirm "Использовать этот контейнер?" n || die "Установка прервана."
                ;;
        esac
    else
        my_exists=0
    fi
    MARIADB_CONTAINER="$my_name"
    MY_HOST="127.0.0.1"

    if [[ "$my_exists" -eq 1 ]]; then
        say "Контейнер $my_name уже существует (образ $my_img) — не пересоздаю, данные сохраняются."
        if [[ "$(docker inspect -f '{{.State.Running}}' "$my_name" 2>/dev/null || true)" != "true" ]]; then
            say "Запускаю существующий контейнер $my_name..."
            docker start "$my_name" >/dev/null || die "Не удалось запустить контейнер $my_name."
        fi
        mapped=$(docker port "$my_name" 3306/tcp 2>/dev/null | sed -n '1p' | sed 's/.*://' || true)
        [[ -n "$mapped" ]] || mapped="${OLD_MY_PORT:-3306}"
        MY_PORT="$mapped"
        MY_USER=$(ask_identifier "MariaDB: пользователь" "${OLD_MY_USER:-root}")
        MY_PASS=$(ask_secret_required "MariaDB: пароль пользователя $MY_USER" "${OLD_MY_PASS:-}")
        MARIADB_VOLUME="${OLD_MARIADB_VOLUME:-}"
        if [[ "$MY_PORT" != "3306" ]]; then
            warn "Код SQL-проверок жёстко вызывает mysql -h localhost -P 3306, а контейнер опубликован на порту $MY_PORT."
            confirm "Продолжить (SQL-проверки не будут работать без правки кода/порта)?" n \
                || die "Установка прервана. Опубликуйте контейнер на порту 3306 и запустите установщик снова."
        fi
    else
        while :; do
            MY_PORT=$(ask_port "Порт MariaDB на хосте (будет слушать 127.0.0.1)" "${OLD_MY_PORT:-3306}")
            if [[ "$MY_PORT" != "3306" ]]; then
                warn "Код SQL-проверок жёстко вызывает mysql -h localhost -P 3306; с портом $MY_PORT SQL-проверки не заработают без правки кода."
                if ! confirm "Использовать порт $MY_PORT всё равно?" n; then
                    continue
                fi
            fi
            if port_in_use "$MY_PORT"; then
                warn "Порт $MY_PORT уже занят на хосте."
                continue
            fi
            break
        done
        MARIADB_VOLUME=$(ask_volume_name "MariaDB: имя docker volume" "${OLD_MARIADB_VOLUME:-checkme_mariadb_data}")
        if docker volume inspect "$MARIADB_VOLUME" >/dev/null 2>&1; then
            say "Volume $MARIADB_VOLUME уже существует — данные в нём сохранятся."
            say "Укажите существующие учётные данные MariaDB: пароль не будет заменён."
            MY_USER=$(ask_identifier "MariaDB: пользователь" "${OLD_MY_USER:-root}")
            MY_PASS=$(ask_secret_required "MariaDB: пароль пользователя $MY_USER" "${OLD_MY_PASS:-}")
        else
            MY_USER="root"
            MY_PASS="$(gen_secret)"
        fi
        say "Создаю контейнер MariaDB $my_name..."
        my_envf="$TMP_DIR/maria.env"
        (
            umask 077
            printf 'MARIADB_ROOT_PASSWORD=%s\nMARIADB_ROOT_HOST=%%\n' "$MY_PASS" > "$my_envf"
        )
        if ! docker run -d --name "$my_name" --restart unless-stopped \
            -p "127.0.0.1:${MY_PORT}:3306" \
            --env-file "$my_envf" \
            -v "${MARIADB_VOLUME}:/var/lib/mysql" \
            "$MARIADB_IMAGE" >/dev/null; then
            rm -f "$my_envf"
            die "docker run для MariaDB не удался. Смотрите: docker logs $my_name"
        fi
        rm -f "$my_envf"
        say "Пароль root MariaDB сохранён в app.properties."
    fi

    if ! wait_for_pg "$pg_name" "$PG_USER" "$PG_BASE"; then
        die "PostgreSQL не стал готов за 120 секунд. Смотрите: docker logs $pg_name"
    fi
    if ! wait_for_tcp 127.0.0.1 "$MY_PORT"; then
        die "MariaDB не стала доступна на 127.0.0.1:$MY_PORT за 120 секунд. Смотрите: docker logs $my_name"
    fi
    verify_db_connections
}

postgres_supports_uuidv7() {
    if [[ -n "$PG_CONTAINER" ]] && command -v docker >/dev/null 2>&1; then
        PGPASSWORD="$PG_PASS" docker exec -e PGPASSWORD "$PG_CONTAINER" \
            psql -h 127.0.0.1 -U "$PG_USER" -d "$PG_BASE" -tAc 'SELECT uuidv7()' >/dev/null 2>&1
    elif command -v psql >/dev/null 2>&1; then
        PGPASSWORD="$PG_PASS" PGCONNECT_TIMEOUT=5 psql -h "$PG_HOST" -p "$PG_PORT" \
            -U "$PG_USER" -d "$PG_BASE" -tAc 'SELECT uuidv7()' >/dev/null 2>&1
    else
        return 0
    fi
}

verify_db_connections() {
    local ok=1
    say "Проверяю подключения к БД..."
    if ! check_tcp "$PG_HOST" "$PG_PORT"; then
        warn "PostgreSQL: TCP-соединение $PG_HOST:$PG_PORT недоступно."
        ok=0
    elif [[ -n "$PG_CONTAINER" ]] && command -v docker >/dev/null 2>&1; then
        if PGPASSWORD="$PG_PASS" docker exec -e PGPASSWORD "$PG_CONTAINER" \
            psql -h 127.0.0.1 -U "$PG_USER" -d "$PG_BASE" -tAc 'SELECT 1' >/dev/null 2>&1; then
            say "PostgreSQL: подключение и база $PG_BASE — OK."
        else
            warn "PostgreSQL: не удалось подключиться к базе $PG_BASE пользователем $PG_USER (проверка внутри контейнера $PG_CONTAINER)."
            ok=0
        fi
    elif command -v psql >/dev/null 2>&1; then
        if PGPASSWORD="$PG_PASS" PGCONNECT_TIMEOUT=5 psql -h "$PG_HOST" -p "$PG_PORT" \
            -U "$PG_USER" -d "$PG_BASE" -tAc 'SELECT 1' >/dev/null 2>&1; then
            say "PostgreSQL: подключение и база $PG_BASE — OK."
        else
            warn "PostgreSQL: не удалось подключиться к базе $PG_BASE пользователем $PG_USER."
            if PGPASSWORD="$PG_PASS" PGCONNECT_TIMEOUT=5 psql -h "$PG_HOST" -p "$PG_PORT" \
                -U "$PG_USER" -d postgres -tAc 'SELECT 1' >/dev/null 2>&1; then
                if confirm "База $PG_BASE не найдена или недоступна. Создать её?" y; then
                    if PGPASSWORD="$PG_PASS" PGCONNECT_TIMEOUT=5 psql -h "$PG_HOST" -p "$PG_PORT" \
                        -U "$PG_USER" -d postgres -v ON_ERROR_STOP=1 \
                        -c "CREATE DATABASE \"$PG_BASE\"" >/dev/null 2>&1; then
                        say "База $PG_BASE создана."
                        if ! PGPASSWORD="$PG_PASS" PGCONNECT_TIMEOUT=5 psql -h "$PG_HOST" -p "$PG_PORT" \
                            -U "$PG_USER" -d "$PG_BASE" -tAc 'SELECT 1' >/dev/null 2>&1; then
                            warn "После создания базы $PG_BASE подключиться не удалось."
                            ok=0
                        fi
                    else
                        warn "Не удалось создать базу $PG_BASE."
                        ok=0
                    fi
                else
                    ok=0
                fi
            else
                warn "Нет доступа к служебной базе postgres — проверьте пользователя и пароль."
                ok=0
            fi
        fi
    else
        say "psql не установлен: PostgreSQL проверен только по TCP. Убедитесь, что база $PG_BASE уже создана; подключение проверит сам сервер при первом деплое."
    fi

    if [[ "$ok" -eq 1 ]] && ! postgres_supports_uuidv7; then
        warn "PostgreSQL не поддерживает uuidv7(). Проекту нужен PostgreSQL 18+; миграции приложения не применятся."
        ok=0
    fi

    if MYSQL_PWD="$MY_PASS" mysql --connect-timeout=5 --protocol=TCP \
        -h "$MY_HOST" -P "$MY_PORT" -u "$MY_USER" -e 'SELECT 1' >/dev/null 2>&1; then
        say "MariaDB: подключение — OK."
    else
        warn "MariaDB: не удалось подключиться пользователем $MY_USER к $MY_HOST:$MY_PORT."
        ok=0
    fi

    if [[ "$ok" -ne 1 ]]; then
        if ! confirm "Есть проблемы с подключением к БД. Продолжить установку всё равно?" n; then
            die "Установка прервана. Исправьте параметры БД и запустите установщик снова."
        fi
    fi
}

choose_database_mode() {
    local mode
    step "Базы данных"
    say "Деплой не трогает базы и не удаляет контейнеры. Здесь задаются только параметры подключения."
    say "  1) Использовать существующие PostgreSQL и MariaDB"
    say "  2) Запустить контейнеры Docker (существующие контейнеры не пересоздаются)"
    while :; do
        mode=$(ask "Выберите вариант" "1")
        case "$mode" in
            1)
                configure_existing_db
                break
                ;;
            2)
                configure_docker_db
                break
                ;;
            *)
                warn "Введите 1 или 2."
                ;;
        esac
    done
}

# Secrets.

choose_admin_and_auth() {
    local prompt value
    if [[ -n "${OLD_ADMIN_PASS:-}" ]]; then
        prompt="Пароль администратора admin"
    else
        prompt="Пароль администратора admin (Enter — сгенерировать)"
    fi
    while :; do
        value=$(ask_secret "$prompt" "${OLD_ADMIN_PASS:-}")
        if [[ -z "$value" ]]; then
            ADMIN_PASS="$(gen_secret)"
            ADMIN_GENERATED=1
            break
        fi
        if validate_prop_value "$value"; then
            ADMIN_PASS="$value"
            ADMIN_GENERATED=0
            break
        fi
    done

    if [[ -n "$OLD_AUTH_SECRET" ]]; then
        AUTH_SECRET="$OLD_AUTH_SECRET"
    else
        AUTH_SECRET="$(gen_secret)"
    fi
    if [[ -n "$OLD_AUTH_SALT" ]]; then
        AUTH_SALT="$OLD_AUTH_SALT"
    else
        AUTH_SALT="$(gen_secret)"
    fi
    if [[ -n "$OLD_AUTH_SEED" ]]; then
        AUTH_SEED="$OLD_AUTH_SEED"
    else
        AUTH_SEED="$(gen_secret)"
    fi
}

# Filesystem and configs.

create_user_and_directories() {
    if ! grep -q "^${APP_USER}:" /etc/group 2>/dev/null; then
        groupadd --system "$APP_USER" || die "Не удалось создать группу $APP_USER."
    fi
    if ! id -u "$APP_USER" >/dev/null 2>&1; then
        useradd --system --gid "$APP_USER" --home-dir "$APP_DIR" \
            --no-create-home --shell /usr/sbin/nologin "$APP_USER" \
            || die "Не удалось создать пользователя $APP_USER."
    fi

    install -d -m 755 "$APP_DIR" "$APP_DIR/releases" "$APP_DIR/bin"
    install -d -m 750 "$APP_DIR/run" "$APP_DIR/run/logs" "$APP_DIR/solutions" "$APP_DIR/tasks"

    chown root:root "$APP_DIR" "$APP_DIR/releases" "$APP_DIR/bin"
    chmod 755 "$APP_DIR" "$APP_DIR/releases" "$APP_DIR/bin"
    chown -R "$APP_USER:$APP_USER" "$APP_DIR/run" "$APP_DIR/solutions" "$APP_DIR/tasks"
    chmod 750 "$APP_DIR/run" "$APP_DIR/solutions" "$APP_DIR/tasks"

    if command -v runuser >/dev/null 2>&1; then
        if ! runuser -u "$APP_USER" -- test -x "$APP_DIR"; then
            die "Пользователь $APP_USER не может войти в $APP_DIR. Проверьте права на родительские каталоги (нужен бит x для others) или выберите /opt/checkme."
        fi
    fi
}

backup_existing_files() {
    local files=(
        "$APP_DIR/run/app.properties"
        "$APP_DIR/bin/checkme-deploy.sh"
        "$CONFIG_DIR/deploy.env"
        "$CONFIG_DIR/checkme.env"
        "/etc/systemd/system/checkme.service"
        "/etc/systemd/system/checkme-deploy.service"
        "/etc/systemd/system/checkme-deploy.timer"
    )
    local any=0 f rel
    for f in "${files[@]}"; do
        if [[ -e "$f" ]]; then
            any=1
            break
        fi
    done
    [[ "$any" -eq 1 ]] || return 0

    BACKUP_DIR="$APP_DIR/backups/install-$(date '+%Y%m%d-%H%M%S')"
    install -d -m 700 "$BACKUP_DIR"
    for f in "${files[@]}"; do
        if [[ -e "$f" ]]; then
            rel="${f#/}"
            install -d -m 700 "$BACKUP_DIR/$(dirname "$rel")"
            cp -a "$f" "$BACKUP_DIR/$rel"
        fi
    done
    say "Прежние файлы сохранены в: $BACKUP_DIR"
}

write_app_properties() {
    local props="$APP_DIR/run/app.properties" tmp
    tmp="$(mktemp "$APP_DIR/run/.app.properties.XXXXXX")"
    {
        printf 'auth.generalPass = %s\n' "$ADMIN_PASS"
        printf 'auth.secret = %s\n' "$AUTH_SECRET"
        printf 'auth.salt = %s\n' "$AUTH_SALT"
        printf 'auth.seed = %s\n' "$AUTH_SEED"
        printf 'db.host = %s\n' "$PG_HOST"
        printf 'db.port = %s\n' "$PG_PORT"
        printf 'db.base = %s\n' "$PG_BASE"
        printf 'db.user = %s\n' "$PG_USER"
        printf 'db.password = %s\n' "$PG_PASS"
        printf 'check_db.host = %s\n' "$MY_HOST"
        printf 'check_db.port = %s\n' "$MY_PORT"
        printf 'check_db.user = %s\n' "$MY_USER"
        printf 'check_db.password = %s\n' "$MY_PASS"
        printf 'check_db.url = jdbc:mariadb://\n'
        printf 'web.port = %s\n' "$WEB_PORT"
        printf 'web.hotReloadTemplates = false\n'
        printf 'logging.overall = false\n'
    } > "$tmp"
    chown "$APP_USER:$APP_USER" "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$props"
    say "Записан конфиг приложения: $props"
}

write_deploy_env() {
    local tmp
    install -d -m 755 "$CONFIG_DIR"
    tmp="$(mktemp)"
    {
        printf 'REPO=%s\n' "$REPO"
        printf 'APP_DIR=%s\n' "$APP_DIR"
        printf 'SERVICE=%s\n' "$SERVICE_NAME"
        printf 'KEEP_RELEASES=5\n'
        printf 'GITHUB_TOKEN=%s\n' "$GITHUB_TOKEN"
        printf 'PG_CONTAINER=%s\n' "$PG_CONTAINER"
        printf 'PG_VOLUME=%s\n' "$PG_VOLUME"
        printf 'MARIADB_CONTAINER=%s\n' "$MARIADB_CONTAINER"
        printf 'MARIADB_VOLUME=%s\n' "$MARIADB_VOLUME"
        printf 'DEPLOY_TIME=%s\n' "$DEPLOY_TIME"
        printf 'DEPLOY_TZ=%s\n' "$DEPLOY_TZ"
    } > "$tmp"
    install -m 600 "$tmp" "$CONFIG_DIR/deploy.env"
    rm -f "$tmp"
    say "Записан конфиг деплоя: $CONFIG_DIR/deploy.env"
}

write_service_env() {
    install -d -m 755 "$CONFIG_DIR"
    if [[ -f "$CONFIG_DIR/checkme.env" ]]; then
        say "Файл $CONFIG_DIR/checkme.env уже существует — оставляю без изменений."
        return 0
    fi
    local mem_kb="" mem_mb xmx="1024m"
    mem_kb="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null || true)"
    if [[ "$mem_kb" =~ ^[0-9]+$ ]]; then
        mem_mb=$((mem_kb / 1024))
        if (( mem_mb < 2048 )); then
            xmx="512m"
        fi
    fi
    cat > "$CONFIG_DIR/checkme.env" <<EOF
JAVA_OPTS=-Xms256m -Xmx${xmx} -Dfile.encoding=UTF-8 -Duser.timezone=${DEPLOY_TZ} -XX:+ExitOnOutOfMemoryError
EOF
    chmod 644 "$CONFIG_DIR/checkme.env"
    say "Записан файл JVM-опций: $CONFIG_DIR/checkme.env"
}

write_mycnf() {
    local f="$APP_DIR/.my.cnf" old_umask
    if [[ -f "$f" ]]; then
        say "Файл $f уже существует — оставляю без изменений. Убедитесь, что в нём есть [client] protocol=TCP."
        return 0
    fi
    old_umask="$(umask)"
    umask 077
    cat > "$f" <<'EOF'
[client]
protocol=TCP
EOF
    umask "$old_umask"
    chown "$APP_USER:$APP_USER" "$f"
    chmod 600 "$f"
    say "Создан $f (protocol=TCP для mysql-клиента)."
}

install_units_and_script() {
    install -m 755 "$SCRIPT_DIR/checkme-deploy.sh" "$APP_DIR/bin/checkme-deploy.sh"
    install -m 755 "$SCRIPT_DIR/checkme-wait-db.sh" "$APP_DIR/bin/checkme-wait-db.sh"

    local out="$TMP_DIR/units"
    install -d -m 755 "$out"

    sed -e "s|/opt/checkme|$APP_DIR|g" \
        -e "s|/usr/bin/java|$JAVA_BIN|g" \
        "$SCRIPT_DIR/checkme.service" > "$out/checkme.service"
    if [[ "$APP_DIR" == /home/* ]]; then
        sed -i 's|^ProtectHome=true$|ProtectHome=false|' "$out/checkme.service"
    fi
    install -m 644 "$out/checkme.service" /etc/systemd/system/checkme.service

    sed "s|/opt/checkme|$APP_DIR|g" \
        "$SCRIPT_DIR/checkme-deploy.service" > "$out/checkme-deploy.service"
    if [[ "$APP_DIR" == /home/* ]]; then
        sed -i 's|^ProtectHome=true$|ProtectHome=false|' "$out/checkme-deploy.service"
    fi
    install -m 644 "$out/checkme-deploy.service" /etc/systemd/system/checkme-deploy.service

    sed -e "s|^OnCalendar=.*|OnCalendar=*-*-* ${DEPLOY_TIME}:00 ${DEPLOY_TZ}|" \
        -e "s|^Description=.*|Description=CheckMe deployment (${DEPLOY_TIME} ${DEPLOY_TZ})|" \
        "$SCRIPT_DIR/checkme-deploy.timer" > "$out/checkme-deploy.timer"
    install -m 644 "$out/checkme-deploy.timer" /etc/systemd/system/checkme-deploy.timer

    say "Установлены systemd-юниты и скрипт деплоя."
}

enable_units() {
    systemctl daemon-reload
    systemctl reset-failed checkme.service checkme-deploy.service checkme-deploy.timer >/dev/null 2>&1 || true
    systemctl enable checkme.service >/dev/null 2>&1 \
        || die "Не удалось включить checkme.service. Проверьте систему."
    systemctl enable checkme-deploy.timer >/dev/null 2>&1 \
        || die "Не удалось включить checkme-deploy.timer."
    if ! systemctl restart checkme-deploy.timer >/dev/null 2>&1; then
        die "Не удалось запустить checkme-deploy.timer. Проверьте: systemctl status checkme-deploy.timer"
    fi
    say "Сервис включён в автозапуск, таймер активен."
}

maybe_first_deploy() {
    local code ok=1
    if [[ "$RELEASE_OK" -ne 1 ]]; then
        say "Релизов на GitHub пока нет. Когда CI опубликует релиз, запустите: sudo systemctl start checkme-deploy.service"
        return 0
    fi
    if ! confirm "Выполнить первый деплой сейчас?" y; then
        say "Первый деплой можно запустить позже: sudo systemctl start checkme-deploy.service"
        return 0
    fi
    say "Запускаю деплой..."
    if systemctl start checkme-deploy.service; then
        if systemctl is-active --quiet "$SERVICE_NAME"; then
            say "Сервис $SERVICE_NAME запущен."
        else
            warn "Сервис $SERVICE_NAME не активен. Смотрите: journalctl -u $SERVICE_NAME -n 100"
            ok=0
        fi
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
            "http://127.0.0.1:${WEB_PORT}/health" 2>/dev/null || true)
        if [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
            say "Health-check /health отвечает (HTTP $code) — сервер поднялся."
        else
            warn "Health-check /health не отвечает (код ${code:-000}). Смотрите логи."
            ok=0
        fi
    else
        warn "Первый деплой завершился с ошибкой."
        say "Посмотрите: journalctl -u checkme-deploy -n 100 --no-pager"
        say "И: journalctl -u $SERVICE_NAME -n 100 --no-pager"
        ok=0
    fi
    if [[ "$ok" -eq 1 ]]; then
        return 0
    fi
    return 1
}

write_install_report() {
    local f="$APP_DIR/INSTALL.txt"
    {
        printf 'CheckMe — паспорт установки\n'
        printf 'Дата: %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
        printf '\nКаталог установки: %s\n' "$APP_DIR"
        printf 'Пользователь сервиса: %s\n' "$APP_USER"
        printf 'Сервис: %s.service\n' "$SERVICE_NAME"
        printf 'Порт приложения: %s\n' "$WEB_PORT"
        printf 'Репозиторий: %s\n' "$REPO"
        printf 'Расписание деплоя: ежедневно в %s (%s)\n' "$DEPLOY_TIME" "$DEPLOY_TZ"
        printf '\nКонфиг приложения: %s/run/app.properties (chmod 600)\n' "$APP_DIR"
        printf 'Конфиг деплоя: %s/deploy.env (chmod 600)\n' "$CONFIG_DIR"
        printf 'JVM-опции: %s/checkme.env\n' "$CONFIG_DIR"
        printf '\nАдминистратор приложения: логин admin, пароль — в app.properties (auth.generalPass)\n'
        printf '\nБазы данных:\n'
        printf '  PostgreSQL: %s:%s/%s (пользователь %s)\n' "$PG_HOST" "$PG_PORT" "$PG_BASE" "$PG_USER"
        printf '  MariaDB:    %s:%s (пользователь %s)\n' "$MY_HOST" "$MY_PORT" "$MY_USER"
        printf '\nКоманды:\n'
        printf '  деплой сейчас:   sudo systemctl start checkme-deploy.service\n'
        printf '  логи приложения: sudo journalctl -u %s -f\n' "$SERVICE_NAME"
        printf '  логи деплоя:     sudo journalctl -u checkme-deploy -n 100 --no-pager\n'
        printf '  статус таймера:  systemctl list-timers checkme-deploy.timer\n'
        printf '\nПримечание: веб-сервер установщик не устанавливает и не настраивает.\n'
        printf 'Сервер слушает порт %s на всех интерфейсах; firewall установщик не настраивает.\n' "$WEB_PORT"
        printf 'Если порт не должен быть доступен снаружи, закройте его в firewall.\n'
        printf 'Статика клиента после деплоя: %s/current/client\n' "$APP_DIR"
        printf 'Клиент собран с server_url=/api/; для работы UI нужен веб-сервер/прокси /api/ на 127.0.0.1:%s\n' "$WEB_PORT"
        printf 'либо пересборка клиента с другим server_url.\n'
    } > "$f"
    chmod 644 "$f"
    say "Паспорт установки: $f"
}

print_summary() {
    step "Установка завершена"
    say "Каталог установки: $APP_DIR"
    say "Пользователь: $APP_USER; сервис: checkme.service"
    say "Порт приложения: $WEB_PORT"
    say "Репозиторий: $REPO"
    if [[ "$RELEASE_OK" -eq 1 ]]; then
        say "Последний релиз GitHub: $LATEST_TAG"
    else
        say "Релизов на GitHub пока нет"
    fi
    say "Расписание деплоя: ежедневно в $DEPLOY_TIME ($DEPLOY_TZ)"
    say "Конфиг приложения: $APP_DIR/run/app.properties"
    say "Конфиг деплоя: $CONFIG_DIR/deploy.env"
    say "Паспорт установки: $APP_DIR/INSTALL.txt"
    say ""
    say "Полезные команды:"
    say "  деплой сейчас:   sudo systemctl start checkme-deploy.service"
    say "  логи приложения: sudo journalctl -u checkme -f"
    say "  логи деплоя:     sudo journalctl -u checkme-deploy -n 100 --no-pager"
    say "  таймер:          systemctl list-timers checkme-deploy.timer"
    say ""
    say "Веб-сервер не устанавливался и не настраивался."
    say "Сервер слушает порт $WEB_PORT на всех интерфейсах; firewall установщик не настраивает — при необходимости закройте порт снаружи."
    say "Статика клиента после деплоя лежит в $APP_DIR/current/client."
    say "Клиент собирается с server_url='/api/', поэтому для UI нужен веб-сервер, который отдаёт статику и проксирует /api/ на 127.0.0.1:$WEB_PORT, либо пересборка клиента."
    say ""
    say "Администратор приложения: логин admin. Пароль: в $APP_DIR/run/app.properties (auth.generalPass)."
    if [[ "$ADMIN_GENERATED" -eq 1 ]]; then
        say "Сгенерированный пароль администратора (показан один раз): $ADMIN_PASS"
        say "Сохраните его."
    fi
    say "Firewall установщик не настраивает."
}

main() {
    say "== Установщик CheckMe CD =="
    say "Настраивает systemd-сервис, таймер и параметры деплоя."
    say "Веб-сервер не устанавливается и не настраивается."
    require_source_files
    check_root_and_systemd
    check_dependencies

    TMP_DIR="$(mktemp -d)"
    trap cleanup_temp EXIT

    step "Параметры установки"
    local old_app_dir=""
    if [[ -f "$CONFIG_DIR/deploy.env" ]]; then
        old_app_dir="$(env_get "$CONFIG_DIR/deploy.env" APP_DIR)"
        if [[ -n "$old_app_dir" ]] && ( validate_app_dir "$old_app_dir" ) >/dev/null 2>&1; then
            old_app_dir="$(trim "$old_app_dir")"
            DEFAULT_APP_DIR="${old_app_dir%/}"
        fi
    fi
    choose_app_dir
    init_existing_fields
    choose_repo_auth
    choose_web_port
    choose_deploy_time
    choose_database_mode
    choose_admin_and_auth

    create_user_and_directories
    backup_existing_files
    write_app_properties
    write_deploy_env
    write_service_env
    write_mycnf
    install_units_and_script
    enable_units
    local first_deploy_failed=0
    if ! maybe_first_deploy; then
        first_deploy_failed=1
    fi
    write_install_report
    print_summary
    if [[ "$first_deploy_failed" -ne 0 ]]; then
        return 1
    fi
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
