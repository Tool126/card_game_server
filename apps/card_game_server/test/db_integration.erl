%% 由 scripts/test_mysql.sh 在独立虚拟机运行，使用脚本新建的临时实例。
-module(db_integration).
-export([run/0]).

run() ->
    Options = #{port => list_to_integer(os:getenv("TEST_MYSQL_PORT")),
                database => "card_game", user => "game", pool_size => 1},
    ok = application:load(card_game_server),
    ok = application:set_env(card_game_server, mysql, Options),
    ok = application:set_env(card_game_server, listen_port, 0),
    {ok, _} = application:ensure_all_started(card_game_server),
    try
        await(fun db:ready/0),
        version_check(),
        schema(),
        isolation(),
        recovery()
    after
        ok = application:stop(card_game_server)
    end,
    undefined = whereis(db_pool),
    {error, unavailable} = db:query(<<"SELECT 1">>, []),
    parallel_queries(Options),
    io:format("MySQL integration passed~n").

version_check() ->
    command("mysql", "--execute=INSERT INTO card_game.schema_migrations (version) VALUES (2)"),
    503 = status("/health/ready"),
    command("mysql", "--execute=DELETE FROM card_game.schema_migrations WHERE version = 2"),
    200 = status("/health/ready").

schema() ->
    {ok, _, [[1]]} = db:query(<<"SELECT version FROM schema_migrations">>, []),
    {ok, _, [[<<"existing">>, 1, 0, 123, 124, 1]]} =
        db:query(<<"SELECT name, level, exp, created_at, updated_at, version "
                   "FROM roles WHERE role_id = ?">>, [101]),
    Insert = <<"INSERT INTO roles (role_id, name, created_at, updated_at) VALUES (?, ?, ?, ?)">>,
    Name = <<"角色'🂡"/utf8>>,
    Max = 16#FFFFFFFFFFFFFFFF,
    ok = db:query(Insert, [Max, Name, 1, 2]),
    {ok, _, [[Max, Name]]} = db:query(<<"SELECT role_id, name FROM roles WHERE role_id = ?">>, [Max]),
    {error, {mysql, 1062, _}} = db:query(Insert, [Max, Name, 1, 2]),
    {error, {mysql, 3819, _}} = db:query(Insert, [0, Name, 1, 2]),
    {error, bad_request} = db:query(<<"SELECT ?">>, [bad_param]),
    {ok, _, [[Max]]} = db:query(<<"SELECT role_id FROM roles WHERE role_id = ?">>, [Max]),
    io:format("Schema, role ID bounds, Unicode and parameter binding passed~n").

isolation() ->
    {ok, _, [[Id]]} = db:query(<<"SELECT CONNECTION_ID()">>, []),
    ok = db:query(<<"SET @game_test = ?">>, [123]),
    {ok, _, [[Id, null]]} = db:query(<<"SELECT CONNECTION_ID(), @game_test">>, []),
    Pool = whereis(db_pool),
    {error, bad_request} = gen_server:call(Pool, unknown),
    gen_server:cast(Pool, unknown),
    Pool ! unknown,
    Parent = self(),
    %% 请求等待期间超时，恢复池进程后不能补做已过期的操作。
    ok = sys:suspend(Pool),
    try
        {error, timeout} = db_pool:run(fun(_) -> Parent ! late_execution end, 50)
    after
        ok = sys:resume(Pool)
    end,
    true = db:ready(),
    receive late_execution -> error(stale_request) after 0 -> ok end,
    Borrower = spawn(fun() ->
        db_pool:run(fun(_) -> Parent ! borrowed, receive stop -> ok end end, 2000)
    end),
    receive borrowed -> ok after 1000 -> error(lease_timeout) end,
    {error, busy} = db:query(<<"SELECT 1">>, []),
    503 = status("/health/ready"),
    exit(Borrower, kill),
    await(fun db:ready/0),
    {ok, _, [[NewId]]} = db:query(<<"SELECT CONNECTION_ID()">>, []),
    true = NewId =/= Id,
    {error, timeout} = db:query(<<"SELECT SLEEP(3)">>, []),
    await(fun db:ready/0),
    %% 模拟服内调用漏掉提交。未完成的事务必须被隔离。
    {error, unavailable} = db_pool:run(fun(Conn) ->
        ok = mysql:query(Conn, <<"START TRANSACTION">>),
        ok = mysql:query(Conn, <<"UPDATE roles SET level = 2 WHERE role_id = 101">>)
    end, 1000),
    await(fun db:ready/0),
    {ok, _, [[1]]} = db:query(<<"SELECT level FROM roles WHERE role_id = 101">>, []),
    io:format("Connection reset, saturation, caller exit and query timeout passed~n").

