#!/usr/bin/env bash
# 使用已经打包的应用和临时 CA，不占用开发服务器的固定端口。
set -euo pipefail
cd "$(dirname "$0")/.."
release=_build/prod/rel/card_game_server/lib
test -d "$release" || { echo "Run rebar3 as prod release first" >&2; exit 1; }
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
    halt().'

test_listener() (
    mode=$1
    coproc SERVER { erl -noshell -pa "$release"/*/ebin -eval '
        ok = application:load(card_game_server),
        case init:get_plain_arguments() of
            ["ws"] -> ok;
            ["wss"] ->
                File = filename:join(os:getenv("TEST_CERT_DIR"), "sys.config"),
                {ok, [Config]} = file:consult(File),
                ok = application:set_env(Config)
        end,
        ok = application:set_env(card_game_server, listen_port, 0),
        {ok, _} = application:ensure_all_started(card_game_server),
        io:format("~p~n", [ranch:get_port(gateway)]),
        io:get_line(""),
        ok = application:stop(card_game_server),
        halt().' -extra "$mode"; }
    pid=$SERVER_PID
    trap 'echo stop >&"${SERVER[1]}"; wait "$pid"' EXIT
    read -rt 15 port <&"${SERVER[0]}"
    [[ "$port" =~ ^[0-9]+$ ]]
    url="$mode://127.0.0.1:$port/ws"
    echo "Testing $url"
    NODE_EXTRA_CA_CERTS="$TEST_CERT_DIR/ca.crt" node scripts/check_transport.mjs "$url"
    NODE_EXTRA_CA_CERTS="$TEST_CERT_DIR/ca.crt" node scripts/protocol_smoke.mjs "$url"
)
test_listener ws
test_listener wss
