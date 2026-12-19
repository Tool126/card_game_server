# 批次 11～13 · MySQL 与角色持久化

**启动时选择角色存储方式。** 默认 `mysql = disabled`，角色记录只保存在内存。启用 MySQL 后，新角色自动入库，老角色重新登录时加载资料。两种模式之间没有自动数据迁移。会话、进程和恢复凭据只在本节点内有效。

## 一次登录怎样读取角色

1. 客户端通过 WSS 发送 `1101`。凭据验证成功后，[session](../apps/card_game_server/src/mod/session/session.erl) 才调用 `role_sup:start_for_login/1`。正式凭据验证器仍需另行配置。
2. `role_sup` 先按 ID 启动或找到唯一角色进程，避免排队期间旧进程刚提交的进度被较早读到的资料遮住。`role:prepare/4` 在调用方进程中加载资料。[role_mgr:load_or_create/1](../apps/card_game_server/src/mod/role/role_mgr.erl) 检查角色 ID 和请求期限。MySQL 模式下，由调用方通过 [role_db](../apps/card_game_server/src/mod/role/role_db.erl) 向池申请连接。管理器可以继续处理其他玩家的请求。
3. 一条 `SELECT` 同时检查表版本并读取角色。比如角色 101 已经 7 级，直接返回已有资料，等级、经验、创建时间、更新时间和版本号都不修改。只有版本为 1 且角色确实不存在时才尝试插入。新角色 103 默认名为 `Player103`，等级 1、经验 0。
4. 插入时再检查版本。插入成功或遇到重复主键 1062 时，读回数据库中的记录。并发登录的请求都使用已落库的值。连接中断或超时后，客户端下次登录会先重新查询，服务端不会自动重放写入。
5. 新角色进程接收第一份成功加载的资料。复用已有进程时保留其当前状态，资料确认后才能绑定会话。数据库版本不符、断库、池满或超时都会让新登录收到 `1002` 和错误码 `15`，已有绑定保持不变。在线角色的 `2001` 查询和窗口内的 `1103` 恢复都复用原进程。节点重启后必须重新发 `1101`。

服内的 `role_mgr:load/1` 和 `role_sup:start_role/1` 只查已有记录，缺失时返回 `{error, not_found}`。`role_mgr:ensure_role/1` 保留原来的成功返回值 `ok`。

## 进度更新事务

[role:update_progress/4](../apps/card_game_server/src/mod/role/role.erl) 是服内业务入口。客户端不能通过协议直接设置等级或经验。以下示例在持有会话 `Auth` 的连接进程中执行，演示角色 101 从版本 1 更新到版本 2。

