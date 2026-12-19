# Card Game Server 实施计划

在 `card_game_server` 中建设一个基于 Erlang/OTP 的单节点游戏服务端框架。首版通过一个命令行客户端演示 WebSocket 登录、首次自动建角、心跳、断线重连，以及重启后从 MySQL 恢复角色状态。

本计划按独立开发的新项目制定，使用新客户端、空 MySQL 库和合成账号。

## 模块与首版范围

当前仓库已有 OTP application、顶层 supervisor、Cowboy 网关和 relx 配置，可以直接作为工程入口。

| 模块 | 职责 |
| --- | --- |
| 应用与监督树 | 监督连接、在线角色、数据库和监听器。就绪状态在依赖可用后开放，关闭时停止接收新请求并限时处理在途请求。 |
| HTTP 与 WebSocket | Cowboy 2 提供 `/ws`、`/health/live`、`/health/ready`。接入层处理连接、空闲超时、消息大小和背压。 |
| 协议与路由 | 在 `.proto` 定义请求、响应和错误码。协议层负责生成编解码、校验和按消息类型与认证状态分发。 |
| 认证与会话 | 校验 ticket 取得唯一的 `RoleId`，直接登录。由 `session_mgr` 串行更新连接与角色进程的绑定，处理顶号、登出和断线恢复。 |
| 角色运行时 | 每个在线角色由一个受监督的进程承载状态修改和生命周期。 |
| 持久层 | 以 `role_id` 为主键的 `roles` 表、版本化 SQL、MySQL 连接管理和角色数据读写。 |
| 配置与运维 | OTP 应用配置、启动校验、静态数据校验、Logger、本地运行与验收脚本。 |

首版交付首次登录自动建角、再次登录加载角色、心跳、断线重连和重启恢复。背包、卡牌对局等玩法留待基础流程完成后设计。

## 业务模块规范

每个业务在 `apps/card_game_server/src/mod/<业务名>/` 下集中维护，按职责拆分文件。先确认数据归谁管理，再决定是否需要独立进程。以下用卡牌和排行榜举例，当前已接入 [mod/network/](../apps/card_game_server/src/mod/network/)、[mod/session/](../apps/card_game_server/src/mod/session/) 和 [mod/role/](../apps/card_game_server/src/mod/role/)。

| 文件命名 | 职责 | 例子 |
| --- | --- | --- |
| `<业务名>_handler.erl` | 只定义 `handle/3`，按 Cmd 提取参数，用 `case` 组装成功响应，原样返回 `{error, ErrorCode}` | `card_handler` 从请求中取出卡牌 ID，调用 `card:upgrade/2` |
| `<业务名>.erl` | 校验业务条件，执行操作，返回结果和必要的状态更新 | `card` 检查升级条件、扣除金币、更新卡牌等级 |
| `<业务名>_lib.erl` | 提供可复用的计算和数据操作，优先使用纯函数 | `card_lib` 计算升级消耗，供单次升级和一键升级共用 |
| `<业务名>_mgr.erl` | 需要独立维护共享状态时，由监督树启动管理进程 | `rank_mgr` 接收多个玩家的积分更新，维护排行榜 |

`gen_server` 的消息回调保留兜底分支。未知同步请求由 `handle_call/3` 回复 `{reply, {error, bad_request}, State}`，避免调用方一直等待。未知异步消息由 `handle_cast/2` 和 `handle_info/2` 返回 `{noreply, State}`。三者都保留原状态。`bad_request` 仅用于进程间调用，不作为游戏协议错误码发送。

[网关](../apps/card_game_server/src/gateway/)负责 HTTP 和 WebSocket 收发。游戏命令按组进入 `mod/`，组内 handler 负责路由和协议适配。心跳由 `network_handler` 路由到 [network:heartbeat/0](../apps/card_game_server/src/mod/network/network.erl)。登录由 `session_handler` 路由到 [session:login/2](../apps/card_game_server/src/mod/session/session.erl)，由 `session` 检查连接状态和验证凭据。验证通过后由 `role_sup` 调用 `role_mgr:load_or_create/1` 读取或创建角色记录，再启动或复用对应角色进程，角色进程向 `session_mgr` 确认归属。

