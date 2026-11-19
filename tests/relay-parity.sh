#!/usr/bin/env bash
# Run both implementations against copies of the same incumbent-generated
# SQLite history. The wire client, event generation and assertions are MeTTa.
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
port=${RELAY_TEST_PORT:-17480}
trial=$(mktemp -d)
pid=
export RELAY_TEST_URL="ws://127.0.0.1:$port"
export RELAY_CONFIG="$trial/config.toml" RELAY_RUN_DIR="$trial/run"
cat > "$RELAY_CONFIG" <<EOF
[network]
address = "127.0.0.1"
port = $port
[gate]
relay_urls = ["$RELAY_TEST_URL"]
[authorization]
pubkey_whitelist = [
    "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
    "c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5",
    "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9"
]
EOF

stop() {
    if [ -n "$pid" ]; then
        kill -TERM "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        pid=
    fi
}
cleanup() {
    local status=$?
    stop
    if [ "$status" != 0 ] && [ -f "$trial/server.log" ]; then tail -n 35 "$trial/server.log" >&2; fi
    rm -rf -- "$trial"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

start() {
    local box=$1 path=$2
    export RELAY_DB="$path"
    if [ "$box" = native ]; then
        "$here/relay/run" > "$trial/server.log" 2>&1 &
    else
        "${RELAY_ORACLE_PYTHON:-python3}" -B -I "$here/relay/gated_relay.py" > "$trial/server.log" 2>&1 &
    fi
    pid=$!
    local i
    for ((i=0;i<160;i++)); do
        kill -0 "$pid"
        if curl --noproxy '*' -fsS "http://127.0.0.1:$port/health" > "$trial/health" 2>/dev/null; then break; fi
        sleep .025
    done
    grep -qx ok "$trial/health"
    curl --noproxy '*' -fsS -D "$trial/headers" -H 'Accept: application/nostr+json' "http://127.0.0.1:$port/" |
        jq -S . > "$trial/$box.info"
    grep -qi '^Content-Type: application/nostr+json' "$trial/headers"
    grep -qi '^Access-Control-Allow-Origin: \*' "$trial/headers"
}
exercise() {
    local phase=$1 marker=$2 count=$3
    if ! RELAY_TEST_CASE="$phase" "${CETTA_BIN:-cetta}" --lang petta --quiet "$here/tests/relay-native.metta" > "$trial/client.log"; then
        cat "$trial/client.log" >&2
        return 1
    fi
    if ! grep -qx "$marker" "$trial/client.log" || [ "$(grep -c '^[(]RELAY_ASSERT ' "$trial/client.log")" != "$count" ]; then
        cat "$trial/client.log"
        return 1
    fi
    sed -n '/^[(]RELAY_ASSERT /p' "$trial/client.log"
}

dump() {
    sqlite3 -readonly "$1" 'SELECT id,pubkey,kind,created_at,json(json) FROM events ORDER BY id;
                           SELECT id,k,v FROM tags ORDER BY id,k,v;'
}

fill_pressure() {
    sqlite3 "$1" "
    BEGIN;
    WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<320)
    INSERT INTO events
    SELECT printf('%064x',i),
           'c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5',
           3838, 1680000000+i, json_object('id',printf('%064x',i),'content',printf('%024576d',0))
    FROM n;
    INSERT INTO tags SELECT id,'t','bulk' FROM events WHERE created_at<1690000000;
    COMMIT;"
}

# Use the same indexed schema and keep the result size fixed while growing
# unrelated and older readable history. All times are from the wire client.
fill() {
    local count=$1 db=$2
    sqlite3 -readonly "$trial/source.db" ".backup '$db'"
    sqlite3 "$db" "
    BEGIN;
    WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<$count)
    INSERT INTO events
    SELECT printf('%064x',i),
           'f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9',
           3838, 1690000000+i,
           json_object('id',printf('%064x',i),'content','synthetic fixture row')
    FROM n;
    INSERT INTO tags
    SELECT id,'p', CASE WHEN created_at%10=0
      THEN 'c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5'
      ELSE pubkey END FROM events WHERE created_at<1700000000;
    INSERT INTO tags SELECT id,'t','topic' FROM events WHERE created_at<1700000000;
    COMMIT;
    ANALYZE;"
}
cpu_ticks() {
    local p
    for p in "$pid" $(ps --ppid "$pid" -o pid=); do
        awk '{ print $14+$15 }' "/proc/$p/stat"
    done | awk '{ count+=$1 } END { print count+0 }'
}
benchmark() {
    local size pair variant before after start end
    for size in 100 10000 100000; do
        fill "$size" "$trial/ladder.db"
        for pair in 1 2 3 4; do
            local order=(python native)
            if (( pair % 2 == 0 )); then order=(native python); fi
            for variant in "${order[@]}"; do
                sqlite3 -readonly "$trial/ladder.db" ".backup '$trial/$variant.db'"
                start "$variant" "$trial/$variant.db"
                if [ "$size" = 10000 ] && [ "$pair" = 1 ]; then
                    before=$(cpu_ticks)
                    start=$(date +%s%N)
                    sleep 5
                    after=$(cpu_ticks)
                    end=$(date +%s%N)
                    printf 'idle %s %s %s %s\n' "$variant" "$((after-before))" "$(getconf CLK_TCK)" "$((end-start))"
                fi
                RELAY_TEST_CASE=benchmark "${CETTA_BIN:-cetta}" --lang petta --quiet "$here/tests/relay-native.metta" > "$trial/client.log"
                if ! grep -qx BenchmarkComplete "$trial/client.log" ||
                    [ "$(grep -c '^[(]SUBSCRIPTION_NS ' "$trial/client.log")" != 40 ]; then
                    cat "$trial/client.log" >&2
                    return 1
                fi
                tr -d '()' < "$trial/client.log" |
                    awk -v size="$size" -v variant="$variant" -v pair="$pair" '
                    $1 == "SUBSCRIPTION_NS" { print "query",size,variant,pair,$2 }
                    $1 == "PUBLISH_NS" { print "publish",size,variant,pair,$2,$3 }'
                stop
                rm -f -- "$trial/$variant.db" "$trial/$variant.db-wal" "$trial/$variant.db-shm"
            done
        done
        rm -- "$trial/ladder.db"
    done
}

start python "$trial/source.db"
exercise seed SeedComplete 6
stop
if [ "${1:-}" = --benchmark ]; then benchmark; exit; fi
sqlite3 -readonly "$trial/source.db" ".backup '$trial/python.db'"
sqlite3 -readonly "$trial/source.db" ".backup '$trial/native.db'"
for variant in python native; do
    start "$variant" "$trial/$variant.db"
    exercise compare ParityComplete 21
    exercise reload ReloadComplete 4
    stop
    dump "$trial/$variant.db" > "$trial/$variant.rows"
done
diff -u "$trial/python.info" "$trial/native.info"
diff -u "$trial/python.rows" "$trial/native.rows"

start native "$trial/native.db"
exercise restart RestartComplete 2
stop
start python "$trial/native.db"
exercise restart RestartComplete 2
stop
fill_pressure "$trial/native.db"
for variant in python native; do
    start "$variant" "$trial/native.db"
    exercise pressure PressureComplete 5
    stop
done
printf '%s\n' 'Relay parity, persisted rows and native-to-Python rollback passed'