~~~erlang
{ok, #{version := 1}} = role:query(Auth),
{ok, #{version := 2}} = role:update_progress(Auth, 1, 7, 42),
{ok, #{version := 2}} = role:update_progress(Auth, 1, 7, 42),
{error, version_conflict} = role:update_progress(Auth, 1, 8, 55).
~~~

1. 角色进程按邮箱顺序处理请求，核对调用进程、角色 ID、绑定引用和会话有效期。已被顶号的连接不能更新。等级需为非零 `uint32`，经验需为 `uint64`，原版本必须能再加 1。具体的升级条件和奖励计算留给玩法模块。
2. 内存模式在 `role_mgr` 的一次回调中更新。MySQL 模式通过 [db:transaction/2](../apps/card_game_server/src/db/db.erl) 独占一条连接，检查表版本，用角色 ID 和原版本限定更新范围，同时更新等级、经验、更新时间和版本号。排队和数据库操作共享 1 秒期限。
3. 事务内读取记录，核对结果。若版本已是原版本加 1 且两个目标值相同，重复请求也返回成功。版本冲突时不覆盖数据库，角色进程使用核对到的当前资料。正常提交得到确认后，才把新进度交给角色进程并回复业务调用方。
4. 提交前返回错误或超时，事务回滚。提交阶段丢失回执时返回 `{error, commit_unknown}`，角色进程将旧资料标为待核对。下一次查询通过 `FOR SHARE` 等待在途事务结束，读不到确定结果时返回 `ROLE_UNAVAILABLE`。正常的 `2001` 仍从角色进程读取，响应不带版本号。

**遇到超时或未知结果时保留原版本和目标值。** 调用方可能先等到超时，收到 `ROLE_UNAVAILABLE`。可以用同一组参数重试，或读取当前记录核对。不要把目标经验当成增量再次叠加。若版本已推进多次，应按最新状态重新判断业务条件。该机制只能确认特定版本的目标进度，不能用来判定两次独立奖励是否来自同一个业务事件。

## 在隔离环境验证

使用 Erlang/OTP 27、rebar3、Node.js 22+、Bash、OpenSSL 和 MySQL 8.4 的完整二进制目录。目录下须有 `bin/mysqld`、`bin/mysql`、`bin/mysqladmin`。以普通用户在项目根目录运行，默认查找 `_local/mysql84`，也可以指定目录。

~~~sh
MYSQL_BASEDIR=/path/to/mysql-8.4 scripts/test_mysql.sh
~~~

[测试脚本](../scripts/test_mysql.sh) 先检查版本，再在 `/tmp` 新建私有数据目录。初始化时关闭 TCP，通过临时 Unix socket 在空库执行 SQL，生成随机管理口令和游戏用户口令。随后只在本机随机端口开放 TCP。脚本会启动和停止这台临时实例，结束后清理目录。若无法确认实例已停止，会保留目录并报错。不要把已有数据库的数据目录作为 `MYSQL_BASEDIR`。

| 场景 | [集成测试](../apps/card_game_server/test/db_integration.erl) 的预期结果 |
| --- | --- |
| 连续执行两次建表 SQL | 角色 101 的旧数据不变，只有一条版本记录。不兼容的测试表不能登记版本 1 |
| 角色 ID 与名称 | 最大值 18446744073709551615 可以回读，0 和重复主键被拒绝，中文、引号和四字节字符原样返回 |
| 就绪检查 | 版本号超前、断库或池满时 ready 为 503。断库时 live 仍为 200，恢复后 ready 自动回到 200 |
| 超时和异常 | 排队过期的请求不会补做。调用者死亡、慢查询超时会丢弃连接，未提交事务不会污染下个请求 |
| 并发与故障隔离 | 两个任务可同时使用不同连接。结束一条连接只补足缺口。连接池重启不更换角色管理器和网关 |
| 两种存储的共同约定 | 同一组测试验证只读查询、缺失建角、重复初始化保留资料和非法 ID 拒绝 |
| 断库与同号登录 | 通过 Erlang 协议入口模拟第二条连接登录 102，返回错误码 15。原角色 PID 和绑定引用不变，原连接仍能查询 |
| 锁等待 | 用三条数据库连接分别持有 105 的写锁、发起冲突建角、读取 102。冲突请求超时，未留下角色进程或绑定。锁释放并提交后，重试读到已提交的名称 |
| 事务回滚 | 修改后分别模拟业务拒绝、SQL 约束失败、回调异常和超时，核对原资料和版本未变 |
| 并发写入 | 两个事务以同一版本更新 106，只有一份目标生效，另一份收到版本冲突 |
| 丢失提交回执 | 等到 107 提交成功、结果仍在池进程邮箱时终止池进程。核对失败时拒绝返回旧资料。恢复读取后重试，版本只从 1 增至 2 |
| 重启与重复登录 | 通过 `role:update_progress/4` 把角色 101 更新为 7 级、经验 42。应用重启后旧恢复凭据失效，另一个 Erlang 虚拟机用真实 WSS 重复登录并通过 `2001` 读回进度 |
| 20 条 WSS 连接首次登录 103 | 测试将池容量设为 20。库中只有一行，19 条连接收到 `1105` 后关闭，最后一条可查询并登出。默认池容量为 4，满载时会拒绝新请求 |
| 日志 | 脚本检查测试虚拟机日志中是否出现本次生成的口令，发现时停止且不打印原始日志 |

## 启用本机开发库

1. 为这个项目准备一个独立的 MySQL 8.4 空库。使用有建表权限的账号，选定目标库后执行 [001_create_roles.sql](../apps/card_game_server/priv/sql/001_create_roles.sql)。应用启动不会自动执行 DDL。SQL 已打包到发行包的 `lib/card_game_server-*/priv/sql/` 目录。
2. 游戏用户只需在 `schema_migrations` 上有 SELECT 权限，在 `roles` 上有 SELECT、INSERT 和 UPDATE 权限。沿用批次 12 的开发库时，需要确认游戏账号可更新 `level`、`exp`、`updated_at` 和 `version`。无需变更表结构。部署用的建表账号与运行时游戏账号分开管理。
3. 将 [配置示例](../config/sys.mysql.config.example) 复制到 `_local/sys.mysql.config`，调整地址、端口、用户名、库名和连接数。示例沿用本机 WS。需要 WSS 时，把同一份 `mysql` 配置合并到已配置好证书的 `card_game_server` 配置节。
4. 启动进程从环境变量 `CARD_GAME_DB_PASSWORD` 读取口令。口令缺失或配置包含明文 `password` 字段时，应用拒绝启动。可在 Bash 子 Shell 中交互输入，退出后变量随子 Shell 清除。

~~~sh
rebar3 as prod release
(
    read -r -s -p 'MySQL password ' CARD_GAME_DB_PASSWORD
    echo
    export CARD_GAME_DB_PASSWORD
    export RELX_CONFIG_PATH="$PWD/_local/sys.mysql.config"
    _build/prod/rel/card_game_server/bin/card_game_server foreground
)
~~~

另开终端查看就绪情况。默认端口为 8080。

~~~sh
curl -i http://127.0.0.1:8080/health/ready
~~~

| 配置项 | 约束 |
| --- | --- |
| `mysql` | 默认 `disabled`。替换为 map 后启用角色存储、连接池和数据库就绪检查 |
| `host` | 默认 `"127.0.0.1"`，当前按本机 TCP 验收 |
| `port` | 1～65535，默认 3306 |
| `database`、`user` | 必填。与 host 一样使用无空白的可打印 ASCII 字符串 |
| `pool_size` | 1～32，默认 4 |

本批验证了本机 TCP 连接。游戏客户端的 WSS 只覆盖客户端到游戏服这一段，当前 MySQL 连接没有启用 TLS。跨主机部署前需要另行配置并验证数据库传输保护。

## 从调用到回收

[顶层监督进程](../apps/card_game_server/src/core/card_game_server_sup.erl) 将 [db_pool](../apps/card_game_server/src/db/db_pool.erl) 放在 `rest_for_one` 的末尾。池退出时只重启池。网关重启会连带重启后面的池，在途写入需要核对结果。池进程负责分配和回收，连接和执行 SQL 的临时任务都与池进程链接。连接建立放在临时任务中，启动网关无需等待数据库。单次建连最多 2 秒，失败从 500 毫秒开始退避，最长 10 秒。重连只补缺少的连接。

业务模块通过 [db:query/2](../apps/card_game_server/src/db/db.erl) 发送一条参数化语句。例如在已经启用数据库的节点上查询角色 101。

~~~erlang
db:query(<<"SELECT role_id, name FROM roles WHERE role_id = ?">>, [101]).
~~~

查询成功返回 `{ok, 列名列表, 行列表}`，没有匹配行时行列表为 `[]`。写入成功返回 `ok`。错误返回 `{error, Reason}`。SQL 错误保留编号和 SQLSTATE，省略可能包含数据的原始错误消息。业务层需要转换成游戏错误码。

- 池不维护额外的等待队列。没有空闲连接时立即返回 `busy` 或 `unavailable`。单条请求的等待、执行和连接重置共用 1 秒期限。就绪检查单独限制为 200 毫秒。
- 每个任务独占一条连接。预处理语句用完即释放，归还前重置会话变量。超时、调用者退出、连接异常或无法重置时，池丢弃连接并重新建连。
- 超时或断线无法证明写入失败。池不会重放 SQL。角色模块按原版本与目标进度核对提交结果。
- `db:with_connection/2` 让一次角色加载中的多条参数化语句共用同一条连接。管理器等待和数据库操作合计最多等 1 秒。`Query` 只能在回调进程内调用，各条语句独立提交。
- `db:query/2` 只适用于单条语句。不能分多次调用它来执行一个事务。`db:transaction/2` 仅用于事务性读写。回调返回 `{ok, Value}` 才允许提交，`{error, Reason}` 触发回滚。驱动重试次数为 0，回调中不要执行 DDL 或自行提交。

批次 11 引入 MySQL/OTP 1.9.1，Hex 包名为 `mysql`，版本和校验值见 [rebar.lock](../rebar.lock)。驱动声明 LGPL-3.0-or-later，发行包包含该依赖。外部分发前需复核依赖许可和随包材料。