按需创建文件。单服一个账号对应一个角色，使用 `role` 表示单个角色进程。`role_mgr` 统一提供内存和 MySQL 两种模式的角色读取与初始化，`role_db` 负责角色 SQL，`role_sup` 按 `role_id` 监督动态角色进程。后续玩家私有的背包和卡牌数据计划由各自的角色进程管理。

业务函数统一返回 `{ok, ...}` 或 `{error, ErrorCode}`。错误码使用 [common.proto](../apps/card_game_server/proto/common.proto) 定义的枚举。handler 成功时返回 `{reply, ReplyMap, NewState}`，失败时透传错误。协议层统一用 1002 返回原命令号和错误码，包头可信时保留请求编号。只允许返回非零的错误枚举原子，非法值统一映射到 `INTERNAL_ERROR`。普通错误保留连接状态，`SESSION_UNAVAILABLE` 回包后关闭连接。业务 Response 仅包含成功数据，无数据时返回空消息。

给已有功能组加命令时，更新该组的协议定义、对应 handler 和必要的业务函数，同步客户端与测试。新功能组才需要在 [mapping.erl](../apps/card_game_server/src/protocol/mapping.erl) 登记组号、handler 和 gpb 模块。请求解码与响应编码由 [protocol_codec.erl](../apps/card_game_server/src/protocol/protocol_codec.erl) 统一处理。通用包头由 [protocol.erl](../apps/card_game_server/src/protocol/protocol.erl) 统一处理。

## 技术选型

| 用途 | 首版基线 |
| --- | --- |
| 运行时与构建 | Erlang/OTP 27.3.4.20、rebar3 3.28.1，沿用当前单 OTP application，生产包用 `rebar3 as prod release`。 |
| HTTP 与 WebSocket | Cowboy `2.22.0`。rebar3 解析 Cowlib 和 Ranch，记录实际解析的版本及 `rebar.lock`。 |
| 持久层 | MySQL 8.4 LTS、InnoDB、`utf8mb4`。MySQL/OTP 的 Hex 包名为 `mysql`，已锁定 `1.9.1`。 |
| 游戏协议 | WebSocket 二进制消息携带固定包头和 Protobuf 正文，通过 gpb 生成正文编解码。 |
| 配置 | `sys.config` 管运行参数和默认值，环境变量注入环境差异和密钥。静态数据使用 JSON 源文件，首版使用 OTP 27 自带 JSON 解码。 |

版本以 2026 年 12 月 13 日查询的正式发布为候选。阶段 1 用当前 OTP 编译并启动 Cowboy release，阶段 4 在 MySQL 8.4 上验证认证、SQL 事务和恢复，再固定验收环境。MySQL/OTP 每条连接由一个进程承载，应用通过受监督连接和有界租借管理并发。事务独占同一连接，出错归还前恢复连接状态，业务写操作使用参数化 SQL。

