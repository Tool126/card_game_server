%% 由 scripts/test_mysql.sh 在独立虚拟机运行，使用脚本新建的临时实例。
-module(db_integration).
-export([run/0, wss/0]).

run() ->
    Options = options(1),
    ok = application:load(card_game_server),
    ok = application:set_env(card_game_server, mysql, Options),
    ok = application:set_env(card_game_server, ticket_verifier, fun
        (<<Id:64>>) -> {ok, Id};
        (_) -> {error, invalid_ticket}
    end),
    ok = application:set_env(card_game_server, listen_port, 0),
    {ok, _} = application:ensure_all_started(card_game_server),
    OldToken = try
        await(fun db:ready/0),
        version_check(),
        schema(),
        role_data(),
        isolation(),
        rollback(),
        recovery()
    after
        ok = application:stop(card_game_server)
    end,
    undefined = whereis(db_pool),
    {error, unavailable} = db:query(<<"SELECT 1">>, []),
    parallel_queries(OldToken),
    io:format("MySQL integration passed~n").

options(Size) ->
    #{port => list_to_integer(os:getenv("TEST_MYSQL_PORT")),
      database => "card_game", user => "game", pool_size => Size}.

connected() ->
    session:connected(#{transport => wss}).

version_check() ->
    command("mysql", "--execute=INSERT INTO card_game.schema_migrations (version) VALUES (2)"),
    503 = status("/health/ready"),
    {error, 'ROLE_UNAVAILABLE'} = role_mgr:ensure_role(104),
    command("mysql", "--execute=DELETE FROM card_game.schema_migrations WHERE version = 2"),
    200 = status("/health/ready"),
    {error, not_found} = role_mgr:load(104).

role_data() ->
    {error, bad_request} = role_mgr:load(0),
    {error, not_found} = role_sup:start_role(1),
    {ok, _, [[0]]} = db:query(<<"SELECT COUNT(*) FROM roles WHERE role_id = ?">>, [1]),
    #{created_at := Created} = First = role_mgr_tests:storage_contract(),
    {ok, _, [[Created, Created, 1]]} =
        db:query(<<"SELECT created_at, updated_at, version FROM roles WHERE role_id = ?">>, [1]),
    {ok, First} = role_mgr:load(1),
    {ok, #{name := <<"角色'🂡"/utf8>>}} = role_mgr:load(16#FFFFFFFFFFFFFFFF),
    io:format("Read-only lookup, role creation and idempotency passed~n").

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
    Expired = db:with_connection(fun(Query) ->
        {error, bad_request} = Query([bad_sql], []),
        {ok, _, [[1]]} = Query([<<"SELECT ">>, "? "], [1]),
        Query
    end, 1000),
    {error, bad_request} = Expired(<<"SELECT 1">>, []),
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
    {error, 'ROLE_UNAVAILABLE'} = session:login(<<104:64>>, connected()),
    [] = supervisor:which_children(role_sup),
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

rollback() ->
    {ok, Original} = role_mgr:load(101),
    Write = fun(Query) ->
        ok = Query(<<"UPDATE roles SET level = ?, version = version + 1 WHERE role_id = ?">>, [9, 101]),
        {ok, _, [[9, 2]]} = Query(<<"SELECT level, version FROM roles WHERE role_id = ?">>, [101])
    end,
    {error, cancelled} = db:transaction(fun(Query) ->
        Write(Query),
        {error, cancelled}
    end, 1000),
    {ok, Original} = role_mgr:load(101),
    {error, {mysql, 3819, _}} = db:transaction(fun(Query) ->
        Write(Query),
        Query(<<"UPDATE roles SET level = 0 WHERE role_id = ?">>, [101])
    end, 1000),
    {ok, Original} = role_mgr:load(101),
    {error, unavailable} = db:transaction(fun(Query) ->
        Write(Query),
        error(simulated_failure)
    end, 1000),
    {ok, Original} = role_mgr:load(101),
    {error, timeout} = db:transaction(fun(Query) ->
        Write(Query),
        receive after 2000 -> {ok, late} end
    end, 200),
    await(fun db:ready/0),
    {ok, Original} = role_mgr:load(101),
    io:format("Business rejection, SQL failure, exception and transaction timeout rollback passed~n").

recovery() ->
    Pool = whereis(db_pool),
    RoleManager = whereis(role_mgr),
    GatewayPort = ranch:get_port(gateway),
    {ok, 102, _, #{role_pid := Pid, binding_ref := Ref} = Online} =
        session:login(<<102:64>>, connected()),
    {ok, Original} = role:query(Online),
    %% 池重启不影响已经登录的角色和网关。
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
    {error, 'ROLE_UNAVAILABLE'} = role_mgr:load(102),
    {error, 'ROLE_UNAVAILABLE'} = role_mgr:ensure_role(104),
    {error, 'ROLE_UNAVAILABLE'} = role:update_progress(Online, 1, 9, 120),
    %% 另一条连接的登录请求经协议层返回 1002，在线连接继续从角色进程查询。
    Parent = self(),
    spawn_link(fun() ->
        State = connected(),
        Request = <<20:32/little, 1101:16/little, 42:64/little, 10, 8, 102:64>>,
        {<<15:32/little, 1002:16/little, 42:64/little, 8,205,8,16,15>>, State} =
            protocol:handle_binary(Request, State),
        Parent ! rejected
    end),
    receive rejected -> ok after 2000 -> error(no_login_error) end,
    {ok, Original} = role:query(Online),
    #{bindings := #{102 := #{role := Pid, ref := Ref}}} = sys:get_state(session_mgr),
    receive {session_replaced, Ref} -> error(unexpected_takeover) after 0 -> ok end,
    command("mysqld", "--daemonize"),
    await(fun db:ready/0),
    200 = status("/health/ready"),
    RoleManager = whereis(role_mgr),
    GatewayPort = ranch:get_port(gateway),
    {error, not_found} = role_mgr:load(104),
    {ok, Original} = role_mgr:load(102),
    {ok, _} = session:logout(Online),
    {ok, _, [[101]]} = db:query(<<"SELECT role_id FROM roles WHERE role_id = ?">>, [101]),
    {ok, 101, Token, Saved} = session:login(<<101:64>>, connected()),
    {ok, #{version := 1} = Initial} = role:query(Saved),
    command("mysql", "--execute=INSERT INTO card_game.schema_migrations (version) VALUES (2)"),
    {error, 'ROLE_UNAVAILABLE'} = role:update_progress(Saved, 1, 7, 42),
    {ok, Initial} = role:query(Saved),
    command("mysql", "--execute=DELETE FROM card_game.schema_migrations WHERE version = 2"),
    {ok, Initial} = role_mgr:load(101),
    Updated = Initial#{level := 7, exp := 42, version := 2},
    {ok, Updated} = role:update_progress(Saved, 1, 7, 42),
    {ok, Updated} = role:update_progress(Saved, 1, 7, 42),
    {error, version_conflict} = role:update_progress(Saved, 1, 8, 55),
    {ok, Updated} = role:query(Saved),
    {ok, Updated} = role_mgr:load(101),
    io:format("Progress commit, identical retry and version conflict passed~n"),
    io:format("Pool restart, database outage, login rejection and online query passed~n"),
    Token.

parallel_queries(OldToken) ->
    ok = application:set_env(card_game_server, mysql, options(3)),
    ok = application:start(card_game_server),
    try
        await(fun() -> length(maps:get(idle, sys:get_state(db_pool))) =:= 3 end),
        {error, 'INVALID_RESUME_TOKEN'} = session:resume(OldToken, connected()),
        {ok, 101, _, Saved} = session:login(<<101:64>>, connected()),
        {ok, #{level := 7, exp := 42, created_at := 123}} = role:query(Saved),
        {ok, _} = session:logout(Saved),
        blocked_insert(),
        concurrent_updates(),
        lost_commit_reply(),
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
        {ok, #{role_id := 102}} = role_mgr:load(102),
        Task ! release,
        receive {returned, ok} -> ok after 2000 -> error(not_returned) end,
        exit(First, kill),
        await(fun() ->
            #{idle := Idle} = sys:get_state(db_pool),
            length(Idle) =:= 3 andalso lists:member(Second, Idle) andalso
                not lists:member(First, Idle)
        end),
        true = db:ready(),
        io:format("Concurrent connections and single-connection recovery passed~n")
    after
        ok = application:stop(card_game_server)
    end.

%% 未提交的同号记录会阻塞另一个连接的 INSERT。其他角色和管理进程仍须可用。
blocked_insert() ->
    Parent = self(),
    spawn_link(fun() ->
        ok = db_pool:run(fun(Conn) ->
            ok = mysql:query(Conn, <<"START TRANSACTION">>),
            ok = mysql:query(Conn, <<"INSERT INTO roles (role_id, name, created_at, updated_at) "
                                     "VALUES (105, 'winner', 123, 124)">>),
            Parent ! {locked, self()},
            receive commit -> ok end,
            mysql:query(Conn, <<"COMMIT">>)
        end, 4000),
        Parent ! committed
    end),
    Holder = receive {locked, Pid} -> Pid after 1500 -> error(no_lock) end,
    spawn_link(fun() ->
        Parent ! {blocked, session:login(<<105:64>>, connected())}
    end),
    await(fun() -> map_size(maps:get(jobs, sys:get_state(db_pool))) =:= 2 end),
    true = role_mgr:ready(),
    {ok, #{role_id := 102}} = role_mgr:load(102),
    receive {blocked, {error, 'ROLE_UNAVAILABLE'}} -> ok after 2000 -> error(no_timeout) end,
    {error, not_found} = supervisor:get_childspec(role_sup, 105),
    Holder ! commit,
    receive committed -> ok after 1500 -> error(no_commit) end,
    {ok, 105, _, Auth} = session:login(<<105:64>>, connected()),
    {ok, #{name := <<"winner">>, created_at := 123}} = role:query(Auth),
    {ok, _} = session:logout(Auth),
    await(fun() -> length(maps:get(idle, sys:get_state(db_pool))) =:= 3 end),
    io:format("Blocked role insert, timeout isolation and retry passed~n").

concurrent_updates() ->
    ok = role_mgr:ensure_role(106),
    Parent = self(),
    Writers = [spawn_link(fun() ->
        receive go -> ok end,
        Result = role_db:update_progress(106, 1, 2, Exp, 1000),
        Parent ! {self(), Result}
    end) || Exp <- [11, 12]],
    [Pid ! go || Pid <- Writers],
    Results = [receive {Pid, R} -> R after 2000 -> error(writer_timeout) end || Pid <- Writers],
    {ok, #{version := 2, level := 2} = Record} = role_mgr:load(106),
    [{error, {version_conflict, Record}}, {ok, Record}] = lists:sort(Results),
    {ok, #{version := 3, level := 16#FFFFFFFF, exp := 16#FFFFFFFFFFFFFFFF}} =
        role_db:update_progress(106, 2, 16#FFFFFFFF, 16#FFFFFFFFFFFFFFFF, 1000),
    io:format("Concurrent version check and unsigned progress bounds passed~n").

%% 用行锁控制提交时机。只暂停池进程，连接和执行事务的任务仍可完成工作。
lost_commit_reply() ->
    {ok, 107, _, Auth} = session:login(<<107:64>>, connected()),
    {ok, #{version := 1} = Original} = role:query(Auth),
    Pool = whereis(db_pool),
    Parent = self(),
    spawn_link(fun() ->
        db_pool:run(fun(Conn) ->
            ok = mysql:query(Conn, <<"START TRANSACTION">>),
            {ok, _, [[107]]} = mysql:query(Conn, <<"SELECT role_id FROM roles WHERE role_id = 107 FOR UPDATE">>),
            Parent ! {locked, self()},
            receive release -> ok end,
            mysql:query(Conn, <<"ROLLBACK">>)
        end, 3000)
    end),
    Holder = receive {locked, Pid} -> Pid after 1000 -> error(no_lock) end,
    spawn_link(fun() ->
        await(fun() -> map_size(maps:get(jobs, sys:get_state(Pool))) =:= 2 end),
        ok = sys:suspend(Pool),
        Holder ! release,
        await(fun() ->
            {messages, Messages} = process_info(Pool, messages),
            lists:any(fun
                ({done, _, {ok, #{role_id := 107, version := 2}}}) -> true;
                (_) -> false
            end, Messages)
        end),
        exit(Pool, kill)
    end),
    {error, commit_unknown} = role:update_progress(Auth, 1, 4, 88),
    #{data := Original, refresh := true} = sys:get_state(maps:get(role_pid, Auth)),
    await(fun() ->
        New = whereis(db_pool),
        is_pid(New) andalso New =/= Pool andalso length(maps:get(idle, sys:get_state(New))) =:= 3
    end),
    Saved = Original#{level := 4, exp := 88, version := 2},
    command("mysql", "--execute=INSERT INTO card_game.schema_migrations (version) VALUES (2)"),
    {error, 'ROLE_UNAVAILABLE'} = role:query(Auth),
    command("mysql", "--execute=DELETE FROM card_game.schema_migrations WHERE version = 2"),
    {ok, Saved} = role:query(Auth),
    {ok, Saved} = role:update_progress(Auth, 1, 4, 88),
    {ok, Saved} = role_mgr:load(107),
    {ok, _} = session:logout(Auth),
    io:format("Lost commit acknowledgement, readback and idempotent retry passed~n").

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

%% 在第二个虚拟机中启动真实 WSS。20 个连接同时首登，池容量足以让它们竞争主键。
wss() ->
    CertDir = filename:join(os:getenv("TEST_MYSQL_DIR"), "certs"),
    {ok, [[{card_game_server, Tls}]]} = file:consult(filename:join(CertDir, "sys.config")),
    Verify = fun
        (<<"alpha">>) -> {ok, 101};
        (<<"gamma">>) -> {ok, 103};
        (_) -> {error, invalid_ticket}
    end,
    Settings = [{mysql, options(20)}, {ticket_verifier, Verify},
                {listen_port, 0} | proplists:delete(listen_port, Tls)],
    ok = application:load(card_game_server),
    ok = application:set_env([{card_game_server, Settings}]),
    {ok, _} = application:ensure_all_started(card_game_server),
    try
        await(fun() -> length(maps:get(idle, sys:get_state(db_pool))) =:= 20 end),
        {error, not_found} = role_mgr:load(103),
        {ok, _, [[Updated]]} = db:query(<<"SELECT updated_at FROM roles WHERE role_id = ?">>, [101]),
        true = Updated > 124,
        Url = "wss://127.0.0.1:" ++ integer_to_list(ranch:get_port(gateway)) ++ "/ws",
        Env = [{"NODE_EXTRA_CA_CERTS", filename:join(CertDir, "ca.crt")},
               {"CARD_GAME_DB_PASSWORD", false}],
        Port = open_port({spawn_executable, os:find_executable("node")},
            [exit_status, {args, ["scripts/session_smoke.mjs", Url, "mysql"]}, {env, Env}]),
        receive
            {Port, {exit_status, 0}} -> ok;
            {Port, {exit_status, Code}} -> error({client_failed, Code})
        after 30000 -> error(client_timeout)
        end,
        await(fun() -> supervisor:which_children(role_sup) =:= [] end),
        {ok, _, [[1]]} = db:query(<<"SELECT COUNT(*) FROM roles WHERE role_id = ?">>, [103]),
        {ok, #{name := <<"Player103">>, level := 1, exp := 0}} = role_mgr:load(103),
        {ok, _, [[<<"existing">>, 7, 42, 123, Updated, 2]]} =
            db:query(<<"SELECT name, level, exp, created_at, updated_at, version "
                       "FROM roles WHERE role_id = ?">>, [101]),
        io:format("WSS MySQL restart, repeat login and 20 concurrent first logins passed~n")
    after
        ok = application:stop(card_game_server)
    end.
