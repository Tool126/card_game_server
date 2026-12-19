# 阶段 3 执行计划 · 从连接到玩家会话

**批次 1～9 已实现，下一步是[批次 10 阶段联调与验收](#批次-10-阶段联调与验收)。** 本阶段从 `6484d19` 起步，对应[总计划](implementation-plan.md#后续批次)的“会话与角色进程”。单服只使用 `role_id` 标识玩家。新老玩家都发一次 `1101`，服务端验证 ticket 后检查角色，缺失时自动初始化。客户端无需注册、选角或单独进服。当前协议定义见[编号表](protocol.md#2-怎样给功能分配编号)。

### 已完成的可靠性修复

| 范围 | 行为 | 验证位置 |
| --- | --- | --- |
| 会话 | 验证器在独立进程执行，最多等待 2 秒。登记、登出各等 1 秒。登记前检查连接存活和期限，通过原子操作确定提交或取消，已取消的请求无法顶掉旧连接。结果不确定时回 1002 并关闭连接。 | `session_tests`、`session_mgr_tests`、`session_smoke.mjs` |
| 启动与恢复 | 校验空闲超时和消息上限。ready 探测管理器是否响应。顶层监督进程允许 10 秒内重启 3 次。 | `game_config_tests`、`session_SUITE` |
| 错误回包 | 对照生成的 ErrorCode 枚举校验业务错误，排除默认值和未知值。客户端行为及固定字节见[协议文档](protocol.md#11-组的客户端约定)。 | `protocol_tests` |
| 首次登录 | 通过身份验证后串行检查角色，仅在缺失时初始化。排队超时或调用方已退出时放弃写入。 | `role_mgr_tests`、`session_tests`、`session_smoke.mjs` |
| 角色 | 未确认启动的进程限时回收，停止前核对目标和截止时间。就绪检查覆盖三个服务。 | `role_tests`、`session_SUITE` |
| 角色绑定 | 登录复用或启动角色，按连接 PID 和绑定引用确认所有权，独立监控连接和角色。 | `session_tests`、`session_mgr_tests`、`session_SUITE` |
| 查询自己的角色 | 2001 通过已绑定的角色进程读取，覆盖超时、顶号和不同玩家的并发查询。 | `protocol_tests`、`session_smoke.mjs` |
| 会话失效 | 到期和角色退出先撤权，随后推送 1104 并关闭。角色执行时独立核对期限。 | `session_tests`、`session_mgr_tests`、`session_SUITE`、`session_smoke.mjs` |

## 1. 当前进度和目标

以角色 101 为例，目前登录成功后，`role_mgr` 里已有一份角色记录，`session_mgr` 知道哪条连接属于 101。角色进程已经运行，登录的连接可以直接发 `2001` 查看自己的角色资料。

| 顺序 | 客户端能做什么 | 本批依赖 |
| --- | --- | --- |
| 6 → 7 | 登录后发 `2001` 查看自己的资料 | 先让登录绑定唯一角色进程，再让查询验证调用者 |
| 8 → 9 | 收到失效通知，或在意外断线后恢复 | 先统一撤权和回收，再为符合条件的断线保留角色 |
| 10 | 用两台设备演示登录、接管、掉线、恢复和登出 | 批次 6～9 的成功、失败和超时分支都已单独验证 |

**阶段 3 最终演示**使用一名新玩家和一名老玩家，两人都直接登录。登录后可以读取自己的角色信息。断网后用新连接恢复原来的角色进程，再主动登出。服务端能证明旧连接、旧凭据和迟到的超时消息都不会影响新连接。

范围限定为单节点和内存测试数据。本阶段不交付生产账号体系、MySQL、跨节点恢复、背包或战斗。重启后要求重新登录，临时创建的角色会丢失。持久化和重启恢复归阶段 4。

## 2. 从基线开始的改动

| 相关源码 | 基线能力 | 本阶段改动 |
| --- | --- | --- |
| [gateway](../apps/card_game_server/src/gateway/gateway.erl) 和 [websocket_handler](../apps/card_game_server/src/gateway/websocket_handler.erl) | 单监听器选 WS 或 WSS，握手选择 `card-game.v2`，初始状态为空 map，普通进程消息被忽略 | 在 WebSocket 接管后初始化连接状态，在 `websocket_info/2` 处理带会话标识的通知，断开时清理 |
| [mapping](../apps/card_game_server/src/protocol/mapping.erl) 和 [protocol_codec](../apps/card_game_server/src/protocol/protocol_codec.erl) | 按组找到 handler 和 gpb 模块，按类型名识别 Request、Response | 已登记 11 组并接入 Push 编码。角色查询已登记 20 组，12 组保留 |
| [protocol](../apps/card_game_server/src/protocol/protocol.erl) 和 [network_handler](../apps/card_game_server/src/mod/network/network_handler.erl) | 包头、请求 ID、错误回包、心跳都已可用 | 保留 `handle_binary/2` 和 `handle/3` 接口，在调用有副作用的业务之前校验状态和所有权 |
| [card_game_server_sup](../apps/card_game_server/src/core/card_game_server_sup.erl) 和 [health_handler](../apps/card_game_server/src/gateway/health_handler.erl) | 顶层只有网关，两个健康检查均为静态响应 | 加入会话管理和玩家监督，ready 反映必要进程可用性，live 只检查服务存活 |

**保留不动的约定**包括路径 `/ws`、子协议 `card-game.v2`、14 字节小端包头、`Cmd div 100` 分组、`1001` 心跳和 `1002` 错误。沿用嵌套消息，直接编解码内部类型。保留 `1003` 未实现用例，保留旧版 `10010/10099` 拒绝用例。组内 00 保留。

### 从 bwgame 参考哪些行为

以下是对本地旧项目的源码对照，路径相对 bwgame 根目录。旧命令号仅帮助查源码。

| 旧项目位置 | 观察到的行为 | 本项目取舍 |
| --- | --- | --- |
| `server_core/src/websocket_handler.erl` 的 `routing/3`、`do_call/5` | 根据映射选择连接处理或角色进程处理 | 保留职责划分。连接内只做轻量处理，角色操作交给玩家进程，跨进程调用设超时 |
| `server/src/pp/pp_login.erl` 的 `10000` 和 `handle_enter/3` | 登录时取角色列表，进服前检查角色归属。在线时可切换连接 | 1101 验证通过后自动初始化缺失的角色记录。客户端无需选角或单独进服 |
| 同文件的 `role_switch` 相关逻辑和 `server/src/mod/role/role_online_mgr.erl` 的 `join/1`、`leave/1` | 切换连接时调整在线登记并通知旧连接 | 单节点先由一个管理进程串行更新绑定，明确交接生效点 |
| `server/src/mod/role/role.erl` 的 `handle_info(disconnect, ...)` | 断线后启动 60000 毫秒定时器 | 默认沿用 60 秒宽限期。定时消息携带会话代次和计时引用，恢复后迟到的消息无效 |

## 3. 状态、进程和协议约定

### 谁保存什么

~~~text
card_game_server_sup
├── role_mgr                      已初始化的角色记录
├── session_mgr                   角色 ID 与当前连接的绑定
├── role_sup                      按角色 ID 管理动态子进程
│   ├── role(101)                 登录时启动或复用
│   └── role(102)
└── gateway                       Ranch / Cowboy 管理连接
    ├── WebSocket 连接 A           只保存自己的状态与当前绑定
    └── WebSocket 连接 B
~~~

- `session` 负责校验连接状态和登录凭据。验证器在独立临时进程运行。`role_mgr` 仅接收验证后的 `RoleId`，保存角色记录，不接收 ticket。
- 连接进程保存 `phase`，绑定成功后加入 `role_id`、`role_pid` 和 `binding_ref`。`session_mgr` 分别监控连接和角色进程。
- `role_sup:start_role(RoleId)` 从 `role_mgr` 读取记录，再用 `RoleId` 作为动态子进程唯一键。单个 `role` 使用 `temporary` 策略，退出后由监督进程移除。重启同一角色须再次调用启动接口。
- 顶层使用 `rest_for_one`。会话管理器重启时，角色进程与网关一起重启，原有内存记录保留。若 `role_mgr` 重启，记录清空，其余子树一并重启。停机先关接入，再依次结束角色进程、会话管理和角色数据管理。

### 当前连接状态

~~~text
新连接 connected ──1101 登录──▶ authenticated，首次建角并绑定角色进程
   authenticated ──1102 登出──▶ connected，释放绑定与角色进程
   authenticated ──到期或角色退出──▶ 撤权，尽力推送 1104 后关闭连接
意外断开 ──▶ 原连接进程结束，session_mgr 撤权并将会话转为 detached
   detached ──新 WSS 连接 1103 恢复──▶ authenticated，复用角色进程，轮换凭据
   detached ──窗口或会话到期──▶ 释放角色进程，清除凭据摘要
~~~

批次 9 引入待恢复状态 `detached`，它属于服务端保留的会话。原连接进程此时已经退出。心跳沿用 Unix 秒回包，内部超时比较使用单调时钟。

### 新命令的最小合同

11 组已实现的字段见 [proto_11.proto](../apps/card_game_server/proto/proto_11.proto)。新增命令先约定方向与字段号，并固定成功、失败样例。

| Cmd | 操作与允许状态 | 关键请求 → 成功结果 | 进度 |
| --- | --- | --- | --- |
| 1001 | 所有存活连接 | 空 → server_time | 已实现 |
| 1101 | 登录，仅 connected | ticket → role_id、恢复凭据，确认角色记录并建立会话 | 批次 2、4、9 |
| 1102 | 登出，authenticated | 空 → 成功，连接退回 connected | 批次 2 |
| 1105 | 重复登录通知，仅服务端 | Push，原因 REPLACED，旧连接随后关闭 | 批次 3 |
| 2001 | 查询自己，仅有效的 authenticated 连接 | 空 → role_id、name、level、exp、created_at | 已实现，批次 7 |
| 1104 | 会话失效，仅服务端 | Push，EXPIRED 或 ROLE_DOWN | 已实现，批次 8 |
| 1103 | 恢复，仅新建的 connected WSS 连接 | 恢复凭据 → role_id、新恢复凭据 | 已实现，批次 9 |

- 包头、方向、解码异常仍走 1002。已在 [common.proto](../apps/card_game_server/proto/common.proto) 的 0～6 后追加 `INVALID_STATE = 7`，用于请求所处阶段非法。未知功能、错误方向和损坏正文仍按原顺序判断。组内 handler 按完整 Cmd 选择业务函数。由 `session:login/2`、`session:logout/1` 等业务入口检查允许阶段，缺失身份时拒绝执行。
- 成功回原 Cmd，Response 只携带成功数据。登录与恢复成功都返回 `role_id` 和 `resume_token`，登出返回空正文。认证失败、角色服务不可用和恢复失败等业务错误均通过 `1002` 返回原 Cmd 和公共错误码。认证错误码为 `INVALID_TICKET = 8`、`WSS_REQUIRED = 9` 和 `AUTH_UNAVAILABLE = 10`。失败不得携带会话凭据。请求和响应沿用原非零 RequestId，推送使用 0。RequestId 只关联一次收发。
- 推送由 `protocol_codec` 定位 `Proto_<Cmd>.Push`，`protocol` 复用既有包头编码，`websocket_info/2` 调用 `session:matches_binding/2` 核对绑定，匹配时将推送和关闭指令交给 Cowboy。关闭前尽量通知旧客户端，通知丢失也必须完成撤权。客户端收到断开后需能自行重新认证。
- 认证仅使用本地受控 WSS 测试环境和合成凭据。测试替身放在测试范围内，通过测试启动入口注入，发行包不允许用任意角色 ID 登录，缺少验证器时明确拒绝认证。WS 保留心跳回归，拒绝登录。恢复凭据使用 32 字节密码学随机数，管理器只保存 SHA-256 摘要，成功恢复后立即轮换。禁止在 URL、日志和失败回包中暴露凭据。参考 [OWASP 会话管理建议](https://cheatsheetseries.owasp.org/cheatsheets/Session_Management_Cheat_Sheet.html)。

## 4. 分批实施与验收

批次 1～9 已完成，测试、协议样例和相关文档已同步。批次 10 通过后进入阶段 4。

### 批次 1 连接状态与校验入口

1. 在 `websocket_init/1` 初始化 connected 和连接建立时间，区分实际传输方式。使用服务器握手信息，禁止从客户端业务字段推断传输方式。需要传给回调的业务状态与 Cowboy 的 Options 分开。
2. 为 11 组定义状态检查规则与非法状态错误的字节样例。随首次注册对应组接入真实命令，尚未实现的组继续走未知模块。错误返回保留当前状态。
3. 验收两个连接状态独立，心跳不升级身份，非法请求不调用业务。未注册命令、错误方向、短包及两种传输的旧样例保持原结果。

### 批次 2 登录、登出和基本清理

1. 新增 `session_handler:handle/3` 路由、`session.erl` 业务模块、会话管理器及独立的合成凭据验证入口。先校验请求大小、必填项、传输方式和凭据，成功后才登记。登录失败不能挤掉已有连接。
2. 管理器在 `bindings` 中按 `RoleId` 保存绑定，在 `monitors` 中按监控引用反查 `RoleId`，连接异常退出通过 `DOWN` 清理。正常登出主动解绑。`terminate/3` 只做尽力清理，处理重复释放。恢复功能接入前，断线立即回收。
3. 注册 11 组后调整 [protocol_tests.erl](../apps/card_game_server/test/protocol_tests.erl) 的边界断言。1100 从未知模块变成 11 组的未知命令，仍用 65535 检查未注册组。新增 WSS 登录成功、凭据非法、重复发登录、主动登出、强制结束连接和 WS 拒绝认证用例。

### 批次 3 两台设备争用同一账号

1. 最后成功登录的连接接管会话。管理器串行切换所有者，旧绑定先失效，向新连接回复成功之前必须完成撤权。旧登录状态不能仅靠等待 socket 关闭清除。处理登出时核对当前所有者。
2. 接入 1105 推送。为通知、登出、连接 `DOWN` 和超时事件带上对应引用。处理前匹配当前登记，过期事件直接忽略。管理器到连接只发送异步通知，避免两端相互等待。
3. 验收 A、B 同时登录同一账号，最终仅一条有效绑定。将 A 的退出事件延后到 B 登录成功之后，B 仍能正常操作。A、B 也各登录不同账号并使用相同 RequestId，验证不会串包。

### 批次 4 首次登录自动初始化角色

1. `session_handler:handle/3` 将 1101 转给 `session:login/2`。检查连接阶段和 WSS，校验 ticket 后取得 `RoleId`。客户端无需提供角色 ID 或发送单独的注册命令。
2. [role_mgr:ensure_role/1](../apps/card_game_server/src/mod/role/role_mgr.erl) 在同一次回调中检查记录。已有角色保留全部数据，新角色名称默认为 `Player` 加角色 ID，等级 1、经验 0，创建时间为 Unix 秒数。排队期间调用进程退出或请求过期时放弃创建。
3. 数据就绪后进入角色启动与绑定流程，角色服务失败时返回 15，旧连接保持有效。若数据写入后会话登记失败，下次登录仍复用这份记录。
4. 验收两条 WSS 连接并发首次登录同一角色。只创建一份记录，最后成功登录的连接持有会话。无效凭据不会创建角色，老玩家再次登录时保留原有等级、经验和创建时间。

### 批次 5 角色进程与监督

1. [role_sup](../apps/card_game_server/src/mod/role/role_sup.erl) 负责创建和查重。服内直接启动不存在的角色返回 `{error, not_found}`。并发启动同一个角色时仅一个调用拿到 `{ok, Pid}`，其余收到 `{error, {already_started, Pid}}`。未获启动确认的进程自行回收。
2. [role](../apps/card_game_server/src/mod/role/role.erl) 实现 gen_server，提供 `get_info/1` 和 `stop/1`。按 PID 停止，过期的 PID 不影响新角色。单个角色崩溃时，其他角色和内存记录保留。
3. 验收并发启动、无效消息、排队超时、启动者退出、角色崩溃隔离、依赖重启与就绪探测。此处的服内接口由批次 6 扩展为登录时自动启动和绑定。

### 批次 6 登录接入角色

**目标**是让 `1101` 成功时同时具备一份记录、一个可用的角色进程和一个有效绑定。本批保留登录请求、成功响应和客户端操作顺序。

~~~text
1101(ticket) → session:login/2 → 验证取得 RoleId
    → role_mgr:ensure_role(RoleId)    缺失才初始化记录
    → role_sup:start_for_login(RoleId) 启动或找到同一角色的进程
    → session_mgr 与 role 确认归属    RoleId、ConnPid、BindingRef、RolePid
    → 连接进入 authenticated          回复 1101(role_id, resume_token)
~~~

1. **准备角色**。[session](../apps/card_game_server/src/mod/session/session.erl) 组织登录流程。沿用 `role_sup` 按角色 ID 查重的能力，区分本次新启动的 PID 与 `already_started` 返回的 PID。两种情况都要确认角色仍能响应且属于该 ID。登录路径保留新进程的启动定时器，确认绑定后才取消。未绑定的新进程到期自行退出。已有角色在失败时保持原状。
2. **确认归属**。[session_mgr](../apps/card_game_server/src/mod/session/session_mgr.erl) 按 `RoleId` 串行决定谁持有会话，分别监控连接与角色。每次成功绑定使用新的 `BindingRef`。角色进程处理客户端操作时核对调用方 PID 和引用。连接保存当前 `role_pid` 和引用，登出时一起清除。加载角色和等待启动放在管理器回调之外，避免一个角色拖住其他登录。
3. **接管与失败**。沿用登记的提交与取消机制。提交前确认连接、角色和请求期限，取消成功则旧绑定继续有效。`session_mgr:bind/2` 在连接进程内调用 `role:attach/5`。角色进程串行处理绑定与查询，通过 `session_mgr:claim/5` 提交登记。角色确认新绑定、旧连接失权后才给新连接回成功。旧连接由现有 `1105` 通知关闭。若提交后无法确认结果，撤销不确定的绑定，沿用 `SESSION_UNAVAILABLE` 和关闭码 `1011`，要求重新登录。
4. **清理**。登出、断线和角色退出按下表处理。清理前同时核对本次绑定和目标进程，尤其要防止旧清理请求停掉已被新连接复用的同一 PID。失败时只回收本次启动且仍无人持有的进程，保留已初始化的记录。所有跨进程等待设上限，禁止两端相互同步等待。

| 事件 | 会话和角色进程 | 客户端结果 |
| --- | --- | --- |
| 角色启动失败或提交前角色不可用 | 撤销本次准备，保留原会话 | `1002 / ROLE_UNAVAILABLE`，可重试 |
| B 成功接管 A | 同一角色 PID，换连接与绑定引用，忽略 A 迟到的登出、断开和 `DOWN` | A 收到 `1105` 后关闭，B 登录成功 |
| 主动 `1102` | 撤权并回收角色进程，内存记录保留 | 连接回到 `connected`，可再次登录 |
| 连接异常退出 | 批次 9 起撤权并限时保留已确认的会话和角色进程 | 重新连接后走 `1103` 或 `1101` |
| 角色进程异常退出 | 只撤销对应会话，清掉监控，其他角色继续运行 | 关闭匹配连接，批次 8 起关闭前尽力推送 `1104` |

**验收**用 `session_tests`、`session_mgr_tests` 和 `role_tests` 覆盖并发首次登录、接管、启动超时、绑定取消、提交后超时、连接在启动确认后退出、旧停止请求迟到和角色崩溃。用 Common Test 观察真实监督树中的 PID 与绑定数。两个客户端争用 101 时最多一个有效持有者，角色 102 仍可正常登录、登出。

### 批次 7 查询自己的角色

1. 新增 `proto_20.proto` 的 `Proto_2001.Request` 和 `Response`，通过现有编译流程生成代码，在 `mapping` 登记 20 组。空请求不接受客户端指定查询目标。响应字段依次为 `role_id`、`name`、`level`、`exp`、`created_at`，字段号 1～5。同步协议编号表和固定字节样例。
2. `mod/role/role_handler.erl` 只定义 `handle/3`，用 `case` 组装成功响应或透传错误。由角色业务入口检查登录状态，再向当前 `role_pid` 发起有超时的查询。角色进程执行时核对调用方和绑定引用，避免旧连接在接管后继续读取。服内 `get_info/1` 不承担客户端鉴权。
3. 未登录、已登出或绑定过期返回 `1002 / INVALID_STATE`。角色调用超时返回 `1002 / ROLE_UNAVAILABLE`。查询不创建记录、不启动进程、不重新绑定。

**验收**用 EUnit 核对映射、方向、字段和错误码。WSS 客户端分别登录 101、102，使用相同 RequestId 查询，各自只收到自己的资料。首登 101 可读到 `Player101`、等级 1、经验 0。登出再登录后创建时间保持不变。额外传入未知字段也不能改变查询目标。

### 批次 8 会话失效与通知

1. 由 `session_mgr` 统一处理主动登出、顶号、角色退出和会话到期，先撤权再通知。会话设置绝对截止时间，业务操作执行时也核对期限。配置 `session_lifetime_ms` 默认 86400000 毫秒，从登记成功起计 24 小时，心跳不续期。它独立于 Cowboy 空闲超时和批次 9 的重连窗口。
2. 在 `proto_11.proto` 新增 `Proto_1104.Push`，会话到期用 `EXPIRED = 1`（关闭码 4002），角色进程退出用 `ROLE_DOWN = 2`（关闭码 1011）。由 `websocket_info/2` 核对绑定，匹配时发送 RequestId 为 0 的推送并关闭。顶号继续用 `1105`，主动登出只回复 `1102`。推送送达与否不影响撤权。
3. 使用单调时钟判断是否到期。过期定时消息须与本次会话及计时引用匹配。覆盖到期前、恰好到期和到期后，模拟定时消息晚到，以及旧角色退出与新登录交错。

**验收**角色 101 崩溃或到期后无法继续查询，102 正常。旧通知不会关闭新连接。客户端反向发送 `1104` 返回 `INVALID_DIRECTION`。测试覆盖未能发出推送时的清理。

### 批次 9 断线恢复

1. 保留 `1101.Response` 的 `role_id = 2` 和原保留字段，追加字段 3 传递恢复凭据。新增 `1103.Request` 和 `Response`。仅允许新 WSS 连接在 `connected` 状态请求恢复，成功后发放新凭据。旧客户端仍可用 ticket 走 `1101`。
2. 仅意外断线转入 `detached`，撤销旧连接操作权，保留角色进程。从管理器确认断线起计时，`session_resume_window_ms` 默认 60000 毫秒，以恢复窗口和会话绝对期限中较早者为准。主动登出、顶号、结果不确定而关闭、角色退出和到期均不保留原恢复资格。
3. 管理器串行核对凭据摘要、状态、期限和角色存活情况。成功恢复更换连接、绑定引用和凭据，复用原角色 PID，保留绝对截止时间。旧连接尚未清理时允许稍后重试。窗口内重新走 `1101` 成功也会使原凭据失效。
4. 截止点及之后拒绝恢复，回收待恢复会话与角色进程。无效或已消费的凭据不能创建角色。恢复回包丢失时，客户端重新走 `1101`。错误沿用 `1002`，详见[客户端处理流程](protocol.md#断线恢复的客户端流程)。

**验收**并发恢复只成功一次，恢复前后连接 PID 不同、角色 PID 相同。补发旧断开通知和超时消息后，新连接仍能查询。测试恢复与重新登录交错、恰好到期、旧凭据重用、WS 请求恢复和节点重启。按截止时间和引用驱动测试，无需实际等待 60 秒。

### 批次 10 阶段联调与验收

- 扩展 [session_SUITE](../apps/card_game_server/test/session_SUITE.erl) 与 [session_smoke.mjs](../scripts/session_smoke.mjs)，复用临时 CA、随机端口和合成凭据。客户端验证收发，服务端检查 PID、绑定、监控和待恢复会话数。用消息确认和进程监控同步并发测试。
- 分别重启 `role_sup`、`session_mgr` 和 `role_mgr`，核对 `rest_for_one` 的影响范围。前两者重启保留角色记录，后者重启清空内存记录。失效会话不能恢复。管理服务无响应时检查 ready 返回 503，网关恢复后检查 200，停机后检查端口释放。
- 记录活跃及待恢复会话数、角色进程数和恢复耗时。全部登出或到期后，进程、监控和绑定数回到测试前水平，正常保留的角色记录单独统计。核对日志不含 ticket、恢复凭据、整包或私钥。
- 更新 [协议编号表](protocol.md)、[入门教程](current-workflow.md) 和 [README](../README.md)，运行下方完整回归。正式 release 单独验证 WS、WSS 和缺少验证器时拒绝认证。

## 5. 验收剧本与回退

以下是各批完成时应通过的场景。批次 9 开始，意外断线的预期从立即回收更新为限时保留。

| 批次 | 操作 | 应观察到的结果 |
| --- | --- | --- |
| 1～3 | A 登录后 B 登录同一角色 | A 收到 1105 后关闭，B 可以正常登出 |
| 4 | B、C 并发首次登录角色 103 | 只有一份角色记录，最后成功登录的连接持有会话 |
| 5 | 多个进程同时请求启动 101，再结束该角色 | 仅有一个 PID，退出后可重新加载原记录 |
| 6 | A 登录 101，B 接管后再投递 A 的断开事件，最后 B 登出 | A 和 B 先后使用同一角色 PID，B 登出后该 PID 退出，记录保留 |
| 7 | B 登录 101，C 登录 102，分别发 2001 | 各自只能读取自己的资料，登出后查询失败 |
| 8 | 结束 101 的角色进程，再模拟 102 会话到期 | 两次失效各自只影响对应连接，正常网络下收到 1104 后关闭 |
| 9 | A 断线，B 在窗口内用 1103 恢复，C 使用旧凭据 | B 复用角色 PID，C 恢复失败。B 登出后新凭据也不能恢复 |
| 10 | 重复执行接管、恢复、过期和监督树重启，最后停止服务 | 无孤立角色进程、失效绑定或残留监听端口 |

**当前回归检查**照 [README](../README.md) 的顺序执行。

~~~sh
rebar3 do clean, compile, eunit
rebar3 ct
rebar3 as prod release
scripts/test_transport.sh
~~~

专项验收入口包括[角色数据](../apps/card_game_server/test/role_mgr_tests.erl)、[角色进程](../apps/card_game_server/test/role_tests.erl)、[会话业务](../apps/card_game_server/test/session_tests.erl)、[会话管理器](../apps/card_game_server/test/session_mgr_tests.erl)和 [WSS 集成测试](../apps/card_game_server/test/session_SUITE.erl)。目前 12 组未注册，1201 返回 `UNKNOWN_MODULE`。20 组已接入，2001 的成功与错误包见[协议样例](protocol.md#20-组的角色查询)。1103 已支持断线恢复，1106 已移除并返回 `UNKNOWN_COMMAND`。客户端以非零请求编号发送 1104、1105 返回 `INVALID_DIRECTION`。

每批保留上一个验证通过的构建。若会话串号、角色重复或旧凭据可重用，停止推进，回退到上一批配套的服务端和测试客户端，清空本次隔离测试环境中的临时会话，重新执行回归。尚未引入数据库迁移。若进入阶段 4，先用同一套契约测试验证 MySQL 版本，再单独验收并发建角、事务失败、重启读取和写入结果不确定时的重试。
