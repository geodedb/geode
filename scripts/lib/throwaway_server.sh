# shellcheck shell=bash
# A geode server owned by the calling script: a port picked at run time, a
# temporary data directory and a random password. Source it from the repository
# root, call start_throwaway_server, then query with `gq`. The server is stopped
# and the directory removed when the script exits. No setting points `gq` at
# another server.
#
# The throwaway password is on the command line of each query, so other users of
# the machine can read it in the process list while the query runs; the CLI reads
# no password from the environment. It opens only this server, which is gone when
# the script exits.

stop_throwaway_server() {
    if [ -n "${TS_PID:-}" ]; then
        kill "$TS_PID" 2>/dev/null || true
        wait "$TS_PID" 2>/dev/null || true
        TS_PID=""
    fi
    # Remove only a directory this library made.
    if [[ "${TS_DIR:-}" == /*/geode-throwaway.?* && -d "$TS_DIR" ]]; then
        rm -rf -- "$TS_DIR"
    fi
    TS_DIR=""
}

# free_port: a port for a server of the caller's own. Nothing relies on it being
# unused: the random password keeps a query from being accepted elsewhere.
free_port() {
    echo $((20000 + RANDOM % 20000))
}

# gq <query|-> [options]: geode query against this script's server.
write_gq() {
    mkdir "$TS_DIR/bin"
    cat >"$TS_DIR/bin/gq" <<'GQ'
#!/bin/sh
for arg in "$@"; do
    case "$arg" in
        --dsn* | --server* | --host* | --port*)
            echo "gq: $arg refused; gq only queries its own throwaway server" >&2
            exit 2
            ;;
    esac
done
HOME="$TS_DIR/home" exec "$GEODE_BIN" query "$@" --server "127.0.0.1:$TS_PORT" \
    --insecure-tls-skip-verify --user geode --password "$TS_PASSWORD"
GQ
    chmod 700 "$TS_DIR/bin/gq"
    PATH="$TS_DIR/bin:$PATH"
}

random_passphrase() {
    printf 'throwaway lantern %s 7Q' "$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
}

start_throwaway_server() {
    # An inherited GEODE_* can move the certificate, data or client target.
    local variable
    for variable in $(compgen -e); do
        case "$variable" in GEODE_*) unset "$variable" ;; esac
    done
    GEODE_BIN="$PWD/zig-out/bin/geode"
    TS_PID=""
    TS_DIR=$(mktemp -d "${TMPDIR:-/tmp}/geode-throwaway.XXXXXXXX") || exit 1
    if [[ "$TS_DIR" != /*/geode-throwaway.?* || ! -d "$TS_DIR" ]]; then
        echo "no temporary directory; not starting a server" >&2
        TS_DIR=""
        exit 1
    fi
    trap stop_throwaway_server EXIT
    trap 'exit 130' INT TERM
    mkdir "$TS_DIR/home"
    write_gq
    export GEODE_BIN TS_DIR PATH

    local first_password attempt waited
    first_password=$(random_passphrase)
    for attempt in 1 2 3 4 5; do
        TS_PORT=$(free_port)
        rm -rf -- "$TS_DIR/data"
        mkdir -m 700 "$TS_DIR/data"
        HOME="$TS_DIR/home" GEODE_ADMIN_PASSWORD="$first_password" "$GEODE_BIN" serve \
            --listen "127.0.0.1:$TS_PORT" --data-dir "$TS_DIR/data" --lsp-port=0 \
            >"$TS_DIR/server.log" 2>&1 &
        TS_PID=$!
        for ((waited = 0; waited < 120; waited++)); do
            grep -qs "server ready" "$TS_DIR/server.log" && break
            kill -0 "$TS_PID" 2>/dev/null || break
            sleep 1
        done
        if kill -0 "$TS_PID" 2>/dev/null && grep -qs "server ready" "$TS_DIR/server.log"; then
            break
        fi
        echo "throwaway server did not start on port $TS_PORT (attempt $attempt)" >&2
        kill "$TS_PID" 2>/dev/null || true
        wait "$TS_PID" 2>/dev/null || true
        TS_PID=""
    done
    if [ -z "$TS_PID" ]; then
        tail -20 "$TS_DIR/server.log" >&2
        exit 1
    fi

    # A bootstrapped admin must change its password before it can query. Only the
    # server started above knows the first one.
    TS_PASSWORD=$first_password
    export TS_PORT TS_PASSWORD
    local next_password
    next_password=$(random_passphrase)
    if ! gq "ALTER USER geode SET PASSWORD '$next_password'" | grep -q '"status_class":"00000"'; then
        echo "could not set the throwaway server's admin password" >&2
        exit 1
    fi
    TS_PASSWORD=$next_password

    export TS_PORT TS_PASSWORD
}
