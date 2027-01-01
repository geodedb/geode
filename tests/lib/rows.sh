# shellcheck shell=bash
# Value checks over `gq`. Source after scripts/lib/throwaway_server.sh and call
# report_checks last.
CHECKS=0
FAILURES=0

result() { # name ok output
    CHECKS=$((CHECKS + 1))
    if [ "$2" = yes ]; then
        echo "PASS: $1"
    else
        FAILURES=$((FAILURES + 1))
        echo "FAIL: $1"
        echo "  got: $3"
    fi
}

# check_rows <name> <query> <exact rows array>
check_rows() {
    local out ok=no
    out=$(gq "$2" 2>/dev/null) || true
    [[ "$out" == *'"status_class":"00000"'*"\"rows\":$3,"* ]] && ok=yes
    result "$1" "$ok" "$out"
}

# check_row_count <name> <query returning a column `id`> <number of rows>
# For results whose order, and so whose members, are not specified.
check_row_count() {
    local out ok=no
    out=$(gq "$2" 2>/dev/null) || true
    [[ "$out" == *'"status_class":"00000"'* && $(grep -o '{"id":' <<<"$out" | wc -l) -eq $3 ]] && ok=yes
    result "$1" "$ok" "$out"
}

report_checks() {
    echo "$((CHECKS - FAILURES)) passed, $FAILURES failed"
    [ "$FAILURES" -eq 0 ]
}

# check_status <name> <query> <GQLSTATE>
check_status() {
    local out ok=no
    out=$(gq "$2" 2>/dev/null) || true
    [[ "$out" == *"\"status_class\":\"$3\""* ]] && ok=yes
    result "$1" "$ok" "$out"
}

# check_row_set <name> <query> <row>...: exactly these rows, in any order.
check_row_set() {
    local name="$1" query="$2" out rows ok=no
    shift 2
    out=$(gq "$query" 2>/dev/null) || true
    rows=${out#*\"rows\":[}
    rows=${rows%%],\"additional_statuses\"*}
    if [[ "$out" == *'"status_class":"00000"'* ]] &&
        [ "$(sed 's/},{/}\n{/g' <<<"$rows" | sort)" = "$(printf '%s\n' "$@" | sort)" ]; then
        ok=yes
    fi
    result "$name" "$ok" "$out"
}

# check_write <name> <statement> <query> <exact rows array>: the statement
# succeeds and the query then returns these rows.
check_write() {
    local out ok=no
    out=$(gq "$2" 2>/dev/null) || true
    if [[ "$out" != *'"status_class":"00000"'* ]]; then
        result "$1" no "$out"
        return
    fi
    check_rows "$1" "$3" "$4"
}

# check_batch <name> <statements, one per line> <exact rows of the last>: every
# statement runs on one connection and must succeed.
check_batch() {
    local out ok=no
    if out=$(printf '%s\n' "$2" | gq - --batch 2>/dev/null); then
        [[ "${out##*$'\n'}" == *'"status_class":"00000"'*"\"rows\":$3,"* ]] && ok=yes
    fi
    result "$1" "$ok" "$out"
}
