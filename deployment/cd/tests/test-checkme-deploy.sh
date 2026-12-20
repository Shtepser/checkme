#!/usr/bin/env bash
# Tests checkme-deploy.sh with a local HTTP API/health server and a fake systemctl.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_SCRIPT="$SCRIPT_DIR/../checkme-deploy.sh"

for cmd in bash python3 curl jq tar unzip sha256sum mktemp; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "test: missing $cmd" >&2; exit 1; }
done

TEST_ROOT="$(mktemp -d)"
SERVER_PID=""

cleanup() {
    if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    rm -rf -- "$TEST_ROOT"
}
trap cleanup EXIT

cat > "$TEST_ROOT/server.py" <<'PY'
import http.server
import os
import sys


root = sys.argv[1]


def next_health_code():
    plan_path = os.path.join(root, "health_plan")
    code = ""
    if os.path.isfile(plan_path):
        plan = open(plan_path, encoding="utf-8").read().strip()
        if plan:
            parts = [part.strip() for part in plan.split(",") if part.strip()]
            code = parts.pop(0)
            open(plan_path, "w", encoding="utf-8").write(",".join(parts))
    if not code:
        default_path = os.path.join(root, "health_default")
        code = open(default_path, encoding="utf-8").read().strip() if os.path.isfile(default_path) else "200"
    return int(code)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path == "/repos/test/repo/releases/latest":
            path = os.path.join(root, "release.json")
            if not os.path.isfile(path):
                self.send_error(404)
                return
            self.send_body(open(path, "rb").read(), "application/json")
        elif self.path.startswith("/assets/"):
            name = os.path.basename(self.path[len("/assets/"):])
            path = os.path.join(root, "assets", name)
            if not os.path.isfile(path):
                self.send_error(404)
                return
            self.send_body(open(path, "rb").read(), "application/octet-stream")
        elif self.path == "/health":
            code = next_health_code()
            self.send_response(code)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"ok" if 200 <= code < 300 else b"no")
        else:
            self.send_error(404)

    def send_body(self, body, content_type):
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(os.path.join(root, "port"), "w", encoding="utf-8") as port_file:
    port_file.write(str(server.server_address[1]))
server.serve_forever()
PY

cat > "$TEST_ROOT/mkrelease.py" <<'PY'
import hashlib
import json
import os
import shutil
import sys
import tarfile
import tempfile
import zipfile

root, tag, label = sys.argv[1:4]
port = open(os.path.join(root, "port"), encoding="utf-8").read().strip()
stage = tempfile.mkdtemp(prefix="stage-", dir=root)
try:
    os.makedirs(os.path.join(stage, "server"))
    os.makedirs(os.path.join(stage, "client"))
    with zipfile.ZipFile(os.path.join(stage, "server", "checkme-all.jar"), "w") as jar:
        jar.writestr("META-INF/MANIFEST.MF", "Manifest-Version: 1.0\nMain-Class: checkme.ServerKt\n")
        jar.writestr("checkme/ServerKt.class", b"dummy")
        jar.writestr(
            "META-INF/services/java.sql.Driver",
            "org.postgresql.Driver\norg.mariadb.jdbc.Driver\n",
        )
    with open(os.path.join(stage, "client", "index.html"), "w", encoding="utf-8") as f:
        f.write(f"<html>{label}</html>\n")
    with open(os.path.join(stage, "client", "main.bundle.js"), "w", encoding="utf-8") as f:
        f.write("console.log('bundle');\n")
    with open(os.path.join(stage, "client", "marker.txt"), "w", encoding="utf-8") as f:
        f.write(label + "\n")
    with open(os.path.join(stage, "VERSION"), "w", encoding="utf-8") as f:
        f.write(f"tag={tag}\ncommit=test\n")

    assets = os.path.join(root, "assets")
    os.makedirs(assets, exist_ok=True)
    tar_name = f"checkme-{tag}.tar.gz"
    tar_path = os.path.join(assets, tar_name)
    with tarfile.open(tar_path, "w:gz") as archive:
        archive.add(stage, arcname=".")
    digest = hashlib.sha256(open(tar_path, "rb").read()).hexdigest()
    with open(tar_path + ".sha256", "w", encoding="utf-8") as f:
        f.write(f"{digest}  {tar_name}\n")

    release = {
        "tag_name": tag,
        "assets": [
            {"name": tar_name, "url": f"http://127.0.0.1:{port}/assets/{tar_name}"},
            {"name": tar_name + ".sha256", "url": f"http://127.0.0.1:{port}/assets/{tar_name}.sha256"},
        ],
    }
    with open(os.path.join(root, "release.json"), "w", encoding="utf-8") as f:
        json.dump(release, f)
