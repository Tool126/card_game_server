card_game_server
=====

基于 Erlang/OTP 的游戏服务端框架。

按启动顺序阅读 [当前项目工作流程](docs/current-workflow.md)。业务代码按功能放在 `src/mod/<业务名>/`，可从[网络协议处理模块](apps/card_game_server/src/mod/network/network_handler.erl)和[业务模块规范](docs/implementation-plan.md#业务模块规范)开始阅读。后续开发顺序见[实施计划](docs/implementation-plan.md)。

## 构建

```sh
rebar3 compile
rebar3 as prod release
```

## 本地运行

```sh
_build/prod/rel/card_game_server/bin/card_game_server foreground
```

在另一个终端检查服务状态并停止 release。

```sh
curl --fail http://127.0.0.1:8080/health/live
curl --fail http://127.0.0.1:8080/health/ready
_build/prod/rel/card_game_server/bin/card_game_server stop
```

WebSocket 地址为 `ws://127.0.0.1:8080/ws`，客户端声明子协议 `card-game.v2`。每条二进制消息携带一个 `[Len:32/little][Cmd:16/little][RequestId:64/little][Protobuf Body]` 游戏包。`Len` 等于 `10 + Body` 字节数，`RequestId` 在响应中原样带回。

协议按 `Cmd div 100` 分组。客户端和服务端共用 [proto_10.proto](apps/card_game_server/proto/proto_10.proto) 和 [common.proto](apps/card_game_server/proto/common.proto)，编译时由 gpb 生成编解码模块。心跳请求和响应共用 `1001`，直接编码 `Proto_1001.Request`（空正文）或 `Proto_1001.Response`（服务器 Unix 秒数）。协议错误通过 `1002` 的 `Proto_1002.Response` 返回原命令号和错误码。

升级客户端时请将子协议从 `card-game.v1` 切换为 `card-game.v2`，更新心跳和错误的命令号并重新生成消息类型。包头布局不变。详见[协议号表](docs/current-workflow.md#3-协议定义)和[固定字节样例](docs/current-workflow.md#12-应用层心跳)。

文本消息以 `1003` 关闭，超限消息以 `1009` 关闭。每次启动选择一种模式。默认本机调试使用 WS，需要 TLS 时按下文启用 WSS。

运行 `rebar3 eunit` 检查协议单元测试。启动服务后，用 Node.js 22+ 执行固定字节客户端样例。

~~~sh
node scripts/protocol_smoke.mjs ws://127.0.0.1:8080/ws
~~~

在 `config/sys.config` 的 `card_game_server` 配置节中覆盖运行参数。以下是默认值。

```erlang
[
    {card_game_server, [
        {transport, ws},
        {listen_ip, {127, 0, 0, 1}},
        {listen_port, 8080},
        {websocket_idle_timeout, 60000},
        {websocket_max_message_size, 65536}
    ]}
].
```

空闲超时单位为毫秒，消息大小单位为字节。端口设为 `0` 时由操作系统分配端口。修改配置后重新构建 release，也可以用 `RELX_CONFIG_PATH` 指向一份独立的 `sys.config` 文件。

## 本地 WSS

完整的迁移过程、协议号分配表、证书校验和故障排查见[协议编号与 WSS 改造详解](docs/protocol.md)。使用 Bash、OpenSSL、OTP 27 和 Node.js 22+。首次从旧版本切换时，建议在切换前运行 `rebar3 clean` 清理旧生成文件。

在项目根目录先构建 release。下面的脚本仅在本地证书目录不存在时生成开发证书和使用绝对路径的配置。

~~~sh
rebar3 as prod release
test -d _local/certs || scripts/generate_dev_certs.sh
RELX_CONFIG_PATH="$PWD/_local/certs/sys.config" \
    _build/prod/rel/card_game_server/bin/card_game_server foreground
~~~

在另一终端测试并停止服务。开发证书仅供本机使用。

~~~sh
curl --fail --cacert _local/certs/ca.crt https://localhost:8443/health/ready
NODE_EXTRA_CA_CERTS="$PWD/_local/certs/ca.crt" \
    node scripts/protocol_smoke.mjs wss://localhost:8443/ws
_build/prod/rel/card_game_server/bin/card_game_server stop
~~~

完整回归可运行 `rebar3 do clean, compile, eunit`、`rebar3 as prod release`、`scripts/test_transport.sh`。集成测试会自行生成临时 CA，在随机端口依次启动 WS 和 WSS，结束后清理临时文件。
