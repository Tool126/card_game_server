# 批次 11 · MySQL 基础设施

批次 11 建立了游戏服访问 MySQL 的入口，默认关闭。即使启用数据库，当前 `1101` 登录仍由 `role_mgr` 在内存初始化角色，`2001` 从角色进程读取资料。把这两条路径接到持久化数据上属于批次 12。重启后需要重新登录。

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
| 日志 | 脚本检查测试虚拟机日志中是否出现本次生成的口令，发现时停止且不打印原始日志 |

## 启用本机开发库

1. 为这个项目准备一个独立的 MySQL 8.4 空库。使用有建表权限的账号，选定目标库后执行 [001_create_roles.sql](../apps/card_game_server/priv/sql/001_create_roles.sql)。应用启动不会自动执行 DDL。SQL 已打包到发行包的 `lib/card_game_server-*/priv/sql/` 目录。
2. 游戏用户只需在 `schema_migrations` 上有 SELECT 权限，在 `roles` 上有 SELECT、INSERT、UPDATE 权限。部署用的建表账号与运行时游戏账号分开管理。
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
| `mysql` | 默认 `disabled`。替换为 map 后启用连接池和数据库就绪检查 |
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
- 超时或断线无法证明写入失败。池不会重放 SQL。批次 13 将按业务唯一键或数据版本核对提交结果。
- `db:query/2` 只适用于单条语句。不能分多次调用它来执行一个事务。批次 13 需要在同一次租用中完成整个事务。

本批引入 MySQL/OTP 1.9.1，Hex 包名为 `mysql`，版本和校验值见 [rebar.lock](../rebar.lock)。驱动声明 LGPL-3.0-or-later，发行包包含该依赖。外部分发前需复核依赖许可和随包材料。