finally:
    shutil.rmtree(stage, ignore_errors=True)
PY

mkdir -p "$TEST_ROOT/bin"
cat > "$TEST_ROOT/bin/systemctl" <<'SH'
#!/usr/bin/env bash
state="${FAKE_SERVICE_STATE:?}"
echo "systemctl $*" >> "${FAKE_SYSTEMCTL_LOG:?}"
case "${1:-}" in
    is-active) [[ "$(cat "$state" 2>/dev/null || true)" == "active" ]] ;;
    restart) printf 'active\n' > "$state" ;;
    stop) printf 'inactive\n' > "$state" ;;
    *) exit 0 ;;
esac
SH
chmod +x "$TEST_ROOT/bin/systemctl"

export PATH="$TEST_ROOT/bin:$PATH"
export REPO=test/repo
export SERVICE=checkme
export KEEP_RELEASES=5
export HEALTH_CHECK_ATTEMPTS=2
export FAKE_SERVICE_STATE="$TEST_ROOT/service_state"
export FAKE_SYSTEMCTL_LOG="$TEST_ROOT/systemctl.log"

python3 "$TEST_ROOT/server.py" "$TEST_ROOT" &
SERVER_PID=$!
for _ in $(seq 1 100); do
    [[ -f "$TEST_ROOT/port" ]] && break
    sleep 0.1
done
[[ -f "$TEST_ROOT/port" ]] || { echo "test: mock HTTP server did not start" >&2; exit 1; }
PORT="$(cat "$TEST_ROOT/port")"
export HEALTH_PORT="$PORT"
export GITHUB_API="http://127.0.0.1:$PORT"

assert_contains() {
    local pattern="$1" file="$2"
    if ! grep -Fq -- "$pattern" "$file"; then
        echo "FAIL: expected '$pattern' in $file" >&2
        cat "$file" >&2
        exit 1
    fi
}

assert_file_value() {
    local file="$1" expected="$2"
    local actual
    actual="$(cat "$file" 2>/dev/null || true)"
    if [[ "$actual" != "$expected" ]]; then
        echo "FAIL: $file is '$actual', expected '$expected'" >&2
        exit 1
    fi
}

assert_no_current() {
    local app_dir="$1"
    if [[ -e "$app_dir/current" || -L "$app_dir/current" ]]; then
        echo "FAIL: current should not exist in $app_dir" >&2
        exit 1
    fi
}

reset_health() {
    printf '200\n' > "$TEST_ROOT/health_default"
    rm -f -- "$TEST_ROOT/health_plan"
}

make_release() {
    python3 "$TEST_ROOT/mkrelease.py" "$TEST_ROOT" "$1" "$2"
}

run_deploy() {
    local log="$1"
    shift
    set +e
    bash "$DEPLOY_SCRIPT" "$@" > "$log" 2>&1
    local rc=$?
    set -e
    return "$rc"
}

new_app_dir() {
    local name="$1"
    local dir="$TEST_ROOT/$name"
    mkdir -p "$dir/releases"
    printf '%s\n' "$dir"
}

# 1. Initial deploy, same-tag no-op, service recovery.
reset_health
APP_DIR="$(new_app_dir app1)"
export APP_DIR
printf 'inactive\n' > "$FAKE_SERVICE_STATE"
make_release "release-20261220-aaaaaaa" "v1"
run_deploy "$TEST_ROOT/log1-deploy" || { echo "FAIL: first deploy failed" >&2; cat "$TEST_ROOT/log1-deploy" >&2; exit 1; }
assert_contains "Deployed release-20261220-aaaaaaa successfully" "$TEST_ROOT/log1-deploy"
assert_file_value "$APP_DIR/current/client/marker.txt" "v1"
[[ -f "$APP_DIR/current/.deployed" ]] || { echo "FAIL: deployment marker missing" >&2; exit 1; }
assert_file_value "$FAKE_SERVICE_STATE" "active"

run_deploy "$TEST_ROOT/log1-noop" || { echo "FAIL: no-op failed" >&2; cat "$TEST_ROOT/log1-noop" >&2; exit 1; }
assert_contains "and service is healthy; nothing to do" "$TEST_ROOT/log1-noop"

