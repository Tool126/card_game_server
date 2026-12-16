#!/usr/bin/env bash
# 生成仅供本机联调的 CA 和服务器证书。使用新目录，避免覆盖已有私钥。
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd -P)
target=${1:-"$root/_local/certs"}
mkdir -p "$(dirname "$target")"
mkdir -- "$target"
cd "$target"

openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 30 \
    -config /dev/stdin -subj "/CN=Card Game Local Development CA" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout ca.key -out ca.crt <<'CA'
[req]
distinguished_name=dn
[dn]
CA
openssl req -new -newkey rsa:2048 -nodes -subj "/CN=localhost" \
    -keyout server.key -out server.csr
openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key \
    -set_serial 1 -days 14 -sha256 -out server.crt -extfile /dev/stdin <<'EXT'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:localhost,IP:127.0.0.1
EXT
openssl verify -CAfile ca.crt -purpose sslserver -verify_hostname localhost server.crt

# release 启动时会切换工作目录，通过 Erlang 写入正确转义的绝对路径。
erl -noshell -eval '
    [Template] = init:get_plain_arguments(),
    {ok, [[{card_game_server, Options}]]} = file:consult(Template),
    Config = [{card_game_server, lists:map(fun
        ({tls_certfile, _}) -> {tls_certfile, filename:absname("server.crt")};
        ({tls_keyfile, _}) -> {tls_keyfile, filename:absname("server.key")};
        (Other) -> Other
    end, Options)}],
    ok = file:write_file("sys.config", io_lib:format("~p.~n", [Config])),
    halt().' -extra "$root/config/sys.wss.config.example"
printf 'Local WSS config: %s/sys.config\n' "$PWD"
