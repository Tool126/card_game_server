#!/usr/bin/env bash
# 使用已经打包的应用和临时 CA，不占用开发服务器的固定端口。
set -euo pipefail
cd "$(dirname "$0")/.."
release=_build/prod/rel/card_game_server/lib
server=_build/prod/rel/card_game_server/bin/card_game_server
test -x "$server" || { echo "Run rebar3 as prod release first" >&2; exit 1; }
if find "$release/card_game_server-"*/ebin \( -name '*_tests.beam' -o -name '*_SUITE.beam' \
    -o -name 'session_soak.beam' -o -name 'db_integration.beam' \) -print -quit | grep -q .; then
    echo "Test code found in production release" >&2
    exit 1
fi
test -f "$release/card_game_server-"*/priv/sql/001_create_roles.sql
test -f "$release/mysql-"*/ebin/mysql.beam
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
export TEST_CERT_DIR="$work/certs"
scripts/generate_dev_certs.sh "$TEST_CERT_DIR"

erl -noshell -pa "$release"/*/ebin -eval '
    Dir = os:getenv("TEST_CERT_DIR"),
    Cert = filename:join(Dir, "server.crt"),
    Key = filename:join(Dir, "server.key"),
    Other = filename:join(Dir, "ca.key"),
    Check = fun(K, Reason) -> {error, {invalid_config, tls_keyfile, Reason}} =
        gateway_tls:validate(Cert, K) end,
    Check(undefined, missing_path),
    Check(Key ++ ".missing", enoent),
    Check(Cert, invalid_pem),
    Check(Other, key_mismatch),
    ok = gateway_tls:validate(Cert, Key),
    {ok, [[{card_game_server, Wss}]]} = file:consult(filename:join(Dir, "sys.config")),
    lists:foreach(fun({Mode, Options}) ->
        Settings = [{listen_port, 0} | proplists:delete(listen_port, Options)],
        Config = [{card_game_server, Settings}],
        ok = file:write_file(filename:join(Dir, Mode ++ ".config"), io_lib:format("~p.~n", [Config]))
    end, [{"ws", [{transport, ws}]}, {"wss", Wss}]),
    halt().'

test_listener() (
    mode=$1
    # 用独立节点名和临时配置启动实际的 release，避免操作已有开发节点。
    export RELX_CONFIG_PATH="$TEST_CERT_DIR/$mode.config"
    export VMARGS_PATH="$work/$mode.args"
    export ERL_CRASH_DUMP="$work/$mode.dump"
    umask 077
    printf '%s\n' "-name transport_${mode}_$$_$RANDOM@127.0.0.1" "-setcookie $(openssl rand -hex 24)" \
        "-kernel inet_dist_use_interface {127,0,0,1}" > "$VMARGS_PATH"
    "$server" foreground > "$work/$mode.log" 2>&1 &
    pid=$!
    trap 'kill "$pid" 2>/dev/null || true; wait "$pid" || true' EXIT
    deadline=$((SECONDS + 20))
    until port=$("$server" eval 'undefined = application:get_env(card_game_server, ticket_verifier), ranch:get_port(gateway).' 2>/dev/null) && [[ "$port" =~ ^[0-9]+$ ]]; do
        if ! kill -0 "$pid" 2>/dev/null || (( SECONDS >= deadline )); then
            echo "Release startup or verifier check failed ($mode)" >&2
            exit 1
        fi
        sleep 0.2
    done
    url="$mode://127.0.0.1:$port/ws"
    echo "Testing $url"
    NODE_EXTRA_CA_CERTS="$TEST_CERT_DIR/ca.crt" node scripts/check_transport.mjs "$url"
    NODE_EXTRA_CA_CERTS="$TEST_CERT_DIR/ca.crt" node scripts/protocol_smoke.mjs "$url"
    "$server" stop
    wait "$pid"
    trap - EXIT
    if grep -Eq -- '-----BEGIN ([A-Z]+ )?PRIVATE KEY-----' "$work/$mode.log"; then
        echo "Private key in release log ($mode)" >&2
        exit 1
    fi
    node --input-type=module -e '
        import { createServer } from "node:net";
        const server = createServer();
        server.listen(Number(process.argv[1]), "127.0.0.1", () => server.close());
    ' "$port"
    echo "$mode release stopped and port released"
)
test_listener ws
test_listener wss
