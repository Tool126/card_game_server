card_game_server
=====

基于 Erlang/OTP 的游戏服务端框架。

按启动顺序阅读 [当前项目工作流程](docs/current-workflow.md)。[网关](apps/card_game_server/src/gateway/)负责 HTTP、WS 和 WSS 接入。[协议层](apps/card_game_server/src/protocol/)负责拆包、编解码和分组。业务代码放在 `src/mod/<业务名>/`，例如 [session_handler](apps/card_game_server/src/mod/session/session_handler.erl) 将登录请求转交给 [session](apps/card_game_server/src/mod/session/session.erl)。详见[业务模块规范](docs/implementation-plan.md#业务模块规范)。后续开发顺序见[实施计划](docs/implementation-plan.md)。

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

协议按 `Cmd div 100` 分组。客户端和服务端共用 [proto_10.proto](apps/card_game_server/proto/proto_10.proto) 和 [common.proto](apps/card_game_server/proto/common.proto)，编译时由 gpb 生成编解码模块。心跳请求和响应共用 `1001`，直接编码 `Proto_1001.Request`（空正文）或 `Proto_1001.Response`（服务器 Unix 秒数）。协议和业务错误统一通过 `1002` 的 `Proto_1002.Response` 返回原命令号和错误码。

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
        {mysql, disabled},
        {transport, ws},
        {listen_ip, {127, 0, 0, 1}},
        {listen_port, 8080},
        {websocket_idle_timeout, 60000},
        {session_lifetime_ms, 86400000},
        {session_resume_window_ms, 60000},
        {websocket_max_message_size, 65536}
    ]}
].
```

空闲超时允许 1000～86400000 毫秒，单条消息上限允许 529～16777216 字节，含包头。超出范围时服务会拒绝启动。端口设为 `0` 时由操作系统分配端口。修改配置后重新构建 release，也可以用 `RELX_CONFIG_PATH` 指向一份独立的 `sys.config` 文件。

`session_lifetime_ms` 从登录登记成功时开始计算，默认 24 小时，允许 1000～4294967295 毫秒。心跳可以避免连接空闲超时，无法延长会话有效期。

`session_resume_window_ms` 控制意外断线后的恢复窗口，默认 60 秒，取值范围同上。实际截止时间取恢复窗口和原会话期限中较早的一个。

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

## MySQL 基础设施

默认关闭，原有 WS 和 WSS 启动命令仍然可用。批次 11 新增[连接池](apps/card_game_server/src/db/)、[建表 SQL](apps/card_game_server/priv/sql/001_create_roles.sql) 和[配置示例](config/sys.mysql.config.example)。批次 12 接入[角色加载](apps/card_game_server/src/mod/role/role_db.erl)。启用后，`1101` 验证成功再查库，缺少角色时自动创建。`2001` 通常从在线角色进程读取。批次 13 接入[进度更新事务](docs/mysql.md#进度更新事务)，由服内业务调用 `role:update_progress/4`。已有开发库需要为游戏账号补齐 `roles` 表的 UPDATE 权限。

本机有 MySQL 8.4 完整二进制目录时，可运行以下独立验收。脚本创建临时实例，在本机随机端口验证建表、参数化查询、事务回滚、版本冲突、提交回执丢失、断库恢复、WSS 并发建角和重启后加载进度，结束后清理。默认从 `_local/mysql84` 读取程序，其他位置可设置 `MYSQL_BASEDIR`。详见[配置、启动及故障处理](docs/mysql.md)。

~~~sh
scripts/test_mysql.sh
~~~

## 登录与角色测试

[proto_11.proto](apps/card_game_server/proto/proto_11.proto) 定义了登录 `1101`、登出 `1102`、断线恢复 `1103`、失效通知 `1104` 和顶号通知 `1105`。同一账号由最后成功登录的连接持有。登出保留连接并清除恢复资格。详见[会话流程](docs/current-workflow.md#实验四两个客户端登录同一账号)。

**新老玩家都只发一次 `1101`**。客户端通过 WSS 提交 1～512 字节的 ticket。服务端验证凭据取得 `RoleId`，首次登录自动创建角色，已有角色保留原进度。先按 ID 启动或复用唯一角色进程，数据就绪且绑定成功才返回 `role_id` 和 `resume_token`。如果角色服务不可用，返回 `ROLE_UNAVAILABLE = 15`，可在原连接重试。

默认由 [role_mgr](apps/card_game_server/src/mod/role/role_mgr.erl) 在内存中保存记录，管理器或服务重启后记录丢失。启用 MySQL 后，重启需重新发 `1101` 登录，服务端会读回原有资料。数据库不可用时登录返回 `ROLE_UNAVAILABLE`，不会在内存中新建角色。同号接管复用 [role](apps/card_game_server/src/mod/role/role.erl) 进程并更换绑定引用。登出或恢复窗口结束后释放进程，记录保留。

**意外断线**后，在新 WSS 连接上发送 `1103` 和上次收到的 32 字节 `resume_token`。成功时复用原角色进程，客户端立即换用新凭据。收到 `SESSION_ACTIVE = 17` 表示旧连接仍在线，可稍后重试。收到 `INVALID_RESUME_TOKEN = 16` 或丢失成功回包时，重新用 ticket 登录。主动发送 WebSocket 关闭帧、登出、顶号、失效或重启后，旧凭据均不可恢复。

**会话失效**时服务端先撤权，再尝试推送 `1104` 并关闭对应连接。会话到期为 `EXPIRED`（关闭码 `4002`），角色进程退出为 `ROLE_DOWN`（关闭码 `1011`）。即使推送丢失，客户端也要在新连接上重新登录。

**查询自己的角色**。登录后发送 [proto_20.proto](apps/card_game_server/proto/proto_20.proto) 定义的 `2001` 空请求。服务端按连接身份返回角色 ID、名字、等级、经验和创建时间。未登录、登出或绑定已被替换时返回 `INVALID_STATE`，查询超时返回 `ROLE_UNAVAILABLE`。详见[客户端字节样例](docs/protocol.md#20-组的角色查询)。

**客户端升级**请从同一版本的 `common.proto`、`proto_10.proto`、`proto_11.proto` 和 `proto_20.proto` 重新生成类型，移除独立注册请求。旧命令 `1106` 现在返回 `UNKNOWN_COMMAND`。握手仍用 `card-game.v2`，登录和恢复成功都返回字段 2 的 `role_id` 和字段 3 的 `resume_token`，登出成功正文为空。失败按 `1002` 解析错误码。

**异常处理**请同步更新 `common.proto`。认证超时或登录登记已取消时返回 `AUTH_UNAVAILABLE = 10`，可在原连接稍后重试。登录、恢复或登出结果不确定时返回 `SESSION_UNAVAILABLE = 11`，随后以 WebSocket 码 `1011` 关闭，客户端需要重连并重新登录。业务返回非法错误码时统一回 `INTERNAL_ERROR = 12`。详见[客户端约定](docs/protocol.md#11-组的客户端约定)。

`/health/live` 检查 HTTP 接入。`/health/ready` 依次检查 `session_mgr`、`role_mgr`、`role_sup`，启用 MySQL 时还会实际查询角色表和版本记录。每项最多等待 200 毫秒，任一缺失、不可用或超时返回 HTTP 503。就绪检查不校验账号验证器。

运行 `rebar3 ct` 会用临时证书、随机端口和合成身份启动本机 WSS 服务。[session_smoke.mjs](scripts/session_smoke.mjs) 验证并发首次登录、角色查询、接管、失效、断网和空闲超时后的恢复。[session_load.mjs](scripts/session_load.mjs) 默认使用 100 条连接，服务端同步检查绑定、角色进程、监控和定时器。Common Test 还覆盖监督树重启、就绪检查与停机回收。

正式包未接真实账号系统，格式有效的登录请求在 WS 下返回 `WSS_REQUIRED`，WSS 下缺少验证器时返回 `AUTH_UNAVAILABLE`。

### 回归与本机负载测试

~~~sh
rebar3 do clean, compile, eunit
rebar3 ct
rebar3 as prod release
scripts/test_transport.sh
~~~

最后一步使用发行包启动脚本，分别启动 WS 和 WSS，检查协议、登录拒绝、临时证书和停止后的端口释放。需要 Node.js 22+、Bash 和 OpenSSL。

下列两项可独立运行。第一项用真实 WSS 分档测试 100、500、1000 条连接，请预留足够的文件描述符。第二项在独立 Erlang 虚拟机中直接调用会话业务函数，约 10 分钟完成 1000 轮登录、掉线、恢复、查询、登出。测量方式和结果见[批次 10 验收记录](docs/session-plan.md#批次-10-阶段联调与验收)。

~~~sh
SESSION_LOAD_FULL=1 rebar3 ct --suite=apps/card_game_server/test/session_SUITE --case=load

rebar3 as test compile
erl -noshell -pa _build/test/lib/*/ebin _build/test/lib/card_game_server/test -s session_soak run -s init stop
~~~