recovery() ->
    Pool = whereis(db_pool),
    RoleManager = whereis(role_mgr),
    GatewayPort = ranch:get_port(gateway),
    ok = role_mgr:ensure_role(102),
    {ok, Original} = role_mgr:load(102),
    %% 整个连接池失效也不能清掉内存角色或重启已有网关。
    exit(Pool, kill),
    await(fun() ->
        Current = whereis(db_pool),
        is_pid(Current) andalso Current =/= Pool andalso db:ready()
    end),
    200 = status("/health/ready"),
    RoleManager = whereis(role_mgr),
    {ok, Original} = role_mgr:load(102),
    GatewayPort = ranch:get_port(gateway),
    command("mysqladmin", "shutdown"),
    200 = status("/health/live"),
    503 = status("/health/ready"),
    command("mysqld", "--daemonize"),
    await(fun db:ready/0),
    200 = status("/health/ready"),
    RoleManager = whereis(role_mgr),
    GatewayPort = ranch:get_port(gateway),
    {ok, _, [[101]]} = db:query(<<"SELECT role_id FROM roles WHERE role_id = ?">>, [101]),
    io:format("Pool restart, database outage, recovery and HTTP checks passed~n").

parallel_queries(Options) ->
    ok = application:set_env(card_game_server, mysql, Options#{pool_size := 2}),
    ok = application:start(card_game_server),
    try
        await(fun() -> length(maps:get(idle, sys:get_state(db_pool))) =:= 2 end),
        Parent = self(),
        spawn_link(fun() ->
            Result = db_pool:run(fun(Conn) ->
                Parent ! {held, self(), Conn},
                receive release -> ok end
            end, 2000),
            Parent ! {returned, Result}
        end),
        {Task, First} = receive {held, T, C} -> {T, C} after 1000 -> error(no_lease) end,
        Second = db_pool:run(fun(Conn) -> Conn end, 1000),
        true = is_pid(Second) andalso First =/= Second,
        Task ! release,
        receive {returned, ok} -> ok after 2000 -> error(not_returned) end,
        exit(First, kill),
        await(fun() ->
            #{idle := Idle} = sys:get_state(db_pool),
            length(Idle) =:= 2 andalso lists:member(Second, Idle) andalso
                not lists:member(First, Idle)
        end),
        true = db:ready(),
        io:format("Concurrent connections and single-connection recovery passed~n")
    after
        ok = application:stop(card_game_server)
    end.

command(Name, Arg) ->
    Bin = filename:join(os:getenv("TEST_MYSQL_BIN"), Name),
    Config = filename:join(os:getenv("TEST_MYSQL_DIR"), "my.cnf"),
    Port = open_port({spawn_executable, Bin}, [exit_status, {args, ["--defaults-file=" ++ Config, Arg]}]),
    receive
        {Port, {exit_status, 0}} -> ok;
        {Port, {exit_status, Code}} -> error({Name, Code})
    after 30000 -> error({command_timeout, Name})
    end.

await(Check) ->
    await(Check, erlang:monotonic_time(millisecond) + 15000).

await(Check, Deadline) ->
    case Check() of
        true -> ok;
        false ->
            true = erlang:monotonic_time(millisecond) < Deadline,
            timer:sleep(25),
            await(Check, Deadline)
    end.

status(Path) ->
    {ok, Socket} = gen_tcp:connect({127,0,0,1}, ranch:get_port(gateway),
        [binary, {active, false}, {packet, http_bin}], 2000),
    try
        ok = gen_tcp:send(Socket, ["GET ", Path, " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"]),
        {ok, {http_response, _, Code, _}} = gen_tcp:recv(Socket, 0, 2000),
        Code
    after
        gen_tcp:close(Socket)
    end.