printf 'inactive\n' > "$FAKE_SERVICE_STATE"
run_deploy "$TEST_ROOT/log1-recover" || { echo "FAIL: service recovery failed" >&2; cat "$TEST_ROOT/log1-recover" >&2; exit 1; }
assert_contains "Service restored on release-20261220-aaaaaaa" "$TEST_ROOT/log1-recover"
assert_file_value "$FAKE_SERVICE_STATE" "active"

# 2. Initial deploy fails health check: no current release is left, next run retries.
reset_health
APP_DIR="$(new_app_dir app2)"
export APP_DIR
printf 'inactive\n' > "$FAKE_SERVICE_STATE"
printf '503\n' > "$TEST_ROOT/health_default"
make_release "release-20261220-bbbbbbb" "b1"
if run_deploy "$TEST_ROOT/log2-fail"; then
    echo "FAIL: deploy with 503 health should fail" >&2
    cat "$TEST_ROOT/log2-fail" >&2
    exit 1
fi
assert_contains "No previous verified release to roll back to" "$TEST_ROOT/log2-fail"
assert_no_current "$APP_DIR"
if find "$APP_DIR/releases" -mindepth 1 -maxdepth 1 -type d | grep . >/dev/null; then
    echo "FAIL: failed release directory was not removed" >&2
    find "$APP_DIR/releases" -mindepth 1 -maxdepth 1 -type d >&2
    exit 1
fi
reset_health
run_deploy "$TEST_ROOT/log2-retry" || { echo "FAIL: retry after failed first deploy failed" >&2; cat "$TEST_ROOT/log2-retry" >&2; exit 1; }
assert_contains "Deployed release-20261220-bbbbbbb successfully" "$TEST_ROOT/log2-retry"
assert_file_value "$APP_DIR/current/client/marker.txt" "b1"

# 3. Failed update rolls back to previous release.
reset_health
APP_DIR="$(new_app_dir app3)"
export APP_DIR
printf 'inactive\n' > "$FAKE_SERVICE_STATE"
make_release "release-20261220-ccccccc" "c1"
run_deploy "$TEST_ROOT/log3-initial" || { echo "FAIL: initial deploy for rollback failed" >&2; cat "$TEST_ROOT/log3-initial" >&2; exit 1; }
make_release "release-20261220-ddddddd" "d1"
printf '503,503,200\n' > "$TEST_ROOT/health_plan"
if run_deploy "$TEST_ROOT/log3-update"; then
    echo "FAIL: bad update should fail" >&2
    cat "$TEST_ROOT/log3-update" >&2
    exit 1
fi
assert_contains "Rollback succeeded" "$TEST_ROOT/log3-update"
assert_file_value "$APP_DIR/current/client/marker.txt" "c1"
local_tag="$(sed -n 's/^tag=//p' "$APP_DIR/current/VERSION")"
[[ "$local_tag" == "release-20261220-ccccccc" ]] || { echo "FAIL: current tag after rollback is '$local_tag'" >&2; exit 1; }
if find "$APP_DIR/releases" -mindepth 1 -maxdepth 1 -type d -name 'release-20261220-ddddddd*' | grep . >/dev/null; then
    echo "FAIL: failed release directory was not removed after rollback" >&2
    exit 1
fi

# 4. --force with the same tag keeps the old release when the new one fails.
reset_health
APP_DIR="$(new_app_dir app4)"
export APP_DIR
printf 'inactive\n' > "$FAKE_SERVICE_STATE"
make_release "release-20261220-eeeeeee" "e1"
run_deploy "$TEST_ROOT/log4-initial" || { echo "FAIL: initial deploy for --force failed" >&2; cat "$TEST_ROOT/log4-initial" >&2; exit 1; }
OLD_TARGET="$(readlink -f "$APP_DIR/current")"
make_release "release-20261220-eeeeeee" "e2"
printf '503,503,200\n' > "$TEST_ROOT/health_plan"
if run_deploy "$TEST_ROOT/log4-force" --force; then
    echo "FAIL: bad --force should fail" >&2
    cat "$TEST_ROOT/log4-force" >&2
    exit 1
fi
assert_contains "Rollback succeeded" "$TEST_ROOT/log4-force"
assert_file_value "$APP_DIR/current/client/marker.txt" "e1"
NEW_TARGET="$(readlink -f "$APP_DIR/current")"
[[ "$NEW_TARGET" == "$OLD_TARGET" ]] || { echo "FAIL: --force lost previous release target" >&2; exit 1; }
dirs="$(find "$APP_DIR/releases" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
[[ "$dirs" == "1" ]] || { echo "FAIL: expected 1 release directory after failed --force, got $dirs" >&2; exit 1; }

echo "All checkme-deploy.sh scenarios passed."
