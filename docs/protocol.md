# 协议功能编号与 WSS 改造详解

这次改造回答两个独立的问题。**收到一条消息，要交给哪个功能处理？** 由 `card-game.v2` 和命令号约定答案。**这条消息在网络上传输时，谁能读懂它？** WSS 通过 TLS 保护客户端到本服务监听器之间的通信。把命令改成 1001 不会自动启用加密，打开 TLS 也不会替客户端更新旧命令。

如果只想立即运行，请看[本地实验](#6-本地实验)。第一次接触项目，可以同时打开[从启动到第一条心跳](current-workflow.md)查看 OTP 回调和进程关系。

## 1. 改造前后对照

| 项目 | 旧版 | 当前 |
| --- | --- | --- |
| WebSocket 子协议 | `card-game.v1` | `card-game.v2`，WS 与 WSS 一致 |
| 网络分组 | 100 组，连接与登录共用 | 10 组，独立处理网络消息 |
| 心跳 | `10010` | `1001`，请求和响应同号 |
| 协议错误 | `10099` | `1002`，仅服务端发送 |
| 消息定义和生成模块 | `proto_100.proto`、`proto_100_pb` | [proto_10.proto](../apps/card_game_server/proto/proto_10.proto)、`proto_10_pb` |
| 心跳处理 | `pp_login:handle/3` | [network_handler:handle/3](../apps/card_game_server/src/mod/network/network_handler.erl) |
| 网络入口 | WS | 单个监听器，默认本机 WS，可配置 WSS |
| 健康检查 | HTTP | 同一监听器下的 HTTP 或 HTTPS |

以下内容保持不变。路径仍是 `/ws`，每条二进制消息仍携带一个完整游戏包，包头的宽度、顺序、字节序、时间单位和 Protobuf 字段号均未改变。**命令号的实际字节变了**，错误正文内的原命令号也会相应变化。

### 旧客户端如何升级

1. 从 [proto/](../apps/card_game_server/proto) 取得 `common.proto`、`proto_10.proto`、`proto_11.proto` 和 `proto_20.proto`，重新生成客户端语言的类型。移除旧的 `proto_100` 类型引用。已在旧版本构建过的服务端工作区最好在切换分支前执行 `rebar3 clean`，避免删除旧 schema 后插件找不到对应的旧生成文件。
2. 在握手时声明 `card-game.v2`。只声明 v1 或没有声明子协议，会在 HTTP 升级阶段收到 400。如果客户端同时声明 v1 和 v2，服务端选择 v2，客户端要按协商结果发包。
3. 发送 `1001` 并用 `Proto_1001.Request` 编码。正常响应按 `Proto_1001.Response` 解析。先识别响应 Cmd，再决定正文类型，这样才能单独处理 `1002`。
4. 选择对应地址和信任的 CA。默认开发地址为 `ws://127.0.0.1:8080/ws`，随文示例为 `wss://localhost:8443/ws`。协议版本和地址需要各自配置。
5. 先跑固定字节样例，再换成实际客户端。在 v2 连接上发旧的 `10010` 或 `10099`，目前都会收到 `1002`，正文错误为 `UNKNOWN_MODULE`。项目没有兼容分发分支。

## 2. 怎样给功能分配编号

游戏包中的 Cmd 是无符号 16 位整数，取值 0～65535。组号不单独占用包头空间。组内 00 保留，按 01～99 分配操作。最后一组不能越过 65535。

~~~erlang
Cmd = 10 * 100 + 1.  %% 1001
Cmd div 100.         %% 10，网络组
Cmd rem 100.         %% 1，组内第一个操作
~~~

| Cmd 范围 | 用途 | 规划中的组 |
| --- | --- | --- |
| 0～999 | 保留 | 不用作游戏业务命令 |
| 1000～1999 | 基础设施 | 10 网络、11 认证与会话、12 预留、13 版本与公告 |
| 2000～2999 | 玩家基础功能 | 20 角色、21 背包、22 邮件、23 设置 |
| 3000～3999 | 卡牌养成 | 30 卡牌、31 升级突破、32 阵容、33 装备、34 抽卡 |
| 4000～4999 | 战斗与关卡 | 40 战斗、41 主线、42 竞技场、43 副本 |
| 5000～5999 | 社交 | 待分配 |
| 6000～6999 | 经济与交易 | 待分配 |
| 7000～7999 | 任务、成就、福利 | 待分配 |
| 8000～9999 | 活动 | 80 活动中心、81 签到、82 新手活动、83 限时挑战 |
| 10000～19999 | 后续业务扩展 | 旧 10010、10099 已停用，保留不重用 |
| 20000～59999 | 跨服和大型玩法等扩展 | 待分配 |
| 60000～65535 | 系统保留 | 暂不分配 |

**当前已注册 10、11 和 20 组。** 表中其余功能是编号规划。玩法一致、仅奖励或开放时间不同的活动，可以共享协议，用正文中的活动 ID 区分。

| Cmd | 功能与方向 | 当前状态 |
| --- | --- | --- |
| 1001 | 心跳，客户端请求为空，服务端返回 Unix 秒数 | 已实现 |
| 1002 | 通用错误，服务端返回原 Cmd 和错误码 | 已实现 |
| 1003～1005 | 时间查询、断开通知、延迟检测 | 预留，发送时返回未知命令 |
| 1101 | 登录，connected 状态可请求 | 首次登录自动初始化角色，仅测试 WSS 提供合成账号验证器 |
| 1102 | 登出，authenticated 状态可请求 | 已接入，成功后回到 connected |
| 1103 | 断线恢复，仅新 WSS 连接可请求 | 成功复用角色进程，轮换恢复凭据 |
| 1104 | 会话失效通知，仅服务端发送 | 已接入，到期或角色进程退出后推送并关闭 |
| 1105 | 顶号通知，仅服务端发送 | 已接入，Push 后关闭旧连接 |
| 1106 | 原独立注册命令 | 已移除，返回 `UNKNOWN_COMMAND` |
| 1201～1204 | 预留 | 单服单角色无需选角，12 组未注册 |
| 2001 | 查询自己的角色，客户端发送空请求 | 已接入，要求当前连接已登录且仍持有该角色 |

以后新增操作，先在表中确定所属功能和方向，再修改对应组的 `.proto` 和处理模块。响应与请求共用命令号，主动推送可以单独定义 `Push`。组内未注册的命令无法仅凭一个合法的编号被执行。

### 11 组的客户端约定

客户端与服务端共享 [proto_11.proto](../apps/card_game_server/proto/proto_11.proto)。握手后连接处于 `connected`。游戏心跳随时可发，身份保持不变。

**客户端升级**需要重新生成四份协议的类型，并更新收包逻辑。保留 `card-game.v2`、原包头和请求格式。新老玩家直接发 `1101`，登录响应保留 `role_id` 的字段号和二进制编码。重新生成类型后同步更新字段访问。旧版会话客户端依赖的 `result` 已移除，请与服务端同步升级。1101 和 1102 的成功响应都用 `reserved` 禁止复用旧字段号 1 和名称 `result`。

- `1101.Request` 字段 1 为 `bytes ticket`，允许 1～512 字节。服务端从验证结果取得角色 ID。首次登录自动初始化角色，已有角色保留进度。成功时保留字段 2 的 `uint64 role_id`，新增字段 3 的 `bytes resume_token`。
- `1103.Request` 字段 1 为 `bytes resume_token`，固定 32 字节。仅在意外断线后使用新 WSS 连接请求。成功回包与登录成功字段一致，立即用新凭据替换旧值。客户端只在内存中保存凭据，禁止写入 URL 和日志。
- `1102.Request` 和 `1102.Response` 正文都为空。收到与请求编号一致的 `1102` 表示登出成功，连接回到 `connected`。
- 收到 `1002`，用 `Proto_1002.Response` 解析原命令号 `cmd` 和公共错误码 `code`。包头可信时保留原请求编号。除会话结果不确定外，业务失败后连接状态保持不变。包头、方向和正文检查先于业务校验。

| 请求场景 | 回包 Cmd | 正文十六进制 | 解析结果 |
| --- | --- | --- | --- |
| 发送已移除的注册命令 | 1002 | `08 D2 08 10 04` | `cmd = 1106, UNKNOWN_COMMAND = 4` |
| 登录时角色服务不可用 | 1002 | `08 CD 08 10 0F` | `cmd = 1101, ROLE_UNAVAILABLE = 15` |
| 登录或恢复角色 101 成功 | 1101 或 1103 | `10 65 1A 20` 后接 32 字节新凭据 | `role_id = 101`，保存新凭据 |
| 登出成功 | 1102 | 空 | 已登出 |
| 恢复凭据缺失、无效、过期或已使用 | 1002 | `08 CF 08 10 10` | `INVALID_RESUME_TOKEN = 16`，清除凭据，重新登录 |
| 旧连接仍持有会话 | 1002 | `08 CF 08 10 11` | `SESSION_ACTIVE = 17`，窗口内稍后重试 |
| WS 请求恢复 | 1002 | `08 CF 08 10 09` | `WSS_REQUIRED = 9`，换新 WSS 连接 |
| 在已登录或已登出的连接恢复 | 1002 | `08 CF 08 10 07` | `INVALID_STATE = 7`，须用新连接 |
| 已登录又登录 | 1002 | `08 CD 08 10 07` | `cmd = 1101, INVALID_STATE = 7` |
| 未登录或绑定失效时登出 | 1002 | `08 CE 08 10 07` | `cmd = 1102, INVALID_STATE = 7` |
| 客户端以非零请求编号发送 1104 | 1002 | `08 D0 08 10 05` | `cmd = 1104, INVALID_DIRECTION = 5` |
| WSS 登录凭据无效 | 1002 | `08 CD 08 10 08` | `cmd = 1101, INVALID_TICKET = 8` |
| WS 登录 | 1002 | `08 CD 08 10 09` | `cmd = 1101, WSS_REQUIRED = 9` |
| WSS 认证不可用或登记已取消 | 1002 | `08 CD 08 10 0A` | `cmd = 1101, AUTH_UNAVAILABLE = 10` |
| 登录登记可能已生效，未能确认 | 1002 | `08 CD 08 10 0B` | `cmd = 1101, SESSION_UNAVAILABLE = 11` |
| 登出结果不确定 | 1002 | `08 CE 08 10 0B` | `cmd = 1102, SESSION_UNAVAILABLE = 11` |
| 登录业务返回非法错误码 | 1002 | `08 CD 08 10 0C` | `cmd = 1101, INTERNAL_ERROR = 12` |

- 一次角色加载（含必要的初始化）最多等待 1 秒，启动角色进程另有 1 秒上限。启用 MySQL 后，断库、池满或数据库版本不匹配都会导致登录失败。登录收到错误码 15 时，当前连接仍处于 `connected`，原有在线连接不受影响。角色记录一旦写入就会保留，即使随后绑定失败，重试登录也会复用该记录。原注册错误码 13、14 保留不用。
- 验证凭据最多等待 2 秒。角色确认与会话登记共用 1 秒期限，登出最多等待 1 秒。收到错误码 10 可在原连接稍后重试。收到 11 后丢弃本地登录状态，重新连接并登录。服务端依次发送错误包和关闭帧（码 `1011`），断网时不能保证两者都送达。
- 错误码 12 表示业务返回值不符合约定。客户端可提示服务异常，避免自动重复提交。服务端记录命令号，便于定位对应的 handler。

**服务端推送**使用 `RequestId = 0`。客户端先按 Cmd 选择 `Proto_1104.Push` 或 `Proto_1105.Push`，再读取字段 1 的 `reason`。两种消息都有枚举值 1，必须结合 Cmd 解释。客户端用非零请求编号发送这两条命令时会得到 `INVALID_DIRECTION`。

| 发生了什么 | Cmd 与原因 | 完整游戏包十六进制 | 随后的 WebSocket 关闭码 |
| --- | --- | --- | --- |
| 会话有效期已到 | 1104，`EXPIRED = 1` | `0c000000500400000000000000000801` | 4002 |
| 已绑定的角色进程退出 | 1104，`ROLE_DOWN = 2` | `0c000000500400000000000000000802` | 1011 |
| 同一角色被其他连接接管 | 1105，`REPLACED = 1` | `0c000000510400000000000000000801` | 4001 |

会话从成功登记开始默认有效 24 小时，心跳和角色查询都不续期。到期后服务端会拒绝继续使用旧身份。收到失效或顶号通知后应清除本地登录状态与恢复凭据。即使推送丢失，原凭据也失效。主动登出成功仅返回 `1102`，保留连接，允许再次登录。

#### 断线恢复的客户端流程

1. 登录后仅在内存保存最新的 32 字节凭据。网络中断或空闲超时后，服务端从确认连接退出时开始等待，默认最多 60 秒，且不超过原会话期限。客户端主动发送 WebSocket 关闭帧会结束会话。服务端空闲超时也可能使用关闭码 `1000`，客户端要结合自己是否主动关闭来决定要不要恢复。
2. 在新 WSS 连接发 `1103`，仅传凭据。成功后立即替换本地凭据，继续发 `2001`。恢复不重置会话有效期。旧客户端可直接用 ticket 发 `1101`，成功后原恢复凭据也会失效。
3. 收到 `1002` 时先核对原命令号和请求编号。错误码 17、10 或 15 可在窗口内稍后重试，分别表示旧连接还在线、管理服务暂不可用或角色暂不可用。错误码 16 要重新登录。收到 11 或无法确认恢复结果时，丢弃本地凭据，用新连接发 `1101`。同一凭据只允许一次成功恢复。
4. 服务端不会为无效恢复请求创建角色。会话和摘要索引只在内存中保留，服务重启后必须重新登录。

以下字节样例使用 RequestId 42，角色 101。前两行的末尾各追加 32 字节二进制凭据。实际成功响应的凭据每次都变化。

| 场景 | 十六进制 |
| --- | --- |
| 恢复请求前缀 | `2c0000004f042a000000000000000a20` |
| 恢复成功前缀 | `2e0000004f042a0000000000000010651a20` |
| 旧凭据无效，完整包 | `0f000000ea032a0000000000000008cf081010` |
| 旧连接在线，完整包 | `0f000000ea032a0000000000000008cf081011` |

完整字节样例见 [session_smoke.mjs](../scripts/session_smoke.mjs)。执行 `rebar3 ct` 可验证客户端收发。

### 20 组的角色查询

[proto_20.proto](../apps/card_game_server/proto/proto_20.proto) 定义了 `Proto_2001.Request` 和 `Proto_2001.Response`。登录成功后，客户端发送空正文。目标角色取自连接状态，额外的未知字段不会改变查询目标。角色进程核对调用者 PID、角色 ID 和绑定引用，返回下列字段。

| 字段号 | 类型与名称 | 含义 |
| --- | --- | --- |
| 1 | `uint64 role_id` | 与本次登录返回的 ID 一致 |
| 2 | `string name` | UTF-8 角色名称 |
| 3 | `uint32 level` | 初始等级 1 |
| 4 | `uint64 exp` | 初始经验 0，proto3 编码时可省略 |
| 5 | `int64 created_at` | 首次创建记录的 Unix 秒数 |

下表给出 RequestId 为 42 的完整游戏包。成功样例使用测试数据 `Player101`、等级 7、经验 42、创建时间 123，与 [EUnit 固定字节测试](../apps/card_game_server/test/session_tests.erl) 一致。

| 场景 | 十六进制 |
| --- | --- |
| 2001 请求 | `0a000000d1072a00000000000000` |
| 2001 成功 | `1d000000d1072a0000000000000008651209506c617965723130311807202a287b` |
| 1002，未登录、已登出或已被替换，`INVALID_STATE` | `0f000000ea032a0000000000000008d10f1007` |
| 1002，查询超时，`ROLE_UNAVAILABLE` | `0f000000ea032a0000000000000008d10f100f` |

查询最多等待 1 秒，不会重新建角或绑定。进度更新时若丢失提交回执，角色进程会先从数据库核对资料，无法核对时返回 `ROLE_UNAVAILABLE`。内部版本号不进入 `2001` 回包。若定时消息延迟，角色进程在执行查询时仍会核对截止时间，到期后回 `1002 / INVALID_STATE`。若角色进程已退出，在途的查询可能收到 `ROLE_UNAVAILABLE`。会话到期和单个角色进程退出都会触发上表的 `1104` 推送和关闭流程。

如果登记这次绑定的 `session_mgr` 已退出，即使旧角色进程仍在处理请求，查询也会被拒绝并返回 `1002 / INVALID_STATE`。监督树重启过程中连接可能直接断开，客户端不能依赖推送一定送达。管理器重启后须重新登录。

## 3. 按代码顺序改造协议

### 第一步，把网络功能从登录命名中分离

心跳不依赖账号。将消息源文件改名后，把外层消息改成 `Proto_1001` 与 `Proto_1002`，继续使用内部 `Request` 和 `Response` 组织数据。直接编码内部消息，外层类型不会多占网络字节。[common.proto](../apps/card_game_server/proto/common.proto) 里的 `ErrorCode` 表示错误原因，编号与功能组独立，保留 0～7 并追加了 8～12。0 是枚举默认值，不能用于错误回包。

[应用的 rebar.config](../apps/card_game_server/rebar.config) 已经配置了编译钩子。执行 `rebar3 compile` 后会从新文件名生成 `src/generated/proto_10_pb.erl`，不需要手改生成代码。想检查实际生成了哪些类型，可以在项目根目录执行下面的命令。

~~~sh
erl -noshell -pa _build/default/lib/card_game_server/ebin \
    -eval 'io:format("~p~n", [proto_10_pb:get_msg_names()]), halt().'
~~~

结果中包含 `'Proto_1001.Request'`、`'Proto_1001.Response'` 和 `'Proto_1002.Response'`。在 Erlang 里，带点号的名字整体是一个原子。

### 第二步，按组路由，在组内匹配 Cmd

之前每加一条命令，都要在映射表登记请求和响应类型，再到业务模块匹配一次命令。现在 [mapping.erl](../apps/card_game_server/src/protocol/mapping.erl) 只维护组号与模块的对应关系。

~~~erlang
lookup(Cmd) ->
    group(Cmd div 100).

group(10) -> {ok, network_handler, proto_10_pb};
group(11) -> {ok, session_handler, proto_11_pb};
group(20) -> {ok, role_handler, proto_20_pb};
group(_) -> {error, 'UNKNOWN_MODULE'}.
~~~

[protocol.erl](../apps/card_game_server/src/protocol/protocol.erl) 校验长度和请求 ID 后，`dispatch/4` 按组取得 Handler 和 Codec，调用 [protocol_codec.erl](../apps/card_game_server/src/protocol/protocol_codec.erl) 解码，再执行 `Handler:handle(Cmd, RequestMap, State)`。处理模块由服务端的静态表指定。解码、handler 和编码在连接进程里运行，登录和登出会调用独立的会话管理进程。

| 客户端发来的 Cmd | `lookup/1` 结果 | 接下来发生什么 |
| --- | --- | --- |
| 1001 | `{ok, network_handler, proto_10_pb}` | 解码心跳，读取服务器时间，编码响应 |
| 1002 | `{ok, network_handler, proto_10_pb}` | 只允许服务端发送，返回 `INVALID_DIRECTION` |
| 1003 | `{ok, network_handler, proto_10_pb}` | 组内未实现，返回 `UNKNOWN_COMMAND` |
| 1101 | `{ok, session_handler, proto_11_pb}` | 校验状态、传输方式和凭据，确认角色记录后绑定连接 |
| 1201 | `{error, 'UNKNOWN_MODULE'}` | 12 组尚未登记，跳过组内处理 |
| 2001 | `{ok, role_handler, proto_20_pb}` | 通过绑定的角色进程读取自己的资料 |

[network_handler.erl](../apps/card_game_server/src/mod/network/network_handler.erl) 返回 `{reply, ReplyMap, NewState}`。公共组件编码响应，协议层带回原 Cmd 和 RequestId。返回 `{error, Code}` 时，协议层保留原状态，统一编码 `1002`。即使原包头损坏、找不到组，也可以直接使用 10 组的错误协议。具体调用见[心跳流程](current-workflow.md#第五步解码后交给业务模块)。

**在已有组内加一条带参数的命令**

下面用临时命令 `1005` 演示参数如何传递，正式项目仍保留这个编号。先在 `proto_10.proto` 的 `package card_game;` 下定义请求和响应。

~~~protobuf
message Proto_1005 {
  message Request { uint32 value = 1; }
  message Response { uint32 value = 2; }
}
~~~

在 `network_handler:handle/3` 兜底子句前增加路由。

~~~erlang
handle(1005, #{value := N}, State) ->
    case network:increment(N, State) of
        {ok, Value, NewState} ->
            {reply, #{value => Value}, NewState}
    end;
~~~

在 `network.erl` 中导出并实现 `increment/2`，再执行 `rebar3 compile`。

~~~erlang
increment(N, State) ->
    {ok, N + 1, State#{last_value => N}}.
~~~

客户端传 `value = 7`，请求正文为 `<<8,7>>`。业务函数得到 `N = 7`，返回 `{ok, 8, NewState}`。handler 将结果组装成 `#{value => 8}`，组件自动编码出 `<<16,8>>`。响应字段编号是 2，所以首字节与请求不同。`last_value` 留在连接状态中，不会发给客户端。

- 每条可请求且会回包的命令按 `Proto_<Cmd>.Request` 和 `Proto_<Cmd>.Response` 命名。缺少 `Response` 时，回包编码会失败。只有服务端发送的 `1002` 只定义 `Response`，客户端反向发送会得到 `INVALID_DIRECTION`。
- 组内新增命令时同步客户端和测试，`mapping`、`protocol` 和 `protocol_codec` 都不用改。首次接入新组时，参照 11 组新建协议和 handler，再登记映射。

### 第三步，让握手拦住旧客户端

[WebSocket 处理器](../apps/card_game_server/src/gateway/websocket_handler.erl) 的 `init/2` 检查 `Sec-WebSocket-Protocol`。服务端只在客户端提供了 v2 时同意升级。客户端需要检查服务端回显的版本。TLS 加密和这个版本检查解决不同问题，建立 WSS 后仍要协商游戏子协议。

### 第四步，核对实际字节

第一个十六进制字节在最左边。以下数值是在客户端或服务端程序里看到的应用层数据。心跳响应采用单元测试的固定时间 1700000000，真实回包取运行时的当前时间。

~~~text
           Len          Cmd     RequestId                  Protobuf Body
心跳请求   0A 00 00 00  E9 03   2A 00 00 00 00 00 00 00    空
心跳响应   10 00 00 00  E9 03   2A 00 00 00 00 00 00 00    08 80 E2 CF AA 06
未知命令   0A 00 00 00  EB 03   2A 00 00 00 00 00 00 00    空
错误回包   0F 00 00 00  EA 03   2A 00 00 00 00 00 00 00    08 EB 07 10 04
~~~

- `E9 03` 对应 `233 + 3 × 256 = 1001`。`2A` 对应 42，所以客户端可以把这次响应交给第 42 次请求。
- 请求正文长度为 0。Len 不含自己的 4 字节，值为 `2 + 8 = 10`，完整请求 14 字节。响应多了 6 字节正文，Len 变成 16，完整响应 20 字节。TLS 和 WebSocket 的开销都不计入 Len。
- 第三行请求 `1003`，服务器回 `1002`。错误正文中的原命令号同样是 `1003`，但这里按 Protobuf 变长整数写成 `EB 07`，和包头里的固定小端 `EB 03` 不同。最后的 `10 04` 表示字段 2 的值为 4，即 `UNKNOWN_COMMAND`。
- 客户端如果把一串十六进制字符直接作为文本发送，WebSocket 会以关闭码 1003 断开。这个关闭码与游戏命令 1003 是两套编号。

## 4. WSS 怎样接进现有监督树

### 启动时只选一个监听器

[应用清单](../apps/card_game_server/src/card_game_server.app.src) 增加了对 OTP `ssl` 应用的直接依赖和默认配置 `{transport, ws}`。Ranch 本来也会依赖 SSL，真正决定连接是否加密的是网关使用的传输模块。项目没有额外增加第三方加密库。

~~~text
card_game_server_app:start/2
  └─ card_game_server_config:load/0
       ├─ ws  → 检查地址、端口、空闲时间、会话有效期、恢复窗口、消息上限
       └─ wss → 同样的检查，再调用 gateway_tls:validate/2
                    ↓ 成功后
     card_game_server_sup:start_link/1
       ├─ role_mgr:start_link/1（memory 或 mysql）
       ├─ session_mgr:start_link/2
       ├─ role_sup:start_link/0
       ├─ Ranch 网关（由 gateway:child_spec/1 描述）
       │     └─ transport/1 选择一组模块和套接字参数
       │           ├─ ws  → ranch_tcp + cowboy_clear
       │           └─ wss → ranch_ssl + cowboy_tls
       └─ db_pool:start_link/1（仅启用 MySQL 时）
~~~

[配置模块](../apps/card_game_server/src/core/card_game_server_config.erl) 只接受原子 `ws` 和 `wss`。WSS 分支在 `load_options([], Config)` 的通用成功分支之前，保证匹配到加密模式时先检查文件。失败时 `start/2` 把错误交回 OTP，顶层监督进程不会启动。默认配置是 WS，所以部署加密环境时必须明确设置 `transport`，只改端口号不会启用加密。

[网关模块](../apps/card_game_server/src/gateway/gateway.erl) 的 `transport/1` 返回三元组。以 WSS 为例，第一项告诉 Ranch 使用 SSL 套接字，第二项告诉 Cowboy 处理 TLS 连接，第三项追加到 `socket_opts`。

~~~erlang
{ranch_ssl, cowboy_tls, [
    {certs_keys, [#{certfile => Cert, keyfile => Key}]},
    {versions, ['tlsv1.3', 'tlsv1.2']},
    {alpn_preferred_protocols, [<<"http/1.1">>]}
]}
~~~

`certs_keys` 把一条证书链和对应私钥配成一组。`versions` 限制 TLS 版本。ALPN 让 TLS 握手双方协商接下来使用的应用协议，本项目在这里选择 HTTP/1.1，随后沿用 WebSocket Upgrade。选项含义见 [Erlang/OTP 27 SSL 文档](https://www.erlang.org/docs/27/apps/ssl/ssl.html)。

最后仍由 `ranch:child_spec/5` 把监听器交给原来的监督树。应用没有额外启动第二个监听器，也没有为每条心跳另建加密进程。原有 `/health/live`、`/health/ready` 和 `/ws` 共享这一套传输设置。

### 玩家连接时发生了什么

~~~text
客户端                                              服务器
  │ ── TCP 连接 ──────────────────────────────────▶ Ranch
  │ ◀─ TLS 握手，服务器提供证书并证明持有私钥 ─────▶ Erlang SSL
  │    客户端检查信任链、有效期和访问的主机名
  │ ── 加密的 HTTP/1.1 GET /ws，提供 card-game.v2 ─▶ Cowboy
  │ ◀─ 101 Switching Protocols，选择 card-game.v2 ── WebSocket init/2
  │ ── 加密的 WebSocket 二进制消息 ────────────────▶ 解密、还原消息
  │                                                handle_binary/2
  │                                                lookup(1001)
  │                                                protocol_codec:decode_request/3
  │                                                network_handler:handle/3 → network:heartbeat/0
  │ ◀─ 加密的 WebSocket 响应 ────────────────────── 编码、封包、加密
  │    客户端解密后读取 RequestId 和 server_time
~~~

**加密范围包含游戏包头和正文。** 服务端的 `websocket_handle/2` 已经拿到解密并还原的游戏包，因此仍可使用原来的 Erlang 二进制模式匹配。脚本也在解密之后打印十六进制数据，所以看到 `E9 03` 是正常的。网络上仍可以观察到连接地址、流量大小和时序。TLS 提供的传输保护见 [RFC 6455 第 10.6 节](https://www.rfc-editor.org/rfc/rfc6455.html#section-10.6)。

本次使用服务端证书认证。没有启用双向 TLS 或游戏层二次加密。握手后连接处于 `connected`，直到 1101 验证通过才进入 `authenticated`。

## 5. 证书由谁检查

开发机上的 CA 是本地签发证书的机构。脚本创建一对 CA 密钥和证书，再给服务器签发一张只在本机测试使用的证书。服务端加载自己的证书与对应私钥，客户端只需信任 CA 公共证书。

| 文件 | 用途 | 谁要访问 |
| --- | --- | --- |
| `ca.crt` | 信任开发 CA，验证服务器证书 | 本地测试客户端 |
| `ca.key` | CA 私钥，签发本地证书 | 仅开发证书生成过程 |
| `server.csr` | 服务器证书签名请求 | 仅签发过程 |
| `server.crt` | 服务端证书，包含 localhost 和 127.0.0.1 | 服务端 |
| `server.key` | 服务端私钥 | 只有服务端运行账号应能读取 |
| `sys.config` | 包含证书、私钥绝对路径的本地配置 | release 启动脚本 |

[generate_dev_certs.sh](../scripts/generate_dev_certs.sh) 使用 Bash 和 OpenSSL，在新目录生成 RSA 开发证书。`umask 077` 限制新文件权限。CA 有效期 30 天，服务器证书 14 天。脚本显式设置 CA 扩展，避免与部分机器上 OpenSSL 默认配置的 `basicConstraints` 重复。签发完成后用 `openssl verify` 校验服务器身份，再从 [sys.wss.config.example](../config/sys.wss.config.example) 生成带绝对路径的本地配置。release 会切换工作目录，绝对路径可以避免证书定位错误。

[gateway_tls:validate/2](../apps/card_game_server/src/gateway/gateway_tls.erl) 在监听前做三项检查。

1. `read_pem/3` 从磁盘读取文件并解码 PEM。参数为空、文件不存在或格式错误时，返回对应配置项和原因，避免把原始私钥字节放进错误元组。
2. `certificate/1` 解析证书链，取第一张证书的公钥。`private_key/1` 解码单个未加口令的 PEM 私钥。首版面向常规 RSA 和 ECDSA 证书，开发脚本生成 RSA。
3. `check_pair/2` 用私钥给固定的启动检查数据签名，再用证书中的公钥验证。结果用于发现证书与私钥配错的情况。这个检查在加载配置时进行，不会给每个游戏包签名。

服务端的启动检查只确认文件能解析和密钥配对。客户端连接时还要检查 CA 信任链、证书有效期和访问的主机名。启动成功并不意味着客户端一定会信任此证书。

## 6. 本地实验

以下均在项目根目录运行。使用 OTP 27、rebar3、Bash、OpenSSL 和 Node.js 22+，健康检查示例还需要 curl。本地验证环境为 OTP 27.3.4.20、rebar3 3.28.1、OpenSSL 1.1.1f、Node.js 22.24.0。WS 和 WSS 示例分开启动，同一发行包只需构建一次。

### 实验 A，先确认 WS 工作正常

终端 A 编译、运行单元测试、打包并启动默认服务。

~~~sh
rebar3 do clean, compile, eunit
rebar3 as prod release
_build/prod/rel/card_game_server/bin/card_game_server foreground
~~~

终端 B 检查 HTTP 并发送游戏消息。切换到 WSS 前先停掉默认服务。

~~~sh
curl --fail http://127.0.0.1:8080/health/live
node scripts/protocol_smoke.mjs ws://127.0.0.1:8080/ws
_build/prod/rel/card_game_server/bin/card_game_server stop
~~~

### 实验 B，启动 WSS

终端 A 首次生成开发证书。目录已存在时可复用本次生成的文件。要换一套证书，请使用新目录，见下文。

~~~sh
test -d _local/certs || scripts/generate_dev_certs.sh
openssl x509 -in _local/certs/server.crt -noout -subject -issuer -dates -ext subjectAltName
RELX_CONFIG_PATH="$PWD/_local/certs/sys.config" \
    _build/prod/rel/card_game_server/bin/card_game_server foreground
~~~

配置示例按下列值覆盖默认配置，脚本会把两处路径填写为本机绝对路径。

~~~erlang
[{card_game_server, [
    {listen_ip, {127, 0, 0, 1}},
    {listen_port, 8443},
    {transport, wss},
    {tls_certfile, "/path/to/server.crt"},
    {tls_keyfile, "/path/to/server.key"}
]}].
~~~

终端 B 在保留证书校验的情况下测试 HTTPS、WSS 和实际端口。

~~~sh
curl --fail --cacert _local/certs/ca.crt https://localhost:8443/health/live
curl --fail --cacert _local/certs/ca.crt https://localhost:8443/health/ready
NODE_EXTRA_CA_CERTS="$PWD/_local/certs/ca.crt" \
    node scripts/protocol_smoke.mjs wss://localhost:8443/ws
_build/prod/rel/card_game_server/bin/card_game_server eval 'ranch:get_port(gateway).'
~~~

应分别得到 `live`、`ready`、16 条样例输出和 `8443`。如果本机 localhost 只解析到 IPv6，可改用 `127.0.0.1`，开发证书的 SAN 同时覆盖这个地址。`NODE_EXTRA_CA_CERTS` 在 Node 进程启动时加入开发 CA，本例只对这一条命令生效，见 [Node.js 命令行文档](https://nodejs.org/api/cli.html#node_extra_ca_certsfile)。

想确认是哪个 TLS 版本在工作，可以检查一次握手。

~~~sh
openssl s_client -connect 127.0.0.1:8443 -servername localhost \
    -verify_hostname localhost -CAfile _local/certs/ca.crt \
    -verify_return_error -alpn http/1.1 -brief </dev/null
~~~

查看协议版本、验证结果和密码套件。这里仅检查 TLS，不能替代游戏心跳。实验完成后停止本地节点。

~~~sh
_build/prod/rel/card_game_server/bin/card_game_server stop
~~~

### 实验 C，一次跑完两种模式

无需手动启动服务器。运行下面的命令会重新构建 release，测试调用发行包的启动脚本并使用操作系统分配的临时端口。

~~~sh
rebar3 do clean, compile, eunit
rebar3 ct
rebar3 as prod release
scripts/test_transport.sh
~~~

| 测试入口 | 验证内容 |
| --- | --- |
| [协议单元测试](../apps/card_game_server/test/protocol_tests.erl) | 含心跳业务、自动编解码、整组路由、处理模块的命令匹配、固定时间字节、最大请求 ID、错误方向、未知字段和旧命令拒绝 |
| [配置单元测试](../apps/card_game_server/test/game_config_tests.erl) | 检查明文模式、未知模式、证书缺失或格式错误、空闲超时和消息大小边界，以及最大登录请求能否放入最小允许的消息上限 |
| [session_SUITE](../apps/card_game_server/test/session_SUITE.erl) | 合成凭据下的真实 WSS 交互、并发接管、意外断线和空闲超时恢复、监督树重启及资源回收。详见[阶段联调](session-plan.md#批次-10-阶段联调与验收) |
| [test_transport.sh](../scripts/test_transport.sh) | 临时创建 CA 和证书，检查缺失、损坏或不匹配的私钥，确认发行包未配置测试验证器，分别启动和停止 WS、WSS 节点，检查端口可重新绑定 |
| [check_transport.mjs](../scripts/check_transport.mjs) | 两种模式的健康检查、子协议拒绝和协商、并发连接、登录与恢复拒绝、旧注册命令拒绝、文本和超限关闭。另对加密入口验证 TLS 1.2、1.3，拒绝不受信任的 CA、错误主机名以及明文 WebSocket |
| [protocol_smoke.mjs](../scripts/protocol_smoke.mjs) | 两种模式各发送 16 组相同应用层消息，逐字节检查错误回包，解析心跳响应并按本机发送和接收时间检查秒数 |

两组测试中，未知命令的回复都应为 `0f000000ea032a0000000000000008eb071004`。真实心跳的最后几字节随时间变化，检查时不要把时间写死。脚本最后一次心跳成功，也说明发送坏包后仍然可以复用连接。

## 7. 常见错误和恢复

| 看到什么 | 从哪里检查 |
| --- | --- |
| `invalid_config, transport` | 配置使用 Erlang 原子 `ws` 或 `wss`，不能写成字符串或 `https` |
| `missing_path`、`enoent`、`eacces` | 对应路径未提供、文件不存在或运行账号没有读取权限 |
| `invalid_pem`、`invalid_key` | 确认 PEM 可解码、证书链从服务器证书开始、私钥是当前支持的无口令格式 |
| `key_mismatch` | 当前私钥与证书不匹配，检查是否混用了两次签发的文件 |
| 进程启动正常，客户端仍报告证书错误 | 检查客户端 CA、访问域名或 IP、证书有效期和系统时钟。开发 CA 只在本机测试时显式信任 |
| WSS 连接失败且没有 HTTP 响应 | 检查监听端口和 `transport`，确保 WSS 对应 TLS 端口 |
| HTTP 400 且提示 `card-game.v2` | TLS 若已建立，继续检查 WebSocket 子协议声明 |
| 收到 `1002` 和错误码 6 | 已进入游戏协议层，检查组号，尤其是旧版命令未更新 |
| 收到 `1002` 和错误码 4 | 组已注册，命令尚未注册。例如 `1003` |
| `eaddrinuse` 或节点名冲突 | 检查先前启动的本地节点是否还在运行，集成测试使用临时端口 |

### 更换开发证书

`scripts/generate_dev_certs.sh` 拒绝覆盖已有目录。可执行 `scripts/generate_dev_certs.sh "$PWD/_local/certs-next"`，用新目录的 `sys.config` 重新启动服务，客户端改用新目录的 `ca.crt`。新旧 CA 不互相信任。确认成功后再按本地密钥管理要求处理旧文件。`_local/` 在 [.gitignore](../.gitignore) 中，勿将测试私钥复制进源码目录或提交 Git。

### 正式环境与回退边界

正式环境需准备匹配实际域名的受信任证书链和私钥，由部署环境单独提供。参考配置示例填写真实文件的绝对路径、监听地址和端口，限制私钥读权限，重启后用实际域名验证 HTTPS 与 WSS。当前实现采用启动时加载配置，尚未提供无中断证书热更新。本次验证只使用本机测试证书，没有部署到公网。

若 WSS 启动失败，保留错误信息，恢复上一套有效的 WSS 配置及配对证书，再验证健康检查和游戏心跳。服务不会在 WSS 初始化失败后自行改为 WS。若问题来自协议版本，需要配套恢复客户端和服务端的类型、命令表及握手版本。只改 `wss://` 或 `ws://` 无法解决命令不匹配。

## 8. 本次本机验证记录

最初接入 WSS 时，在不复制 `_build/`、`src/generated/` 和 `_local/` 的临时目录中重新构建，gpb 生成了 `common_pb` 和 `proto_10_pb`。26 项 EUnit 全部通过，prod release 构建成功。脚本依次启动两个临时监听器，WS 和 WSS 各通过 12 组消息，证书拒绝、旧版握手拒绝、并发收发和关闭码检查也通过。

另外，用 release 自带的 `foreground` 脚本和开发证书启动了本机 8443 端口。HTTPS 的两个健康检查分别返回 `live`、`ready`。以下是本次 OpenSSL 输出节选，其他客户端协商的密码套件可能不同。

~~~text
Protocol version: TLSv1.3
Ciphersuite: TLS_AES_256_GCM_SHA384
Verification: OK
Verified peername: localhost
~~~

保持一条 WSS 连接时执行 `stop`，客户端收到关闭事件，停止命令正常退出，8443 端口可重新绑定。另一次启动故意将服务器证书与不配对的私钥组合，OTP 返回 `{invalid_config,tls_keyfile,key_mismatch}`，顶层监督进程尚未启动。这两项实验分别验证正常停机和错误配置下的启动行为。

分组路由改造后，重新运行 `rebar3 do compile,eunit`、`rebar3 as prod release` 和 `scripts/test_transport.sh`。27 项 EUnit 通过，发布包构建成功，WS 与 WSS 各通过 12 组消息。
