# 从启动到第一条心跳，读懂卡牌游戏服务端

**普通客户端可以连上服务器发心跳，测试客户端还可以通过 WSS 登录、查询角色、登出、顶号、断线恢复和接收会话失效通知。** 下面先用心跳讲解通用流程，再用[双客户端登录实验](#实验四两个客户端登录同一账号)讲解会话。首次登录会自动创建角色，默认放在内存，启用 MySQL 时写入数据库。登录成功时，角色进程已经运行并绑定到当前连接。正式账号系统和卡牌对局还没有接入。

假设你要写游戏的启动界面。界面上有四行字，默认服务能让前两行亮起来。

| 界面想显示什么 | 客户端需要看到什么 | 当前结果 |
| --- | --- | --- |
| 已连接 | WebSocket 握手成功，双方选定 `card-game.v2` | 能做到 |
| 服务器时间 | 发送 `1001`，读出响应里的 `server_time` | 能做到 |
| 登录成功 | 发送 `1101`，收到角色 ID 和恢复凭据 | 测试环境可用，首次自动建角，随后绑定会话 |
| 我的角色 | 发送 `2001`，收到角色资料 | 登录后可用，由当前角色进程读取 |

整篇跟着同一条请求走。客户端问“现在几点了”，用 `1001` 表示要做的事，用 `42` 标记这一次提问。等响应回来，我们要知道谁收到了问题、哪行 Erlang 取了时间、客户端怎么认出这是给自己的回答。

本篇从默认的本机 WS 模式讲起。要亲手生成证书、运行 WSS 并对照新旧协议，请看[协议编号与 WSS 改造详解](protocol.md)。

**阅读路线**

- 想先看到结果，跟着 [第 1 节](#1-先跑一次) 操作。看完一次收发后，再读 [架构图](#2-项目架构)。
- 想知道代码怎么跑起来，从 [编译与打包](#4-编译与打包) 读到 [端口与路由](#8-端口与路由)。
- 想从字节追到代码，从 [协议定义](#3-协议定义) 跳到 [WebSocket 握手](#10-websocket-握手)，跟到 [心跳回包](#12-应用层心跳)。
- 想动手改几个数字试试，读 [错误回包](#13-发错了会怎样) 和 [Erlang 实验](#14-只用-erlang-做实验)。最后记得 [停止服务](#15-停止服务)。

## 1. 先跑一次

在项目根目录打开两个终端。能看到 `apps/`、`config/`、`scripts/`、`rebar.config` 就找对了。下面用 Bash，本地验证使用 Erlang/OTP 27、rebar3 3.28.1 和 Node.js 22。Node.js 用来运行测试客户端，服务端本身用 Erlang 运行。首次构建需要能下载项目依赖。

### 终端 A 负责启动服务端

~~~sh
rebar3 compile
rebar3 eunit
rebar3 as prod release
_build/prod/rel/card_game_server/bin/card_game_server foreground
~~~

前两步把代码编译好并运行单元测试。测试结束时，确认输出中有 `0 failures`。第三步生成一个能独立启动的目录，叫 **release**。最后一行才真正启动服务。`foreground` 会占用这个终端，暂时没有新输出也很正常，保持它打开。

### 终端 B 负责扮演客户端

~~~sh
curl --fail http://127.0.0.1:8080/health/live
curl --fail http://127.0.0.1:8080/health/ready
node scripts/protocol_smoke.mjs ws://127.0.0.1:8080/ws
~~~

`127.0.0.1` 表示本机，`8080` 是服务监听的端口号。前两条命令各发一次 HTTP 请求，分别打印 `live` 和 `ready`。最后一条运行仓库里的 [测试客户端](../scripts/protocol_smoke.mjs)，建立一条 WebSocket 连接，依次发 16 条消息，检查回包，最后主动断开。

下面摘自一次本地运行，左边是客户端给用例起的名字，右边是它收到的游戏包，用十六进制显示。

~~~text
heartbeat              10000000e9032a000000000000000887cf84d906
short header           0c000000ea0300000000000000001001
unknown command        0f000000ea032a0000000000000008eb071004
heartbeat after errors 10000000e9032b000000000000000887cf84d906
~~~

第一行问时间，最后一行再问一次。中间的错误是脚本故意触发的，脚本会逐条核对错误码。时间会变，你看到的末尾几字节通常与上面不同。**脚本能走到最后一条心跳并正常退出，说明错误之后同一条连接仍然可用。**

如果只想先体验一下，可以直接跳到[第 15 节](#15-停止服务)关服。继续往下做实验时，请让终端 A 保持运行。

## 2. 项目架构

### 先分清客户端、服务端和双方约定

客户端是主动连接、发请求、读结果的程序。现在由 Node.js 脚本扮演，以后可以换成真正的游戏界面。服务端是一直运行、等候连接、处理消息的 Erlang 程序。两边可以用不同语言，只要能按同一套规则解释收到的字节。

~~~text
客户端程序                                        Erlang 服务端
    │                                                 │
    │ ── 建立到 127.0.0.1:8080 的 TCP 连接 ──────────▶ │ Ranch 接受连接
    │ ── 用 HTTP 请求将 /ws 升级为 WebSocket ────────▶ │ Cowboy 选择处理模块
    │ ◀─ 101，选定 card-game.v2 ───────────────────── │
    │                                                 │
    │ ── 二进制消息，Cmd 1001，RequestId 42 ────────▶ │ 解包、查表、读取时间
    │ ◀─ 二进制消息，Cmd 1001，RequestId 42，时间 ─── │
    │ ── 同一条连接还可以再发请求 ───────────────────▶ │
    │ ── 关闭连接 ──────────────────────────────────▶ │ 这一条连接结束
    │                                                 │ 端口仍在等其他客户端
~~~

TCP 在这里提供按顺序传输的字节流。WebSocket 让双方在一条连接上连续收发一条条消息。游戏代码约定每条二进制消息里放一个完整游戏包。至于这条消息有什么用，由游戏协议里的 `Cmd` 决定。

### 读源码时，分清模块和进程

**模块是一组函数，进程是正在执行代码、有自己邮箱的运行单位。** 你看到 `network_handler:handle(...)` 时，先按普通函数调用理解。当前心跳从解包到读时间再到回包，都在这条 WebSocket 连接的处理进程中完成。调用另一个模块的函数不会自动创建新进程。

下面从“谁长期运行”和“收到消息时调用谁”两个角度看同一个服务。图中省略了部分框架内部进程。

~~~text
运行中的进程关系（简化）
card_game_server_sup                 顶层监督进程
├── role_mgr                        管理内存记录或选择 MySQL 读写路径
├── session_mgr                     所有连接共享的账号登记
├── role_sup                        按 ID 监督角色进程，刚启动时没有子进程
├── Ranch 网关监督子树
│   ├── 监听与接收连接的进程
│   ├── 客户端 A 的连接处理进程       自己的 State
│   └── 客户端 B 的连接处理进程       自己的 State
└── db_pool                         启用 MySQL 时管理连接和执行 SQL 的临时任务

一条连接处理心跳时的函数调用
websocket_handle/2
└── protocol:handle_binary/2
    └── dispatch/4
        ├── mapping:lookup/1
        ├── protocol_codec:decode_request/3 → proto_10_pb:decode_msg/2
        ├── network_handler:handle/3 → network:heartbeat/0
        ├── protocol_codec:encode_response/3 → proto_10_pb:encode_msg/2
        └── packet/3
~~~

`handle/3` 的 `3` 表示它接收三个参数。`State` 是连接处理器交给下一次回调的数据。每条连接独立保存传输方式、建立时间和阶段。心跳保持这份状态不变。登录后才会加上角色 ID、角色进程 PID 和绑定引用。

### 网关、协议和业务怎么分工

| 目录 | 职责 | 处理请求时做什么 |
| --- | --- | --- |
| [src/gateway/](../apps/card_game_server/src/gateway/) | HTTP、WS、WSS 接入 | Cowboy 将二进制消息交给 `websocket_handler`，由它收发数据 |
| [src/protocol/](../apps/card_game_server/src/protocol/) | 游戏包头、按组分发和 Protobuf 编解码 | `mapping` 通过 `Cmd div 100` 选出 handler 和编解码模块 |
| [src/mod/network/](../apps/card_game_server/src/mod/network/) | 第 10 组网络协议 | `network_handler` 把 1001 交给 `network:heartbeat/0` 读取服务器时间 |
| [src/mod/session/](../apps/card_game_server/src/mod/session/) | 第 11 组账号会话 | `session_handler` 把 1101 交给 `session:login/2` 核对状态和凭据，首次自动建角，再由 `session_mgr` 登记连接 |
| [src/db/](../apps/card_game_server/src/db/) | MySQL 连接与查询 | 顶层直接监督连接池，`db_pool` 分配连接，`db` 提供配置校验、就绪检查和参数化查询 |
| [src/mod/role/](../apps/card_game_server/src/mod/role/) | 角色数据与进程 | `role_mgr` 提供统一的初始化、读取和进度更新接口，`role_db` 负责角色 SQL，`role_sup` 按需为每个 ID 启动一个 `role`，`role_handler` 把 2001 交给 `role:query/1` |

客户端请求和进程通知走两条路径。

~~~text
客户端发 1101 → websocket_handle/2 → protocol → session_handler:handle/3 → session:login/2
客户端发 2001 → websocket_handle/2 → protocol → role_handler:handle/3 → role:query/1
管理器通知失效或顶号 → websocket_info/2 → session:matches_binding/2 → 匹配后发送 1104 或 1105 并关闭
~~~

`session_handler` 只导出 `handle/3`，由协议层直接调用。比如 WSS 登录凭据无效时，`session:login/2` 返回 `{error, 'INVALID_TICKET'}`。handler 原样返回这个元组，协议层统一封装成 `1002`，正文为 `#{cmd => 1101, code => 'INVALID_TICKET'}`。这次请求的编号保持不变。只有成功时才会收到 `1101` 和角色 ID。真正接收连接进程监控消息 `DOWN` 的是 `session_mgr`，它实现了 gen_server 的 `handle_info/2` 回调。

例如，想改登录条件，就去看 `session.erl`。想查命令号对应哪个函数，就去看 `session_handler.erl`。这两个模块的函数都由连接进程调用。会话模块里的 `session_mgr` 是独立的 gen_server。后续业务沿用[业务模块规范](implementation-plan.md#业务模块规范)。

### 去哪一个文件找答案

源码在 [apps/card_game_server/src/](../apps/card_game_server/src)。下面每一项都可以点进对应文件，生成文件在编译后出现。

应用名是 `card_game_server`，启动命令和配置沿用这个名字。`core/` 下的应用入口、顶层监督进程和配置模块保留应用名前缀，其他模块按职责使用短名。Erlang 模块的文件名与 `-module(...)` 里的名字一致。目录只方便人找文件，调用时直接写 `mapping:lookup(1001)`。同一个 Erlang 节点上各目录共享模块名，新增模块时要避免和已有模块或依赖重名。

| 你想查什么 | 位置与入口 |
| --- | --- |
| 应用依赖谁、从哪里开始运行 | [card_game_server.app.src](../apps/card_game_server/src/card_game_server.app.src) 的 `applications`、`mod` 和 `env` |
| 启动后最先做什么 | [core/card_game_server_app.erl](../apps/card_game_server/src/core/card_game_server_app.erl) 的 `start/2` |
| 端口填错了在哪里报错 | [core/card_game_server_config.erl](../apps/card_game_server/src/core/card_game_server_config.erl) 的 `load/0` |
| WSS 启动前谁检查证书和私钥 | [gateway/gateway_tls.erl](../apps/card_game_server/src/gateway/gateway_tls.erl) 的 `validate/2` |
| 谁负责启动和管理网关 | [core/card_game_server_sup.erl](../apps/card_game_server/src/core/card_game_server_sup.erl) 的 `init/1` |
| `/ws` 和 `/health/live` 在哪里注册 | [gateway/gateway.erl](../apps/card_game_server/src/gateway/gateway.erl) 的 `child_spec/1` |
| 谁回复 `live`、`ready` | [gateway/health_handler.erl](../apps/card_game_server/src/gateway/health_handler.erl) 的 `init/2` |
| 谁接收一条游戏消息 | [gateway/websocket_handler.erl](../apps/card_game_server/src/gateway/websocket_handler.erl) 的 `websocket_handle/2` |
| 包长怎么算，错误怎么回 | [protocol/protocol.erl](../apps/card_game_server/src/protocol/protocol.erl) 的 `handle_binary/2`、`packet/3`、`error_response/4` |
| `1001` 为什么交给 `network_handler` | [protocol/mapping.erl](../apps/card_game_server/src/protocol/mapping.erl) 的 `lookup/1` |
| 时间从哪里来 | [mod/network/network.erl](../apps/card_game_server/src/mod/network/network.erl) 的 `heartbeat/0` |
| 谁处理登录、恢复和登出 | [session.erl](../apps/card_game_server/src/mod/session/session.erl) 的 `login/2`、`resume/2` 和 `logout/1` |
| 谁判断账号属于哪条连接 | [session_mgr.erl](../apps/card_game_server/src/mod/session/session_mgr.erl) 的 `handle_call/3` 与 `release/4` |
| 会话消息在哪里定义 | [proto_11.proto](../apps/card_game_server/proto/proto_11.proto) |
| 如何查询自己的角色 | [proto_20.proto](../apps/card_game_server/proto/proto_20.proto)、[role_handler.erl](../apps/card_game_server/src/mod/role/role_handler.erl) 和 [role.erl](../apps/card_game_server/src/mod/role/role.erl) |
| 消息结构、错误码在哪里定义 | [proto_10.proto](../apps/card_game_server/proto/proto_10.proto) 和 [common.proto](../apps/card_game_server/proto/common.proto) |
| 谁把 Erlang map 转成字节 | `src/generated/proto_10_pb.erl`，由 gpb 生成，心跳调用 `encode_msg/2` 和 `decode_msg/2` |

## 3. 协议定义

### 这条请求只有 14 个字节

`1001` 是心跳。只要告诉服务器“我要心跳”就够了，无需额外参数。客户端把下面 14 个字节作为一条 WebSocket **二进制消息**发出。每两个十六进制数字代表一个字节，空格用来帮助阅读。

~~~text
0A 00 00 00  |  E9 03  |  2A 00 00 00 00 00 00 00  |  空
   Len       |   Cmd   |         RequestId         |  Body
   10        |  1001  |            42             |  0 字节
~~~

| 从第 0 字节开始数 | 名称 | 占用 | 回答的问题 |
| --- | --- | --- | --- |
| 0～3 | Len | 4 字节 | 读完这个字段，后面应该还有多少字节 |
| 4～5 | Cmd | 2 字节 | 这是什么操作 |
| 6～13 | RequestId | 8 字节 | 这是哪一次请求 |
| 14 起 | Body | 可变 | 这次操作需要携带哪些具体数据 |

固定包头一共 `4 + 2 + 8 = 14` 字节。`Len` 只计算它自己后面的部分，所以空正文时 `Len = 2 + 8 + 0 = 10`。完整游戏包的大小始终等于 `4 + Len`。默认上限 65536 字节留给正文的空间为 `65536 - 14 = 65522` 字节。

用你熟悉的 Erlang 表达同一件事，结果是完全相同的 14 个字节。

~~~erlang
<<10:32/little, 1001:16/little, 42:64/little>>.
%% <<10,0,0,0,233,3,42,0,0,0,0,0,0,0>>
~~~

`32`、`16`、`64` 的单位是**位**，8 位等于 1 字节。`little` 表示小端，低位字节先写。拿 `E9 03` 试算，`E9` 是十进制 233，`03` 是十进制 3，所以命令号是 `233 + 3 × 256 = 1001`。这份包头使用无符号整数，没有额外的魔数字段。

### 自定义协议和 Protobuf 怎么一起用

**自定义包头说明这是什么消息，Protobuf 约定正文里的数据怎么写。** 本项目的 `.proto` 文件只描述正文。把整条 14 字节的请求都交给 Protobuf 解码，会把包头也当成正文字段读进去。

~~~protobuf
message Proto_1001 {
  message Request {}

  message Response {
    int64 server_time = 1; // Unix 秒
  }
}

// 1002 协议和业务共用的错误响应。无法信任包头时，cmd 和包头中的 RequestId 均为 0。
message Proto_1002 {
  message Response {
    uint32 cmd = 1;
    ErrorCode code = 2;
  }
}
~~~

外层 `Proto_1001` 把这条命令的请求和响应定义放在一起。两端直接编解码内部的 `Request` 或 `Response`，因此没有增加一层数据，原有字段编号和网络字节保持不变。`Proto_1002` 只由服务端发送，只定义 `Response`。

在 `int64 server_time = 1` 里，`int64` 是数据类型，`server_time` 是字段名，`1` 是这个字段在消息里的编号。服务器时间的实际值来自运行时。字段号在不同消息里可以重复，所以 `Proto_1002.Response` 的字段 1 可以是 `cmd`。

| 包头 Cmd | 方向 | 正文类型 | 对应的 Erlang 数据示例 |
| --- | --- | --- | --- |
| 1001 | 客户端发给服务端 | `Proto_1001.Request` | `#{}` |
| 1001 | 服务端发给客户端 | `Proto_1001.Response` | `#{server_time => 1700000000}` |
| 1002 | 仅服务端发给客户端 | `Proto_1002.Response` | `#{cmd => 1003, code => 'UNKNOWN_COMMAND'}` |

会话组使用同样的包头。`1101` 登录、`1102` 登出和 `1103` 恢复都有 Request 和 Response。登录与恢复成功都带字段号 2 的 `role_id` 和字段号 3 的 `resume_token`。登出成功只发 14 字节包头。`1104`（失效）和 `1105`（顶号）只定义 Push，供服务端主动通知旧连接。参见[完整协议编号表](protocol.md#2-怎样给功能分配编号)。

**同一个命令号怎么分清请求和回答？** 服务端收到客户端的 `1001`，按 `Proto_1001.Request` 解码。客户端收到服务端的 `1001`，按 `Proto_1001.Response` 解码。类型名称不会写入包头。两端都要遵守方向约定，同号消息无法仅凭包头判断发送者原本想编码哪种正文。

**连续问两次时间怎么区分？** 两次都用 `1001`，第一次用 `RequestId = 42`，第二次用 `43`。服务端原样回填。客户端可以用它找到对应的等待项。当前服务端只检查请求 ID 非零，没有保存已用 ID 或做重复请求去重。`0` 用于主动推送，无法关联请求的错误也会用到它。

按功能划分协议号，`1001 div 100 = 10` 决定分组，`1001 rem 100 = 1` 是组内编号。这里增加了 RequestId 并改用 Protobuf 正文，旧 bwgame 客户端无法直接互通。早期开发版使用的 `1/2/3` 号命令也已经停用。

## 4. 编译与打包

回到终端 A 的前三条命令。你写的是文本文件，Erlang 虚拟机执行的是编译得到的 `.beam` 文件。**rebar3** 是本项目用来下载依赖、执行生成器、编译、跑测试和打包的工具。

~~~text
手写的 proto/common.proto、proto/proto_10.proto、proto/proto_11.proto、proto/proto_20.proto
       │  gpb 根据消息定义生成 Erlang 函数
       ▼
生成 common_pb、proto_10_pb、proto_11_pb、proto_20_pb        手写的 Erlang 模块
       └───────────────────┬───────────────────────┘
                           ▼ 编译
                    各模块的 .beam 文件
                           │ 加上应用清单、依赖、运行时、配置和启停脚本
                           ▼
                _build/prod/rel/card_game_server/
~~~

- [根目录 rebar.config](../rebar.config) 声明 Cowboy、Ranch、gpb 插件和 release。运行依赖实际解析的版本记录在 [rebar.lock](../rebar.lock)。
- [应用内 rebar.config](../apps/card_game_server/rebar.config) 在编译前执行 `protobuf compile`。`{i, "proto"}` 指定输入目录，`{o_erl, "src/generated"}` 指定输出目录，`"_pb"` 是生成模块名的后缀。`maps` 让编解码函数使用 Erlang map 表达消息。
- `rebar3 eunit` 运行[协议测试](../apps/card_game_server/test/protocol_tests.erl)。它可以直接调用协议模块，检查字节和返回值，无需先监听 8080。
- `rebar3 as prod release` 使用 prod 构建配置打包。`bin/card_game_server` 是操作脚本，`lib/` 里有编译后的应用和依赖，`releases/0.1.0/` 里有启动所需的配置副本。运行这条构建命令本身不会把服务发布到网络上。

**为什么写了 `.proto` 还会多出 `_pb.erl`？** 前者写下“心跳响应有一个整数”，后者提供“这个整数怎样转成字节，又怎样读回来”的 Erlang 函数。比如在 `proto_10.proto` 中定义 `Proto_1001.Response` 后，代码就能调用下面的函数。

~~~erlang
proto_10_pb:encode_msg(#{server_time => 1700000000}, 'Proto_1001.Response').
%% <<8,128,226,207,170,6>>
~~~

改消息结构时改 `.proto` 再编译。`src/generated/` 被 Git 忽略，执行 `rebar3 clean` 时生成物会被清理。客户端可以用相同定义生成自己语言的编解码代码。本仓库的 Node.js 样例直接使用固定字节，单独解析心跳时间，便于交叉检查服务端的结果。

## 5. 服务从哪里开始运行

执行 `foreground` 后，脚本启动 Erlang 虚拟机。**OTP** 是 Erlang 提供的一套组织应用、启动进程和管理故障的框架。这里先记住一个用法，项目按照约定提供函数，OTP 在合适的时候调用它们。这样的函数叫回调。

~~~text
bin/card_game_server foreground
  → 启动 Erlang 虚拟机，读取发布包的启动信息和配置
  → OTP 启动依赖和 card_game_server 应用
  → card_game_server_app:start(normal, [])
      → card_game_server_config:load()
      → card_game_server_sup:start_link(Config)
          → OTP 调用 card_game_server_sup:init(Config)
              → gateway:child_spec(Config)
          → role_mgr:start_link(Storage) 启动角色数据管理器
          → session_mgr:start_link(Lifetime, Window) 传入会话有效期和恢复窗口
          → role_sup:start_link() 启动角色监督进程
          → 再启动 Ranch 网关子树
              → 监听本机 8080 端口，等待客户端
          → 可选的 db_pool:start_link(Mysql) 启动连接池，异步建连
~~~

### 谁决定先调用哪个函数

看 [应用清单](../apps/card_game_server/src/card_game_server.app.src) 里的两项。这里摘出关键字段，省略其余内容。

~~~erlang
{applications, [kernel, stdlib, crypto, ssl, mysql, ranch, cowboy]},
{mod, {card_game_server_app, []}}
~~~

`applications` 列出本应用依赖的其他应用。`mod` 给出回调模块和传给它的参数。于是正常启动时，OTP 调用 [card_game_server_app](../apps/card_game_server/src/core/card_game_server_app.erl) 的 `start(normal, [])`。

~~~erlang
start(_StartType, _StartArgs) ->
    case card_game_server_config:load() of
        {ok, Config} ->
            card_game_server_sup:start_link(Config);
        {error, _Reason} = Error ->
            Error
    end.
~~~

这个函数只有两个走向。拿到配置，就启动顶层监督进程，成功时把 `{ok, Pid}` 交回 OTP，`Pid` 是进程标识。拿到错误，就原样交回 OTP，后面的监听步骤不会执行。

### 怎样确认这台虚拟机在运行

在终端 B 里给启动脚本的路径起个短名字。以下使用 `"$server"` 的命令都在这个终端执行，换终端后需要重新赋值。

~~~sh
server=_build/prod/rel/card_game_server/bin/card_game_server
"$server" ping
~~~

本地响应为 `pong`。它表示发布脚本能联系到这个 Erlang 节点。要确认玩家可以通过游戏协议得到回答，还要检查 `/ws`。后面的 `eval` 命令会让运行中的节点计算一段 Erlang 表达式并打印结果，方便观察它的实际状态。

## 6. 配置如何进入程序

默认值在应用清单的 `env` 中。[config/sys.config](../config/sys.config) 当前为 `[{card_game_server, []}].`，没有覆盖默认值。[config/vm.args](../config/vm.args) 用来设置虚拟机参数，例如节点名。修改源配置后要重新打包并重启，运行中的服务不会自动重读仓库里的源文件。

[配置模块](../apps/card_game_server/src/core/card_game_server_config.erl) 用 `application:get_env(card_game_server, Key, undefined)` 逐项读值，再用函数检查它是否合法。例如读到 `listen_port` 的值 `8080`，`valid_port(8080)` 返回 `true`，就通过 `Config#{Key => Value}` 把它存入 map。

~~~sh
"$server" eval 'card_game_server_config:load().'
~~~

本机输出整理换行后如下。

~~~erlang
{ok, #{
    mysql => disabled,
    transport => ws,
    listen_ip => {127, 0, 0, 1},
    listen_port => 8080,
    websocket_idle_timeout => 60000,
    session_lifetime_ms => 86400000,
    session_resume_window_ms => 60000,
    websocket_max_message_size => 65536
}}
~~~

| 配置项 | 对使用者有什么影响 | 代码接受的值 |
| --- | --- | --- |
| `mysql` | 默认关闭。启用后检查配置和口令，连接池异步建连 | `disabled` 或[数据库配置 map](mysql.md) |
| `transport` | 默认 `ws`，选择 `wss` 会在监听前检查服务端证书和私钥 | 原子 `ws` 或 `wss` |
| `tls_certfile`、`tls_keyfile` | WSS 必填，分别指定 PEM 证书链和私钥 | 文件路径字符串，建议使用绝对路径 |
| `listen_ip` | 默认只在本机监听。手机里的 `127.0.0.1` 指向手机自己 | IPv4 或 IPv6 地址元组 |
| `listen_port` | 客户端地址里的 `8080` 来自这里 | 整数 0～65535，0 让系统分配端口 |
| `websocket_idle_timeout` | 长时间没有收到数据时，Cowboy 会结束空闲连接，默认约 60 秒 | 1000～86400000 毫秒 |
| `session_lifetime_ms` | 从会话登记成功算起，默认 24 小时。心跳不会续期 | 1000～4294967295 毫秒 |
| `session_resume_window_ms` | 意外断线后最多等待 60 秒（默认值），不超过原会话期限 | 1000～4294967295 毫秒 |
| `websocket_max_message_size` | 默认一个游戏包最多 65536 字节 | 529～16777216 字节，含包头 |

如果把端口填成 `65536`，`load/0` 会返回 `{error, {invalid_config, listen_port, 65536}}`。这是程序读配置时就能发现的错误。如果填了合法的 `8080`，但已有别的程序占用它，配置校验会通过，到监听端口时才会遇到 `eaddrinuse`。

## 7. 监督树怎样启动网关

**监督进程 supervisor** 是一个专门管理其他进程的 Erlang 进程。它按照启动说明创建子进程，监视它们退出，并按照策略决定如何重启。项目在 [card_game_server_sup.erl](../apps/card_game_server/src/core/card_game_server_sup.erl) 里提供两个函数。

~~~erlang
start_link(Config) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, Config).

init(#{mysql := Mysql, session_lifetime_ms := Lifetime, session_resume_window_ms := Window} = Config) ->
    {Storage, Database} = case Mysql of
        disabled -> {memory, []};
        _ -> {mysql, [#{id => db_pool, start => {db_pool, start_link, [Mysql]}}]}
    end,
    Roles = #{id => role_mgr, start => {role_mgr, start_link, [Storage]}},
    Sessions = #{id => session_mgr, start => {session_mgr, start_link, [Lifetime, Window]}},
    RoleSup = #{id => role_sup, start => {role_sup, start_link, []},
        type => supervisor, shutdown => infinity},
    Listener = gateway:child_spec(Config),
    Flags = #{strategy => rest_for_one, intensity => 3, period => 10},
    {ok, {Flags, [Roles, Sessions, RoleSup, Listener] ++ Database}}.
~~~

1. `?MODULE` 在这里展开为 `card_game_server_sup`。第一个参数让监督进程用这个名字在本节点注册。后面可以通过名字找到它。
2. 第二个参数指定由哪个模块提供 `init/1`。第三个参数 `Config` 就是 `init/1` 收到的 map，模式匹配将会话有效期和恢复窗口分别赋给 `Lifetime` 和 `Window`。
3. 默认列表有四份启动说明。OTP 先启动角色数据管理器，再启动会话管理器、角色监督进程，最后启动网关。默认传给 `role_mgr` 的 `Storage` 是 `memory`。配置 MySQL 后，传入 `mysql`，并在末尾增加 `db_pool`。普通断库由池重连。池进程单独崩溃时，顶层只重启池，已有角色和网关不受影响。
4. `rest_for_one` 表示某个子进程需要重启时，排在它后面的子进程也一起重启。例如 `session_mgr` 崩溃后，角色进程和旧连接都会结束。`role_mgr` 排在前面，角色记录保留。若 `role_mgr` 崩溃，后面的所有子进程也会重启。内存模式的记录会丢失，MySQL 中已提交的记录会保留。
5. 顶层监督进程在 10 秒内最多允许 3 次重启。超过限制时监督进程会退出，避免持续重启。

在终端 B 查看顶层监督进程直接管理了谁。

~~~sh
"$server" eval 'supervisor:which_children(card_game_server_sup).'
~~~

默认配置返回四项，下面用变量代替每次启动都会变化的 PID。

~~~erlang
[{{ranch_embedded_sup, gateway}, GatewayPid, supervisor, [ranch_embedded_sup]},
 {role_sup, RoleSupPid, supervisor, [role_sup]},
 {session_mgr, SessionPid, worker, [session_mgr]},
 {role_mgr, RoleMgrPid, worker, [role_mgr]}]
~~~

从左往右依次是子进程的标识、当前进程 PID、进程类型和模块列表。网关的类型为 `supervisor`，下面还有一棵由 Ranch 管理的子树。会话管理器为 `worker`，由一个 gen_server 管理所有账号的连接归属。

## 8. 端口与路由

[网关模块](../apps/card_game_server/src/gateway/gateway.erl) 的 `child_spec/1` 把上面的配置变成两类信息。Ranch 知道应该在哪个地址和端口接受 TCP 连接，Cowboy 知道该把每个 HTTP 路径交给谁。

~~~erlang
Dispatch = cowboy_router:compile([
    {'_', [
        {"/health/live", health_handler, live},
        {"/health/ready", health_handler, {ready, maps:get(mysql, Config) =/= disabled}},
        {"/ws", websocket_handler, {maps:get(transport, Config), WebSocketOptions}}
    ]}
]).
~~~

`'_'` 在这张表中表示匹配任意主机名。每条路由的写法是 `{路径, 处理模块, 传给处理模块的参数}`。当请求到达，Cowboy 才调用对应模块的 `init(Req, 参数)`。`Req` 是 Cowboy 提供的本次 HTTP 请求数据。

`ranch:child_spec(?MODULE, Transport, TransportOptions, Protocol, ProtocolOptions)` 把这些选项合起来。`?MODULE` 此时是 `gateway`，也作为监听器的名字。默认 WS 组合为 `ranch_tcp` 和 `cowboy_clear`。WSS 使用 `ranch_ssl` 和 `cowboy_tls`，先完成 TLS 握手，再处理 HTTPS 和 WebSocket 升级。两种模式共享路由表，每次启动只监听一个端口。

~~~sh
"$server" eval 'ranch:get_port(gateway).'
~~~

默认返回 `8080`。若你设置了端口 0，这条命令能查到系统实际分配的端口。把后续示例里的 `8080` 替换成它即可。

**项目里有两次不同的路由选择。** Cowboy 先看路径 `/ws` 决定由哪个网络模块接收连接。连接建好以后，游戏代码再看 `1001` 决定由哪个业务模块处理消息。每发一次心跳只需做第二次选择。

## 9. 健康检查

先用最简单的一条请求，观察上面的路由表怎么工作。

~~~sh
curl -i http://127.0.0.1:8080/health/live
curl -i -X POST http://127.0.0.1:8080/health/live
~~~

`-i` 会显示 HTTP 响应头。第一次用默认的 GET，第二次故意用不支持的 POST。下面只保留关键响应行。

~~~text
第一次
HTTP/1.1 200 OK
content-type: text/plain; charset=utf-8

live

第二次
HTTP/1.1 405 Method Not Allowed
allow: GET, HEAD
~~~

为什么同一个地址有两种结果？请求都匹配到 `/health/live`，Cowboy 都会调用 [健康检查模块](../apps/card_game_server/src/gateway/health_handler.erl) 的 `init(Req, live)`。函数接下来用 `cowboy_req:method(Req)` 判断方法。GET 返回文本，HEAD 只返回响应头，其他方法返回 405。

`/health/ready` 复用同一个模块，第二个参数换成 `{ready, CheckDb}`。它依次调用 `session_mgr:ready/0`、`role_mgr:ready/0` 和 `role_sup:ready/0`，如果 `CheckDb` 为 `true`，还会调用 `db:ready/0` 实际访问角色表和版本表。每项最多等 200 毫秒。全部正常返回 HTTP 200 和 `ready`，任一缺失或超时返回 HTTP 503 和 `not ready`。例如管理器被挂起，HTTP 仍能接收请求，live 返回 200，ready 返回 503。两个端点都不调用账号验证器。

## 10. WebSocket 握手

现在回到测试客户端。下面是 [protocol_smoke.mjs](../scripts/protocol_smoke.mjs) 建立连接的关键代码，`address` 默认为 `ws://127.0.0.1:8080/ws`。

~~~js
socket = new WebSocket(address, "card-game.v2");
socket.binaryType = "arraybuffer";
await once(socket, "open");
assert.equal(socket.protocol, "card-game.v2");
~~~

第一行要求建立 WebSocket 连接，并声明客户端理解的游戏协议版本。第二行告诉 Node.js 按二进制缓冲区接收数据。第三行等到连接打开，最后一行确认服务端选中了双方约定的版本。

第一次通信仍然从 HTTP 开始。客户端库负责填写握手字段，下面只展示与这段代码有关的部分。

~~~text
客户端发出
GET /ws HTTP/1.1
Host: 127.0.0.1:8080
Connection: Upgrade
Upgrade: websocket
Sec-WebSocket-Protocol: card-game.v2

服务端同意升级
HTTP/1.1 101 Switching Protocols
Sec-WebSocket-Protocol: card-game.v2
~~~

在 [WebSocket 模块](../apps/card_game_server/src/gateway/websocket_handler.erl) 的 `init/2` 中，`Offered` 是客户端提供的子协议列表。`lists:member(?SUBPROTOCOL, Offered)` 为真时，处理器写入选中的响应头，再返回下面这个元组。

~~~erlang
{cowboy_websocket, UpgradeReq, #{transport => Transport}, Options}
~~~

第三项是业务状态，传输方式来自网关监听配置。第四项 `Options` 带有 `idle_timeout` 和 `max_frame_size`，由 Cowboy 使用。升级完成后，Cowboy 调用连接处理器的 `websocket_init/1`。

~~~erlang
websocket_init(State) ->
    {[], session:connected(State)}.
~~~

`[]` 表示现在不用发包。`session:connected/1` 将阶段设为 `connected`，用 `connected_at` 记录单调时钟的毫秒数，适合计算经过的时间。心跳里给客户端看的时间仍然用 Unix 秒。

试试用普通 HTTP 访问同一路径，观察一次失败。

~~~sh
curl -i http://127.0.0.1:8080/ws
~~~

这次未声明子协议，返回 `HTTP 400` 和 `Expected WebSocket subprotocol card-game.v2`。失败发生在游戏数据包出现之前。只添加这个子协议头也不能代替完整的 WebSocket 握手，正常使用请交给 WebSocket 客户端库。

## 11. 跟着请求走进 Erlang

下面把第 3 节的 `1001` 请求逐步代入真实源码。第一次读时，只需要跟住四个值，`Cmd = 1001`、`RequestId = 42`、`Body = <<>>`、`State` 中的 `phase = connected`。

### 第一步，客户端发送字节

样例里第一条请求写成 `"0a000000e9032a00000000000000"`。脚本通过 `Buffer.from(hex, "hex")` 把这 28 个十六进制字符还原为 14 个字节，再调用 `socket.send(request)`。如果直接把那串字符当字符串发过去，WebSocket 会把它当作文本，服务端会关闭连接。

### 第二步，Cowboy 调用 WebSocket 回调

Cowboy 处理 WebSocket 帧。即使一条消息被拆成多个分片，项目收到的是合并好的二进制消息。进入的代码在 [websocket_handle/2](../apps/card_game_server/src/gateway/websocket_handler.erl)。

~~~erlang
websocket_handle({binary, Data}, State) ->
    case protocol:handle_binary(Data, State) of
        {Response, NewState} ->
            {[{binary, Response}], NewState};
        {close, Response, NewState} ->
            {[{binary, Response}, {close, 1011, <<"Session unavailable">>}], NewState}
    end;
~~~

这里 `Data` 是那 14 个字节，`State` 是 `websocket_init/1` 返回的连接状态。心跳走第一个分支，把回包和下一次要用的连接状态一起交给 Cowboy。第二个分支用于会话操作结果不确定的情况。Cowboy 先发错误包，再关闭连接。

同一文件里的 `websocket_info/2` 处理的是发到连接进程邮箱的 Erlang 消息。收到失效或顶号通知时，它调用 `session:matches_binding/2` 核对引用，匹配时发送推送并关闭连接。属于旧绑定的通知和无关消息都被忽略。

### 第三步，用模式匹配拆包

[协议模块](../apps/card_game_server/src/protocol/protocol.erl) 的函数头就完成了拆包。

~~~erlang
handle_binary(<<Len:32/little, Cmd:16/little, RequestId:64/little, Body/binary>>, State)
        when Len =:= ?HEADER_AFTER_LENGTH + byte_size(Body) ->
    dispatch(Cmd, RequestId, Body, State);
handle_binary(_, State) ->
    error_response(0, 0, 'MALFORMED_PACKET', State).
~~~

把字节代进去，前 4 字节读到 `10`，接下来 2 字节读到 `1001`，再读 8 字节得到 `42`，剩下的正文是空二进制 `<<>>`。宏 `?HEADER_AFTER_LENGTH` 等于 10，守卫检查的是 `10 =:= 10 + 0`，成立。下一步在模块内部执行 `dispatch(1001, 42, <<>>, #{})`。

如果连 14 个字节都没有，第一条函数子句的模式就匹配不上。如果字节够了但长度不对，守卫也过不去。这两种情况都会进入第二条子句。

### 第四步，按组找到处理模块

可以把 `mapping` 想成学校的收发室。它看见一封写着“10 班，01 号”的信，就把信交给 10 班。哪位同学是 01 号，由班里来找。用这个方法，班里多一位同学时，收发室的班级名单照旧。

`dispatch/4` 检查过请求 ID 后，调用[映射模块](../apps/card_game_server/src/protocol/mapping.erl)的 `lookup/1`。在运行中的服务上试一次。

~~~sh
"$server" eval 'mapping:lookup(1001).'
~~~

~~~erlang
{ok, network_handler, proto_10_pb}
~~~

`1001 div 100` 得到 `10`。返回值中的 `network_handler` 负责组内路由，`proto_10_pb` 是这一组的 gpb 生成模块。换成 `1002` 和 `1003` 查到的组也一样。映射表只登记组，组内有哪些消息由 `.proto` 定义。

### 第五步，解码后交给业务模块

下面是 [protocol.erl](../apps/card_game_server/src/protocol/protocol.erl) 的 `dispatch/4` 处理正常请求的过程。

~~~erlang
    maybe
        {ok, Handler, Codec} ?= mapping:lookup(Cmd),
        {ok, Request} ?= protocol_codec:decode_request(Codec, Cmd, Body),
        %% handler 组装成功响应或直接返回错误。任一步返回 {error, Code} 都会跳到 else，保留原状态。
        {reply, Reply, NewState} ?= Handler:handle(Cmd, Request, State),
        Response = protocol_codec:encode_response(Codec, Cmd, Reply),
        {packet(Cmd, RequestId, Response), NewState}
    else
        {error, Code} -> error_response(Cmd, RequestId, Code, State)
    end.
~~~

`?=` 可以读成“匹配成功就继续”。比如请求解码失败时，右边是 `{error, 'MALFORMED_MESSAGE'}`，匹配不上 `{ok, Request}`，于是直接进入 `else` 返回错误，业务函数不会运行。

[protocol_codec.erl](../apps/card_game_server/src/protocol/protocol_codec.erl) 用 Cmd 拼出 `card_game.Proto_1001.Request`，让 gpb 生成的 `fqbin_to_msg_name/1` 查出对应类型。心跳的 `<<>>` 解出 `#{}`。即使正常请求为空，仍然要解码，才能识别缺少字段值的 `<<8>>`。

实际调用相当于 `network_handler:handle(1001, #{}, State)`。第二个参数是空的心跳请求，第三个参数是上一次回调留下的连接状态。[network_handler.erl](../apps/card_game_server/src/mod/network/network_handler.erl) 把命令转交给 [network.erl](../apps/card_game_server/src/mod/network/network.erl)。

~~~erlang
handle(1001, #{}, State) ->
    case network:heartbeat() of
        {ok, Time} ->
            {reply, #{server_time => Time}, State}
    end;
~~~

在 `network.erl` 中，心跳函数只需要读取服务器时间。

~~~erlang
heartbeat() ->
    {ok, erlang:system_time(second)}.
~~~

`reply` 表示需要回包，第二项是要返回的数据，第三项交给下一次回调。`protocol_codec` 按同一个命令号查 `card_game.Proto_1001.Response` 并编码。整个过程都在连接进程中完成。

## 12. 应用层心跳

### 回包是怎么组装出来的

先看 `protocol_codec` 调用 gpb 编码响应正文的这一步。为了方便每次都算出相同结果，下面使用[单元测试](../apps/card_game_server/test/protocol_tests.erl)里的固定时间 `1700000000`。真实处理器仍然读取当前时间。

~~~erlang
Body = proto_10_pb:encode_msg(#{server_time => 1700000000}, 'Proto_1001.Response').
%% <<8,128,226,207,170,6>>
~~~

第一个字节 `08` 标记字段 1，后面 5 个字节表示整数 `1700000000`。Protobuf 的 `int64` 在这里使用变长整数编码，所以这次时间值只用了 5 字节。包头里的 `RequestId` 始终按固定 8 字节读写。**包头和正文各自遵守自己的编码规则。**

接下来 `packet/3` 将同一个 `Cmd` 和 `RequestId` 放回包头。正文有 6 字节，所以 `Len = 10 + 6 = 16`，十六进制写作 `10`，整个回包占 `4 + 16 = 20` 字节。

~~~text
         Len          Cmd     RequestId                   Body
请求     0A 00 00 00  E9 03   2A 00 00 00 00 00 00 00     空
响应     10 00 00 00  E9 03   2A 00 00 00 00 00 00 00     08 80 E2 CF AA 06
~~~

`handle_binary/2` 把 `{完整回包, NewState}` 交回 `websocket_handle/2`。Cowboy 收到 `[{binary, Response}]` 这份动作列表，才真正把消息发到当前连接的另一端。`network_handler` 不需要知道端口、套接字或 WebSocket 帧的格式。

### 客户端怎样读第一节里那条真实回包

~~~text
10 00 00 00 | E9 03 | 2A 00 00 00 00 00 00 00 | 08 87 CF 84 D9 06
     16     | 1001 |            42            |      1797334919
~~~

[客户端的 checkHeartbeat 函数](../scripts/protocol_smoke.mjs) 从偏移量 0、4、6 读出 Len、Cmd 和 RequestId，依次核对长度、命令号和请求 ID。接着从偏移量 14 读字段标签，解出秒数，检查是否落在本机发送和接收之间。两台机器时钟不一致时，这项时间检查可能失败。

如果你更熟悉 Erlang，也可以把最后 6 个字节直接交给生成的解码模块。下面一条命令就能复原真实回包里的时间。

~~~sh
"$server" eval "proto_10_pb:decode_msg(<<8,135,207,132,217,6>>, 'Proto_1001.Response')."
~~~

结果为 `#{server_time => 1797334919}`。现在回看第一节的十六进制输出，就可以自己分出哪部分是包长、哪部分是请求编号、哪部分会随时间变化了。

### 容易混淆的三种检查

| 操作 | 谁给出结果 | 能说明什么 |
| --- | --- | --- |
| `"$server" ping` | Erlang 节点 | 管理脚本可以联系到运行中的节点 |
| WebSocket Ping/Pong 控制帧 | Cowboy | WebSocket 层能够处理控制帧 |
| `1001` 游戏心跳 | `network_handler:handle/3` → `network:heartbeat/0` | 游戏包成功经过校验、映射、解码、业务处理和回包 |

当前客户端按测试顺序发消息，服务端收到 `1001` 才回答。代码中还没有定时发送游戏心跳的循环，也没有按心跳次数判断玩家是否在线。

## 13. 发错了会怎样

### 尝试一条还没有实现的网络命令

假设客户端已经连上，想尝试预留的时间查询命令 `1003`。此处只发空正文，观察路由结果。下面是一次真实收发。

~~~text
请求  0A 00 00 00 | EB 03 | 2A 00 00 00 00 00 00 00 |
响应  0F 00 00 00 | EA 03 | 2A 00 00 00 00 00 00 00 | 08 EB 07 10 04
~~~

1. `1003 div 100` 等于 `10`，分组存在。
2. `protocol_codec` 找不到 `Proto_1003.Request` 和外层 `Proto_1003`，直接返回 `{error, 'UNKNOWN_COMMAND'}`。
3. `error_response/4` 调用 `protocol_codec:encode_response/3` 生成错误正文，响应命令为 `1002`，也就是小端的 `EA 03`，并保留请求 ID `42`。
4. 正文解码为 `#{cmd => 1003, code => 'UNKNOWN_COMMAND'}`。原始命令 `1003` 告诉客户端是哪件事失败，错误码 `4` 告诉它原因。

这次发的是游戏命令 1003，连接仍可继续使用。WebSocket 的关闭码 1003 属于另一层，表示这里拒绝文本帧。

### 用错误定位代码走到了哪里

以下按实际检查顺序排列。每一行都通过 `Proto_1002.Response` 返回。错误码 11 会触发断开，其余错误允许继续使用连接。错误码定义在 [common.proto](../apps/card_game_server/proto/common.proto)。

| 尝试发送什么 | 在哪里停下 | 错误码 | 返回的 RequestId |
| --- | --- | --- | --- |
| 只有 6 字节，或 Len 和实际长度对不上 | `handle_binary/2` | `MALFORMED_PACKET = 1` | 0 |
| 完整心跳，但请求 ID 填 0 | `dispatch/4` | `INVALID_REQUEST_ID = 3` | 0 |
| 命令号 65535，655 组没有注册 | `group/1` | `UNKNOWN_MODULE = 6` | 原值 |
| 命令号 1003，组存在但命令没注册 | `protocol_codec:decode_request/3` | `UNKNOWN_COMMAND = 4` | 原值 |
| 客户端发送仅供服务端发送的 1002、1104 或 1105 | `protocol_codec:decode_request/3` | `INVALID_DIRECTION = 5` | 原值 |
| 心跳正文只带 `08`，缺少后面的字段值 | `decode_msg/2` | `MALFORMED_MESSAGE = 2` | 原值 |
| 连接未登录就发送 1102 | `session:logout/1` | `INVALID_STATE = 7` | 原值 |
| WSS 登录凭据无效 | `session` 内部的 `verify/1` | `INVALID_TICKET = 8` | 原值 |
| WS 连接尝试登录 | `session:login/2` | `WSS_REQUIRED = 9` | 原值 |
| WSS 验证器缺失、异常、超时或登记已取消 | `session:login/2` | `AUTH_UNAVAILABLE = 10` | 原值 |
| 登录登记已提交但结果未知，或登出无法确认 | `session_mgr` | `SESSION_UNAVAILABLE = 11` | 原值 |
| 业务返回了非法错误码 | `protocol:checked_error_code/2` | `INTERNAL_ERROR = 12` | 原值 |
| 登录时角色管理器或已启用的数据库不可用 | `role_mgr:load_or_create/1` | `ROLE_UNAVAILABLE = 15` | 原值 |

包头不可信时，服务端把原命令号和请求 ID 都置零。第 1 节的短包回包末尾只有 `10 01`，表示字段 2 的值为 1。字段 1 的值为默认值 0，编码时省略了它。另一个有趣的对照是 `08 07`，它构成一个完整的未知字段，当前解码器会忽略它，心跳照常成功。

### 有些错误发生在游戏协议之外

| 看到的结果 | 发生阶段 | 接下来查什么 |
| --- | --- | --- |
| `Connection refused` | TCP 连接还没建立 | 终端 A 是否还在运行，主机和端口是否正确 |
| HTTP 400，提示 `Expected WebSocket subprotocol card-game.v2` | 升级 WebSocket 之前 | 客户端创建连接时有没有声明子协议 |
| WebSocket 关闭码 1003 | 已连接，发了文本消息 | 有没有把十六进制字符串先转换成字节 |
| WebSocket 关闭码 1009 | 消息超过配置上限 | 整条二进制消息是否大于默认 65536 字节 |
| WebSocket 关闭码 1011 | 会话结果不确定或角色进程退出 | 清除本地登录状态，重连并重新登录 |
| WebSocket 关闭码 4001 | 另一条连接登录了该角色 | 提示在其他设备登录，避免两端自动反复顶号 |
| WebSocket 关闭码 4002 | 本次登录已到期 | 清除本地登录状态，重连并重新登录 |

HTTP 状态码、WebSocket 关闭码、游戏命令号和 Protobuf 中的错误码分别属于不同层。先确认自己看到的是哪一种数字，就知道先看哪段代码。

## 14. 只用 Erlang 做实验

### 实验一，自己组包，再把回包拆开

在**新的终端**进入项目根目录。完成第 1 节的 `rebar3 compile` 后，运行下面一行。`-pa` 把编译好的模块目录加入代码搜索路径。

~~~sh
erl -pa _build/default/lib/card_game_server/ebin
~~~

这会开启独立的 Erlang shell。它直接调用项目函数，无需启动另一个服务器，也不会占用 8080。下面的表达式按顺序逐条输入，每条末尾都有句点。

~~~erlang
Ping = <<10:32/little, 1001:16/little, 42:64/little>>.
byte_size(Ping).
mapping:lookup(1001).
{Answer, State1} = protocol:handle_binary(Ping, #{}).
<<Size:32/little, Cmd:16/little, Id:64/little, Data/binary>> = Answer.
{Size, Cmd, Id, State1}.
proto_10_pb:decode_msg(Data, 'Proto_1001.Response').
~~~

`byte_size(Ping)` 得到 `14`。当前时间戳下，倒数第二行得到 `{16,1001,42,#{}}`。最后一行得到带 `server_time` 的 map。试着对照第 12 节解释为什么输入是 14 而输出的第一个数字是 16。一个数字代表请求的总字节数，另一个代表响应扣掉 Len 字段后的字节数。

### 实验二，尝试尚未实现的命令

继续在同一个 shell 中执行，保留上一步的 `State1`。

~~~erlang
Query = <<10:32/little, 1003:16/little, 42:64/little>>.
{ErrorPacket, State2} = protocol:handle_binary(Query, State1).
<<15:32/little, 1002:16/little, 42:64/little, ErrorBody/binary>> = ErrorPacket.
proto_10_pb:decode_msg(ErrorBody, 'Proto_1002.Response').
State1 =:= State2.
~~~

第三行直接用常量做模式匹配。如果协议号、长度或请求 ID 对不上，就会匹配失败。解码得到 `#{cmd => 1003, code => 'UNKNOWN_COMMAND'}`，最后一行返回 `true`。再试试下面两种情况。第一种找不到组，第二种找到组后，由公共编解码模块检查方向。

~~~erlang
mapping:lookup(65535).
%% {error, 'UNKNOWN_MODULE'}
{ok, _Handler, Codec} = mapping:lookup(1002).
%% {ok, network_handler, proto_10_pb}
protocol_codec:decode_request(Codec, 1002, <<>>).
%% {error, 'INVALID_DIRECTION'}
~~~

在这个独立 shell 里执行 `q().` 即可退出。前面两个实验绕开了网络，验证的是 `handle_binary/2` 以内的代码。要验证握手、连接状态和实际收发，就用第 1 节的 Node.js 客户端，或者试试下面的双连接实验。

### 选做，两个客户端都发 42 会怎样

保持终端 A 的服务运行。回到终端 B 的 Bash，整段复制下方命令。脚本先打开 A、B 两条独立连接，再让它们分别发 `1003` 和 `1001`，每次都使用请求 ID 42。每条连接逐次等待响应，没有同时挂起两个相同 ID 的请求。

~~~sh
node --input-type=module <<'JS'
import { once } from "node:events";
const clients = [];
for (const name of ["A", "B"]) {
    const ws = new WebSocket("ws://127.0.0.1:8080/ws", "card-game.v2");
    ws.binaryType = "arraybuffer";
    await once(ws, "open");
    clients.push({name, ws});
}
console.log("两条连接已打开，等待 15 秒，方便查看进程");
await new Promise(resolve => setTimeout(resolve, 15000));
for (const {name, ws} of clients) {
    for (const cmd of [1003, 1001]) {
        const packet = Buffer.alloc(14);
        packet.writeUInt32LE(10, 0);
        packet.writeUInt16LE(cmd, 4);
        packet.writeBigUInt64LE(42n, 6);
        const reply = once(ws, "message");
        ws.send(packet);
        const [event] = await reply;
        const data = Buffer.from(event.data);
        console.log(name, cmd, "->", data.readUInt16LE(4), data.readBigUInt64LE(6));
    }
    ws.close();
}
JS
~~~

等待期间可以在第三个终端运行下面的命令。若只有这两个客户端连接，结果为 `2`。脚本结束后再查，连接释放后会回到 `0`。

~~~sh
_build/prod/rel/card_game_server/bin/card_game_server eval 'length(ranch:procs(gateway, connections)).'
~~~

终端 B 会出现以下四行。末尾的 `n` 是 Node.js 输出大整数的标记，线上传的 RequestId 仍是数字 42。

~~~text
A 1003 -> 1002 42n
A 1001 -> 1001 42n
B 1003 -> 1002 42n
B 1001 -> 1001 42n
~~~

服务端分别把结果交回各自连接的 Cowboy 回调。它无需拿 `42` 在所有玩家中查找接收者。**连接决定回给谁，Cmd 决定做什么，RequestId 帮助客户端认出是哪次提问。**

### 实验四，两个客户端登录同一账号

在项目根目录运行 `rebar3 ct`。[session_SUITE.erl](../apps/card_game_server/test/session_SUITE.erl) 生成临时证书，用随机端口启动本机 WSS 服务。其中 `clients/1` 提供三个合成账号，运行 [session_smoke.mjs](../scripts/session_smoke.mjs)。正式包缺少验证器时，合法格式的 WSS 登录请求会得到 `AUTH_UNAVAILABLE`。普通 WS 上登录会得到 `WSS_REQUIRED`。

A 和 B 先分别用测试凭据登录角色 101 和 102。新老玩家都发 `1101`。以 A 为例，服务端依次执行以下操作。

~~~text
session:login/2
  → verify(Ticket)                验证凭据，得到 {ok, 101}
  → role_sup:start_for_login(101)
      → 启动或复用角色进程 P
      → role:prepare/4 调用 role_mgr:load_or_create(101)，缺失时自动创建
      → 给 P 发送加载结果，已有资料的 P 保留当前进度
  → session_mgr:bind(101, P)      连接向 P 发起绑定
  → role:handle_call/3            P 确认自己管理 101
  → session_mgr:claim/5           P 登记成功，收到绑定引用、绝对截止时间和管理器 PID
  → 返回 1101                     客户端读到 role_id = 101 和恢复凭据
~~~

A 和 B 此时都能发送 `2001`。请求正文都是空的，两人也都可以用请求编号 42。A 的连接状态里记着角色进程 P，B 的连接状态里记着另一个 PID。各自的 `role_handler:handle/3` 调用 `role:query/1`，由角色进程核对发起调用的连接 PID、角色 ID、绑定引用和会话有效期。A 收到 `Player101`，B 收到 `Player102`。普通查询不用排队经过全服共用的 `session_mgr`。

还有一个容易忽略的时间差。假设登记时 `session_mgr` 的 PID 是 M1。M1 崩溃后，监督进程需要一点时间才能关掉旧连接和角色进程 P。这时 A 又发来 `2001`，P 手里还握着上次的绑定引用。P 会用 `whereis(session_mgr)` 查一下现在的管理器。查不到，或者查到的已经是 M2，P 就返回 `INVALID_STATE`。这个检查只读本机进程注册表。

脚本还会让 20 条连接同时首次登录角色 103。内存模式下，`role_mgr` 一次只处理一条消息，只有第一条会初始化数据。MySQL 实验将连接池设为 20，允许同时查库。`roles` 表的主键保证只写入一行，遇到重复主键的请求会重新读取这一行。20 条连接先后收到登录成功，其中 19 条随后各收到一次 `1105` 并关闭。最后完成绑定的连接可以查询 103 并正常登出。

假设 A 已登录账号 101，B 也想登录这个账号。

1. A 的连接状态包含 `phase => authenticated`、`role_id => 101`、`role_pid => P` 和 `binding_ref => RefA`。管理器在 `bindings` 中保存对应的连接、角色进程及两个监控引用。这里的引用来自 `monitor(process, PidA)`，只在服务器内部使用。
2. B 发 `1101`。`session_handler` 取出 ticket，调用 `session:login/2`，由 `session` 内部的 `verify/1` 启动临时进程验证凭据，B 的连接进程最多等 2 秒。验证失败只给 B 回错误结果，A 仍然在线。验证通过后，`role_sup:start_for_login(101)` 找到已有的 P，再通过 `role:prepare/4` 读取资料。读取成功后，连接调用 `session_mgr:bind(101, P)`。如果角色服务不可用，B 收到错误码 15，A 仍然在线。
3. 管理器串行处理登记。角色 101 继续由 P 处理，连接换成 B，绑定引用换成 RefB，旧监控解除。管理器向 A 发 Erlang 消息 `{session_replaced, RefA}`。B 的成功回包和 A 的通知经过两条连接，客户端收到的先后顺序不固定。
4. A 的 [websocket_info/2](../apps/card_game_server/src/gateway/websocket_handler.erl) 调用 `session:matches_binding/2` 核对引用，匹配时由网关发出游戏推送 `1105`，请求编号为 0。接着用 WebSocket 关闭码 `4001` 结束连接。即使 A 还来得及发送登出，管理器也会拒绝旧的 PID 和引用，B 仍然可以正常登出。
5. B 发 `1102`，管理器解除登记，通知 P 核对 RefB 后退出，角色记录仍在。B 回到 `connected`，可以沿用同一条连接再次登录。若已登录的连接进程异常退出，管理器会收到 `DOWN`，会话进入待恢复状态。

**如果 B 等不到登录结果，A 会被顶掉吗？** 关键在于管理器是否已经提交登记。角色确认与登记共用 1 秒期限，超时后尝试取消。管理器和 B 通过同一个原子变量争取提交或取消的权利，只有一方能成功。

- B 先取消，管理器后来取到请求也不会替换 A。若角色尚未响应，B 收到错误码 15。若请求已进入会话登记阶段，B 收到错误码 10。两种情况均可在同一连接重试。
- 管理器先提交，A 可能已经收到顶号通知。这时 B 等不到结果会收到错误码 11，连接按 1011 关闭。管理器通过进程监控清理 B 的登记。登出超时也按 11 处理。

#### 断网之后，连接和角色分别去了哪里

假设玩家 101 进入游戏后从 Wi-Fi 切换到移动网络，原连接 A 中断。A 的进程结束了，角色进程 P 仍能继续运行。服务端把这段等待新连接的时间称为恢复窗口。

~~~text
A 登录 1101 → 绑定角色 P，得到凭据 T1
A 意外断线 → 管理器收到 DOWN → 撤销 A 的权限，保留 P，状态变成 detached
B 新建 WSS → 发 1103(T1) → 绑定同一个 P，返回角色 101 和新凭据 T2
B 查询 2001 → P 核对 B 和新绑定引用 → 返回角色资料
B 登出 1102 → 撤销 T2 并释放 P，角色记录保留
~~~

1. A 登录成功时拿到 32 字节的 `resume_token`。客户端只在内存中保存它。管理器用 SHA-256 摘要找到角色 ID，连接状态和角色数据中都不存原始凭据。
2. [websocket_handler:terminate/3](../apps/card_game_server/src/gateway/websocket_handler.erl) 遇到网络中断或空闲超时，会让管理器通过进程监控确认断线。主动关闭 WebSocket、协议错误或会话操作结果不确定时会先要求清理，不能恢复。
3. 管理器从确认断线开始计时。默认窗口是 60 秒。若原会话只剩 10 秒，最多等 10 秒。到期时，管理器撤销摘要索引，通知 P 退出。只要角色记录还在内存，重新登录就能加载它。
4. B 在新 WSS 连接上发 `1103`，只带 T1。[session:resume/2](../apps/card_game_server/src/mod/session/session.erl) 检查连接状态，[session_mgr:resume/1](../apps/card_game_server/src/mod/session/session_mgr.erl) 查找 P。P 串行处理绑定，管理器提交时再次检查凭据、截止时间和 PID。即使两个请求同时查到了 P，也只有一个能用 T1 成功恢复。
5. 恢复后 T1 立即失效，原来的会话截止时间保持不变。旧连接的断开通知、过期消息或释放请求带着旧引用，不能操作新绑定。

收到错误码 17 表示 A 仍在线，B 可稍后重试。错误码 16 表示凭据已失效，需要重新登录。如果恢复回包丢失，直接用 ticket 重新登录。完整示例见[恢复协议](protocol.md#断线恢复的客户端流程)。

#### 一直发心跳，为什么还会收到 1104

假设 A 上午 9 点登录，每隔 20 秒发送一次心跳。只要网络正常，Cowboy 就不会因默认的 60 秒空闲超时而断开连接。不过这次登录默认只在 24 小时内有效，第二天上午 9 点仍会到期。服务端实际用单调时钟计算这段时长，调整系统日期不会改变截止点。

1. [session_mgr](../apps/card_game_server/src/mod/session/session_mgr.erl) 登记时算出 `ExpiresAt`，用它启动绝对定时器，并把同一个截止时间交给 [role](../apps/card_game_server/src/mod/role/role.erl)。
2. 到期时，管理器收到 `{timeout, Timer, {expire, 101, RefA}}`。它核对角色 ID、绑定引用、定时器引用和时间。若 B 已接管角色，旧消息直接忽略。即使管理器很忙，A 的 `2001` 在截止时刻才轮到角色进程执行，也会被拒绝。
3. 管理器撤销绑定、取消定时器和监控，发 `{release, RefA}` 给角色，发 `{session_expired, RefA}` 给连接。连接核对引用后推送 `1104 / EXPIRED`，再用 `4002` 关闭。即使 A 已断网，服务端也会完成清理。
4. 如果角色进程提前退出，管理器会收到它的 `DOWN`，撤权后通知连接 `{role_down, RefA}`。客户端看到的是 `1104 / ROLE_DOWN`，随后以 `1011` 关闭。其他角色不受影响。

运行 `rebar3 ct` 时，测试服务把有效期缩短为 5 秒。[客户端脚本](../scripts/session_smoke.mjs) 最后让 101 和 102 同时在线，测试进程结束 101 的角色进程。102 仍能查询资料，直到自己的会话到期。102 在新连接上重新登录，读到的角色资料仍与到期前一致。

### 实验五，分清角色记录和角色进程

下面的命令在独立的本地虚拟机中演示服内接口，用合成 ID 模拟已经验证的账号。它使用发行包中的模块，结束后数据随虚拟机释放。

~~~sh
erl -noshell -pa _build/prod/rel/card_game_server/lib/*/ebin -eval '
    {ok, _} = role_mgr:start_link(),
    {ok, _} = role_sup:start_link(),
    ok = role_mgr:ensure_role(101),
    [] = supervisor:which_children(role_sup),
    {ok, Pid} = role_sup:start_role(101),
    {error, {already_started, Pid}} = role_sup:start_role(101),
    {ok, #{role_id := 101} = Data} = role:get_info(Pid),
    io:format("~p~n", [Data]),
    ok = role:stop(Pid),
    {ok, Data} = role_mgr:load(101),
    halt().'
~~~

`role_mgr:ensure_role(101)` 在角色不存在时写入一份记录。你会看到名字 `<<"Player101">>`、等级 1、经验 0 和创建时间。`role_sup:start_role(101)` 才启动运行中的角色，同一 ID 不能启动第二个。停止这个 PID 后，原记录仍能读到。实际登录走 `role_sup:start_for_login/1`。它将新进程的启动确认延迟到绑定成功，防止断开的连接留下无人使用的角色。在线角色由会话管理器按绑定引用释放，不能用服内 `role:stop/1` 直接停止。

## 15. 停止服务

在终端 B 运行下面的命令，终端 A 的前台服务会退出。

~~~sh
_build/prod/rel/card_game_server/bin/card_game_server stop
~~~

脚本联系本地 Erlang 节点，请求正常停机。OTP 关闭应用监督树，网关停止监听，连接随之结束。最后会调用 `card_game_server_app:stop/1`。现在这个函数只返回 `ok`，因为监听器已由监督树管理，项目还没有需要落库的玩家状态。

重新执行 `curl --fail http://127.0.0.1:8080/health/live`。如果这个端口没有其他服务，就会看到连接失败。对比第 1 节，测试客户端退出只结束自己的连接，这次停止的是整个服务。

## 16. 读完后能做什么

如果要确认自己已经理解代码，试着回答三个实际开发问题。

1. **想把本地端口改成 9000，去哪里改？** 在 [sys.config](../config/sys.config) 的 `card_game_server` 配置里覆盖 `listen_port`，重新打包并启动，客户端地址也要改成 9000。
2. **想知道某个协议为什么没有进入业务函数，先看哪里？** 先看有没有握手成功、是否收到 `1002`。如果原因为 `UNKNOWN_COMMAND`，先查 `.proto` 是否定义并编译了该命令，再查对应组的 `handle/3` 有没有匹配这条命令。如果原因为 `MALFORMED_MESSAGE`，查客户端发出的正文和 `.proto` 定义是否一致。
3. **以后增加一条新协议要动哪些位置？** 例如预留的时间查询 `1003` 属于 10 组。先约定请求、成功和失败的含义，在 `proto_10.proto` 定义正文，重新生成编解码代码，在 `network_handler:handle/3` 增加 `1003` 路由，在 `network.erl` 实现对应业务函数，同步客户端并补测试。只有增加全新分组时，才需要在 `group/1` 登记新的处理模块。

[阶段 3 联调记录](session-plan.md#批次-10-阶段联调与验收)列出了接管、掉线、恢复、失效、回收和重启的检查结果。想跟着看进程数量的变化，可以按 [README](../README.md#回归与本机负载测试) 运行负载测试，在 Common Test 的 `session_suite.load.html` 中搜索 `active=`。玩家掉线后，在线数减少，待恢复数增加，角色进程还在。登出后两种会话数和角色进程数都归零，角色记录仍在 `role_mgr` 的内存里。

**批次 13 已接入等级和经验的更新事务。** 假设角色 101 现在是版本 1。服内业务在连接进程中调用 `role:update_progress(Auth, 1, 7, 42)`。角色进程核对连接身份，数据库按原版本写入等级 7、经验 42 和新版本 2。提交成功后才更新进程中的资料。客户端发 `2001` 能看到新等级和经验。版本号只在服务器内部使用。

如果数据库已经提交，回执却丢了，服务端就不能继续把进程中的旧等级发给客户端。下一次查询会先回数据库核对，无法核对时返回错误码 15。用同一组参数重试时，当前版本已是 2 且进度完全相同，服务端直接确认已有结果。详见[进度更新事务](mysql.md#进度更新事务)。

**断库时，已经确认的在线资料仍可查询。** 比如角色 102 已在线，此时停掉本机测试数据库，live 为 200，ready 为 503。另一条连接尝试登录 102 会收到错误码 15，原连接仍能发 `2001` 从角色进程读取资料。数据库恢复后，连接池会重新建连，ready 恢复为 200。重启游戏服后，旧恢复凭据失效，重新发 `1101` 可以读回数据库中的资料。详见[MySQL 实验](mysql.md)和[实施计划](implementation-plan.md#后续批次)。