依赖来源见 [Cowboy 版本](https://hex.pm/packages/cowboy/versions)、[MySQL/OTP 1.9.1](https://hex.pm/packages/mysql/1.9.1)、[MySQL/OTP 接口](https://mysql-otp.github.io/mysql-otp/mysql.html)及 [MySQL 8.4 文档](https://dev.mysql.com/doc/refman/8.4/en/which-version.html)。

### 协议与配置

- 每条 WebSocket 二进制消息携带 `[Len:32/little][Cmd:16/little][RequestId:64/little][Protobuf Body]`。Len 为后续字节数，正文由 Cmd 和收发方向决定。客户端与服务端共享 .proto 和协议号表，通过 `card-game.v2` 协商线格式。新增业务命令时明确方向、认证要求和字段布局。默认本地调试用 WS，已支持通过配置切换到 WSS。详见[协议编号与 WSS 改造](protocol.md)。
- 按 `Cmd div 100` 分组，每组独立定义 `proto_<组号>.proto`。`mapping` 按组选择处理模块和 gpb 模块。`protocol_codec` 检查方向并调用生成的编解码函数，各组的 `handle/3` 匹配完整 Cmd 和解码后的参数。每个命令号用一个外层 `Proto_<命令号>` 组织消息。请求和成功响应共用命令号，直接编解码内部的 `Request` 或 `Response`。当前 10 组由连接进程处理，已接入 1001 心跳和 1002 通用错误。11 组由会话业务函数检查登录和登出状态。20 组的 2001 由角色进程核对绑定并返回当前资料。
- 配置分为部署参数和静态数据。release 使用 OTP 配置，应用读取环境变量并校验端口、超时和数据库连接参数。静态数据先以少量 JSON 样例演示校验、加载和按 ID 查找，构建中运行同一校验入口，覆盖唯一键、类型、范围及引用关系。后续需要表格编辑时，用 CSV 导出步骤生成同格式 JSON。只有实测启动或查询开销达到瓶颈时，再引入 Erlang 常量模块或运行时只读缓存，生成输出保持可复现。 [rebar3 release 配置](https://rebar3.org/docs/deployment/releases/) · [OTP 27](https://www.erlang.org/downloads/27)。

### 状态与持久化

首版从 `roles` 和建表版本记录起步。验证器提供的 `RoleId` 直接作为角色主键，无需账号映射表。首次登录只在缺少记录时插入默认值，并发创建由主键约束保证唯一，重试时读取已有进度。角色更新在事务提交后才更新进程状态并回复客户端。超时或断连导致提交结果未知时，先按业务唯一键或数据版本核对，避免重复写入。包头中的 `RequestId` 只关联一次收发。

单节点上，每个 `RoleId` 同时只允许一个有效连接。阶段 3 在重连窗口内复用原角色进程，节点重启会丢失内存记录。阶段 4 接入 MySQL 后，重启仍须通过 `1101` 重新认证，随后按 `role_id` 加载进度。连接、进程 PID 和恢复凭据都不写入角色表。

## 逐模块执行顺序

**当前处于阶段 4，已完成[批次 11～12 的 MySQL 基础设施、角色初始化与加载](mysql.md)，下一步是批次 13 的进度更新事务。** [阶段联调与验收](session-plan.md#批次-10-阶段联调与验收)记录了真实 WSS 交互、并发接管与恢复、监督树故障、停机回收以及本机负载测试结果。默认使用内存，启用 MySQL 后重启可重新登录读取原角色。

| 阶段 | 工作内容 | 阶段验收 |
| --- | --- | --- |
| 0. 工程基线 | 明确新客户端的首版流程、模块职责和依赖。 | 当前仓库通过 `rebar3 compile`，首版入口和验收条件明确。 |
| 1. 应用、配置、网络 | 先完成 OTP 启停、配置校验和 Logger，再接 Cowboy listener、健康检查及 WebSocket。按运行依赖增补监督子树。 | prod release 可启动和停止。HTTP 存活检查、WebSocket 往返、空闲连接关闭通过。 |
| 2. 协议 | 实现固定包头、命令路由、Protobuf 正文、心跳和错误回包。 | 清理后可重新生成和编译。固定字节样例、未知字段、非法包、错误方向、子协议协商和真实 WebSocket 往返通过。 |
| 3. 会话与角色进程 | 批次 1～10。用合成凭据和内存角色记录验证登录、角色查询、会话失效与断线恢复。 | 顶号后旧连接失权，窗口内恢复复用角色进程，登出或到期回收进程。 |
| 4. MySQL 与角色持久化 | 批次 11～13。用隔离测试库验证首次初始化、加载、更新和重启恢复。 | 并发首次登录仅写入一行。事务回滚、断连和重试不会覆盖已有进度。 |
| 5. 静态配置与成品验收 | 批次 14。增加少量合成配置、配置校验、命令行演示、运行说明及本地压测记录。审查发布包和运行依赖。 | 完整回归通过。演示覆盖自动建角、掉线、重连、重启再登录与角色恢复。 |

### 后续批次

按下表顺序推进，具体模块、异常分支和测试见[阶段 3 分批实施与验收](session-plan.md#4-分批实施与验收)。批次 13～14 是后续安排。

| 批次 | 交付内容 | 通过条件 |
| --- | --- | --- |
| [6](session-plan.md#批次-6-登录接入角色) 已完成 | 登录时启动或复用唯一的 `role`，绑定连接并处理退出 | 同号接管复用 PID，失败不误踢，登出及断线能回收 |
| [7](session-plan.md#批次-7-查询自己的角色) 已完成 | 新增 `2001`，由当前角色进程返回自己的资料 | 未登录、已登出或被替换的连接无法查询，两个玩家互不串号 |
| [8](session-plan.md#批次-8-会话失效与通知) 已完成 | 统一失效清理，接入会话有效期和 `1104` 通知 | 角色崩溃或会话到期后立即失权，旧事件不会影响新会话 |
| [9](session-plan.md#批次-9-断线恢复) 已完成 | 意外断线后允许新连接用 `1103` 恢复，轮换恢复凭据 | 窗口内角色 PID 不变，同一凭据只能成功一次，超时后回收 |
| [10](session-plan.md#批次-10-阶段联调与验收) 已完成 | 完成真实 WSS、多连接、监督树故障及发布包回归 | [验收剧本](session-plan.md#5-验收剧本与回退)通过，无残留绑定或孤立角色进程 |
| [11](mysql.md) 已完成 | 在隔离的 MySQL 8.4 空库执行版本化 SQL，建立 `roles` 表并接入受监督连接 | `role_id` 覆盖协议允许的非零 `uint64` 范围，重跑建表流程保留数据，连接等待有上限，断库和恢复时就绪检查反映实际状态 |
| [12](mysql.md) 已完成 | 在 `role_mgr` 现有初始化和读取接口后接入 MySQL | 复用内存版契约测试，验证并发首次登录、重复登录不重置、数据库不可用时不误踢 |
| 13 | 接通角色更新事务，重启后验证事务写入的结果 | 用合成数据改变进度，验证回滚、提交结果未知时的核对、重启后重新登录并用 `2001` 查回进度 |
| 14 | 静态配置校验、命令行演示和发布验收 | 从空库跑通首次登录到重启恢复，记录回归和压测结果，确认正式包未包含测试验证器 |

阶段 3～5 可用合成凭据完成本地验收。正式认证仍需明确 ticket 的签发方和校验方式，未配置验证器时继续返回 `AUTH_UNAVAILABLE`。客户端始终只需发 `1101` 登录，无需注册、选角或单独进服。

每次先选一个职责清晰的模块，把变更接到真实应用入口，运行该模块的测试再推进下一项。端到端测试使用隔离库和合成数据。发布包检查以应用清单、协议路由、schema 和配置源为准，核对移除的领域没有残留引用。从测试结果记录负载、持续时间、连接数、P95 延迟和错误率。

## 现有验证范围

当前验证覆盖固定包头、Protobuf 生成、固定字节样例、WS/WSS 心跳往返、TLS 证书校验、连接关闭、测试账号的并发首次登录与会话接管、角色进程互斥、查询鉴权、断线恢复、凭据轮换、退出清理和故障隔离。另在独立 MySQL 8.4.10 实例验证了版本化建表、参数化读写、连接回收、断库恢复及就绪检查。已通过 WSS 验证并发建角和重启后加载预置进度。真实认证和业务更新事务仍待后续阶段验证。
