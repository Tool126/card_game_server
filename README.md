card_game_server
=====

基于 Erlang/OTP 的游戏服务端框架。

按启动顺序阅读 [当前项目工作流程](docs/current-workflow.md)。后续模块边界和实施顺序见 [实施计划](docs/implementation-plan.md)。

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

WebSocket 地址为 `ws://127.0.0.1:8080/ws`，客户端声明子协议 `card-game.v1`。每条二进制消息携带一个 `[Len:32/little][Cmd:16/little][RequestId:64/little][Protobuf Body]` 游戏包。`Len` 等于 `10 + Body` 字节数，`RequestId` 在响应中原样带回。

协议按 `Cmd div 100` 分组。客户端和服务端共用 [proto_100.proto](apps/card_game_server/proto/proto_100.proto) 和 [common.proto](apps/card_game_server/proto/common.proto)，编译时由 gpb 生成编解码模块。心跳请求和响应共用 `10010`，直接编码 `Proto_10010.Request`（空正文）或 `Proto_10010.Response`（服务器 Unix 秒数）。协议错误通过 `10099` 的 `Proto_10099.Response` 返回原命令号和错误码。

开发版旧命令 `1/2/3` 已停用。客户端需更新命令号和 Protobuf 定义，包头及子协议保持不变。详见[协议号表](docs/current-workflow.md#3-协议定义)和[固定字节样例](docs/current-workflow.md#12-应用层心跳)。

文本消息以 `1003` 关闭，超限消息以 `1009` 关闭。当前本地入口使用 `ws://`，WSS 接入在后续阶段实施。

运行 `rebar3 eunit` 检查协议单元测试。启动服务后，用 Node.js 22+ 执行固定字节客户端样例。

~~~sh
node scripts/protocol_smoke.mjs ws://127.0.0.1:8080/ws
~~~

在 `config/sys.config` 的 `card_game_server` 配置节中覆盖运行参数。以下是默认值。

```erlang
[
    {card_game_server, [
        {listen_ip, {127, 0, 0, 1}},
        {listen_port, 8080},
        {websocket_idle_timeout, 60000},
        {websocket_max_message_size, 65536}
    ]}
].
```

空闲超时单位为毫秒，消息大小单位为字节。端口设为 `0` 时由操作系统分配端口。修改配置后重新构建 release，也可以用 `RELX_CONFIG_PATH` 指向一份独立的 `sys.config` 文件。
