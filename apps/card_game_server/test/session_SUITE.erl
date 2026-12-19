%% 在独立的本机 WSS 监听器上运行真实客户端。验证器只随测试编译。
-module(session_SUITE).

-export([all/0, clients/1, idle_resume/1, load/1, readiness/1, repeated_restart/1, role_restart/1,
         role_binding/1, role_sup_restart/1, node_restart/1, shutdown/1]).

all() -> [clients, idle_resume, load, readiness, repeated_restart, role_restart, role_sup_restart,
          role_binding, node_restart, shutdown].

clients(Config) ->
    Verify = fun
        (<<"alpha">>) -> {ok, 101};
        (<<"beta">>) -> {ok, 102};
        (<<"gamma">>) -> {ok, 103};
        (<<"slow">>) -> timer:sleep(4000), {ok, 101};
        (_) -> {error, invalid_ticket}
    end,
    %% 覆盖真实会话时钟，给前面的慢验证用例留出时间。
    with_wss(Config, Verify, [{session_lifetime_ms, 5000}], fun(Scripts, Url, Env) ->
        run(os:find_executable("node"), [filename:join(Scripts, "session_smoke.mjs"), Url], Env),
        #{bindings := Bindings, monitors := Monitors, tokens := Tokens} = sys:get_state(session_mgr),
        0 = map_size(Tokens),
        0 = map_size(Bindings),
        0 = map_size(Monitors),
        {ok, #{role_id := 101, name := <<"Player101">>}} = role_mgr:load(101),
        {ok, #{role_id := 102, name := <<"Player102">>}} = role_mgr:load(102),
        {ok, #{role_id := 103, name := <<"Player103">>}} = role_mgr:load(103),
        3 = map_size(sys:get_state(role_mgr)),
        await_no_roles(erlang:monotonic_time(millisecond) + 2000)
    end).

%% 服务端因空闲关闭时允许恢复。客户端主动关闭时即使关闭码相同也应撤权。
idle_resume(Config) ->
    Verify = fun(<<"alpha">>) -> {ok, 101} end,
    with_wss(Config, Verify, [{websocket_idle_timeout, 1000}], fun(Scripts, Url, Env) ->
        run(os:find_executable("node"), [filename:join(Scripts, "session_smoke.mjs"), Url, "idle"], Env),
        checkpoint(<<"empty">>, 1, #{})
    end).

%% 默认跑 100 条真实 WSS 连接。较大规模的本机验收单独启用。
load(Config) ->
    Verify = fun
        (<<Id:16>>) when Id > 0, Id =< 1000 -> {ok, Id};
        (_) -> {error, invalid_ticket}
    end,
    Counts = case os:getenv("SESSION_LOAD_FULL") of
        "1" -> [100, 500, 1000];
        _ -> [100]
    end,
    with_wss(Config, Verify, [{session_lifetime_ms, 120000}], fun(Scripts, Url, Env) ->
        lists:foreach(fun(N) ->
            Args = [filename:join(Scripts, "session_load.mjs"), Url, integer_to_list(N)],
            Port = start_port(os:find_executable("node"), Args, Env),
            try
                load_steps(Port, N, [<<"active">>, <<"detached">>, <<"restored">>, <<"empty">>], #{})
            after
                close_port(Port)
            end
        end, Counts)
    end).

load_steps(Port, N, Steps, Previous) ->
    receive
        {Port, {data, {eol, <<"CHECK ", Phase/binary>>}}} ->
            [Phase | Rest] = Steps,
            State = checkpoint(Phase, N, Previous),
            true = port_command(Port, <<"ok\n">>),
            load_steps(Port, N, Rest, State);
        {Port, {data, {_, Data}}} ->
            ct:log("~ts", [Data]),
            load_steps(Port, N, Steps, Previous);
        {Port, {exit_status, 0}} when Steps =:= [] -> ok;
        {Port, {exit_status, Code}} -> ct:fail({load_exit, Code, Steps})
    after 60000 -> ct:fail({load_timeout, Steps})
    end.

checkpoint(Phase, N, Previous) ->
    Count = case Phase of <<"empty">> -> 0; _ -> N end,
    Detached = case Phase of <<"detached">> -> N; _ -> 0 end,
    Expected = case Detached of 0 -> active; _ -> detached end,
    await_sessions(Count, Detached, erlang:monotonic_time(millisecond) + 10000),
    #{bindings := B, monitors := M, tokens := T} = sys:get_state(session_mgr),
    Count = map_size(T),
    MonitorCount = 2 * Count - Detached,
    MonitorCount = map_size(M),
    {monitors, Monitors} = process_info(whereis(session_mgr), monitors),
    MonitorCount = length(Monitors),
    Children = supervisor:which_children(role_sup),
    Count = length(Children),
    N = map_size(sys:get_state(role_mgr)),
    lists:foreach(fun({Id, Pid, worker, [role]}) ->
        #{Id := #{role := Pid, phase := Expected, timer := Timer, hash := Hash}} = B,
        Id = maps:get(Hash, T),
        true = is_integer(erlang:read_timer(Timer))
    end, Children),
    maps:foreach(fun(Id, #{role := Role, timer := Timer, ref := Ref, hash := Hash}) ->
        false = erlang:read_timer(Timer),
        case Phase of
            <<"empty">> -> false = is_process_alive(Role);
            <<"detached">> -> #{Id := #{role := Role, ref := Ref, hash := Hash}} = B;
            <<"restored">> ->
                #{Id := #{role := Role, ref := NewRef, hash := NewHash}} = B,
                true = Ref =/= NewRef andalso Hash =/= NewHash
        end
    end, Previous),
    ct:log("~s active=~p detached=~p roles=~p monitors=~p memory_bytes=~p",
        [Phase, Count - Detached, Detached, Count, MonitorCount, erlang:memory(total)]),
    B.

await_sessions(Count, Detached, Deadline) ->
    #{bindings := B} = sys:get_state(session_mgr),
    Waiting = length([ok || #{phase := detached} <- maps:values(B)]),
    Roles = proplists:get_value(active, supervisor:count_children(role_sup)),
    case {map_size(B), Waiting, Roles} of
        {Count, Detached, Count} -> ok;
        Actual ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> timer:sleep(10), await_sessions(Count, Detached, Deadline);
                false -> ct:fail({session_counts, Actual})
            end
    end.

with_wss(Config, Verify, Overrides, Test) ->
    %% Common Test 运行时工作目录是日志目录，按测试源码位置寻找项目脚本。
    Source = proplists:get_value(source, ?MODULE:module_info(compile)),
    Scripts = filename:join([filename:dirname(Source), "../../../scripts"]),
    %% ssl 按文件路径缓存 PEM。同一虚拟机中的下一组证书必须使用新路径。
    Name = "certs-" ++ integer_to_list(erlang:unique_integer([positive])),
    CertDir = filename:join(proplists:get_value(priv_dir, Config), Name),
    try
        run(filename:join(Scripts, "generate_dev_certs.sh"), [CertDir], []),
        {ok, [[{card_game_server, Options}]]} = file:consult(filename:join(CertDir, "sys.config")),
        Settings = [{ticket_verifier, Verify} | Overrides ++ Options],
        with_gateway(Settings, fun() ->
            Url = "wss://127.0.0.1:" ++ integer_to_list(ranch:get_port(gateway)) ++ "/ws",
            Test(Scripts, Url, [{"NODE_EXTRA_CA_CERTS", filename:join(CertDir, "ca.crt")}])
        end)
    after
        case file:del_dir_r(CertDir) of
            ok -> ok;
            {error, enoent} -> ok
        end
    end.

run(Program, Args, Env) ->
    Port = start_port(Program, Args, Env),
    try collect(Port)
    after close_port(Port)
    end.

start_port(Program, Args, Env) ->
    open_port({spawn_executable, Program},
        [{args, Args}, {env, Env}, exit_status, stderr_to_stdout, binary, {line, 4096}]).

close_port(Port) ->
    %% 外部进程可能已在等待下一条消息时退出。
    try port_close(Port)
    catch error:badarg -> ok
    end.

collect(Port) ->
    receive
        %% 两个客户端都已收到登录响应并开始监听推送，才结束其中一个角色。
        {Port, {data, {eol, <<"READY_FOR_ROLE_DOWN">>}}} ->
            {101, Pid, worker, [role]} = lists:keyfind(101, 1, supervisor:which_children(role_sup)),
            exit(Pid, kill),
            collect(Port);
        {Port, {data, {_, Data}}} -> ct:log("~ts", [Data]), collect(Port);
        {Port, {exit_status, 0}} -> ok;
        {Port, {exit_status, Code}} -> ct:fail({exit_status, Code})
    after 30000 ->
        ct:fail(timeout)
    end.

%% 使用真实监听器，避免只检查进程存在就把阻塞的服务判为就绪。
readiness(_Config) ->
    with_gateway(fun() ->
        lists:foreach(fun(Service) ->
            ok = sys:suspend(Service),
            try
                200 = status("/health/live"),
                503 = status("/health/ready")
            after
                sys:resume(Service)
            end,
            200 = status("/health/ready")
        end, [session_mgr, role_mgr, role_sup])
    end).

%% rest_for_one 只重启故障进程及其后的依赖，单个会话管理器重启保留角色数据。
role_restart(_Config) ->
    with_gateway(fun() ->
        Sup = whereis(card_game_server_sup),
        ok = role_mgr:ensure_role(101),
        {ok, Role} = role_sup:start_role(101),
        {ok, Ref, Token} = session_mgr:bind(101, Role),
        Auth = #{phase => authenticated, role_id => 101, role_pid => Role, binding_ref => Ref},
        {ok, #{role_id := 101}} = role:query(Auth),
        Manager = whereis(role_mgr),
        Session = whereis(session_mgr),
        RoleSup = whereis(role_sup),
        Gateway = gateway_pid(Sup),
        %% 在监督树还来不及重启网关时，旧连接也不能继续使用缓存的身份。
        Monitor = monitor(process, Session),
        ok = sys:suspend(Sup),
        try
            exit(Session, kill),
            receive {'DOWN', Monitor, process, Session, killed} -> ok after 2000 -> ct:fail(manager_alive) end,
            {error, 'INVALID_STATE'} = role:query(Auth)
        after
            sys:resume(Sup)
        end,
        await_restart(Sup, session_mgr, Session, Gateway, erlang:monotonic_time(millisecond) + 3000),
        false = is_process_alive(Role),
        false = is_process_alive(RoleSup),
        200 = status("/health/ready"),
        {error, 'INVALID_RESUME_TOKEN'} = session:resume(Token, session:connected(#{transport => wss})),
        Manager = whereis(role_mgr),
        {ok, NewRole} = role_sup:start_role(101),
        NewSession = whereis(session_mgr),
        NewGateway = gateway_pid(Sup),
        exit(Manager, kill),
        await_restart(Sup, session_mgr, NewSession, NewGateway, erlang:monotonic_time(millisecond) + 3000),
        false = is_process_alive(NewRole),
        {error, not_found} = role_mgr:load(101),
        200 = status("/health/ready"),
        ok
    end).

%% role_sup 崩溃时前面的管理器保持原 PID。检查在线和待恢复两类绑定。
role_sup_restart(_Config) ->
    with_gateway(fun() ->
        Sup = whereis(card_game_server_sup),
        Gateway = gateway_pid(Sup),
        Roles = whereis(role_mgr),
        Sessions = whereis(session_mgr),
        Old = whereis(role_sup),
        {ok, Ref, OnlineToken} = bind_role(101),
        Parent = self(),
        spawn_link(fun() -> Parent ! {bound, bind_role(102)} end),
        Token = receive {bound, {ok, _, T}} -> T after 2000 -> ct:fail(no_login) end,
        await_sessions(2, 1, erlang:monotonic_time(millisecond) + 2000),
        #{bindings := B} = sys:get_state(Sessions),
        Records = sys:get_state(Roles),
        exit(Old, kill),
        await_restart(Sup, role_sup, Old, Gateway, erlang:monotonic_time(millisecond) + 3000),
        Roles = whereis(role_mgr),
        Sessions = whereis(session_mgr),
        receive {role_down, Ref} -> ok after 1500 -> ct:fail(no_role_down) end,
        checkpoint(<<"empty">>, 2, B),
        Records = sys:get_state(Roles),
        {error, 'INVALID_RESUME_TOKEN'} = session_mgr:resume(OnlineToken),
        {error, 'INVALID_RESUME_TOKEN'} = session_mgr:resume(Token),
        200 = status("/health/ready"),
        {ok, NewRef, _} = bind_role(101),
        ok = session_mgr:logout(NewRef)
    end).

bind_role(Id) ->
    ok = role_mgr:ensure_role(Id),
    {ok, Pid} = role_sup:start_for_login(Id),
    session_mgr:bind(Id, Pid).

%% 停服时保留活动会话和待恢复会话，检查监督树退出、定时器撤销与端口释放。
shutdown(_Config) ->
    {Port, Pids, Timers} = with_gateway(fun() ->
        {ok, _, _} = bind_role(101),
        Parent = self(),
        spawn_link(fun() -> {ok, _, _} = bind_role(102), Parent ! bound end),
        receive bound -> ok after 2000 -> ct:fail(no_login) end,
        await_sessions(2, 1, erlang:monotonic_time(millisecond) + 2000),
        #{bindings := B} = sys:get_state(session_mgr),
        Services = [whereis(Name) || Name <- [role_mgr, session_mgr, role_sup, card_game_server_sup]],
        {ranch:get_port(gateway), Services ++ [maps:get(role, V) || V <- maps:values(B)],
            [maps:get(timer, V) || V <- maps:values(B)]}
    end),
    lists:foreach(fun(Pid) -> false = is_process_alive(Pid) end, Pids),
    lists:foreach(fun(Timer) -> false = erlang:read_timer(Timer) end, Timers),
    {ok, Listener} = gen_tcp:listen(Port, [{ip, {127,0,0,1}}, {reuseaddr, true}]),
    ok = gen_tcp:close(Listener).

repeated_restart(_Config) ->
    with_gateway(fun() ->
        Sup = whereis(card_game_server_sup),
        lists:foreach(fun(_) ->
            {session_mgr, Old, _, _} = lists:keyfind(session_mgr, 1, supervisor:which_children(Sup)),
            OldGateway = gateway_pid(Sup),
            Monitor = monitor(process, Old),
            exit(Old, kill),
            receive {'DOWN', Monitor, process, Old, killed} -> ok after 2000 -> ct:fail(manager_alive) end,
            %% 获取子进程列表与监督进程的重启处理同步。
            await_restart(Sup, session_mgr, Old, OldGateway, erlang:monotonic_time(millisecond) + 3000),
            200 = status("/health/ready")
        end, [first, second])
    end).

gateway_pid(Sup) ->
    {_, Pid, _, _} = lists:keyfind({ranch_embedded_sup, gateway}, 1, supervisor:which_children(Sup)),
    Pid.

await_restart(Sup, Service, Old, OldGateway, Deadline) ->
    Gateway = gateway_pid(Sup),
    Manager = whereis(Service),
    case is_pid(Manager) andalso Manager =/= Old andalso is_pid(Gateway) andalso Gateway =/= OldGateway of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> erlang:yield(), await_restart(Sup, Service, Old, OldGateway, Deadline);
                false -> ct:fail(restart_timeout)
            end
    end.

with_gateway(Test) ->
    with_gateway([], Test).

with_gateway(Options, Test) ->
    ok = application:load(card_game_server),
    try
        Settings = [{listen_port, 0} | proplists:delete(listen_port, Options)],
        ok = application:set_env([{card_game_server, Settings}]),
        {ok, Started} = application:ensure_all_started(card_game_server),
        try Test()
        after lists:foreach(fun application:stop/1, lists:reverse(Started))
        end
    after
        application:unload(card_game_server)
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

%% 在应用监督树下直接检查 PID 和监控。真实 WSS 报文由 clients/1 另外验证。
role_binding(_Config) ->
    with_gateway(fun() ->
        Verify = fun(<<Id>>) -> {ok, Id} end,
        ok = application:set_env(card_game_server, ticket_verifier, Verify),
        State = session:connected(#{transport => wss}),
        {ok, 101, _, #{role_pid := Pid, binding_ref := OldRef} = Old} = session:login(<<101>>, State),
        {ok, 102, _, #{role_pid := Other, binding_ref := OtherRef} = Independent} = session:login(<<102>>, State),
        Parent = self(),
        {Conn, ConnMon} = spawn_monitor(fun() ->
            {ok, 101, Token, #{role_pid := Current} = Auth} = session:login(<<101>>, State),
            Parent ! {bound, self(), Current, Token},
            receive query -> Parent ! {reply, self(), role:query(Auth)} end,
            receive stop -> ok end
        end),
        try
            Resume = receive {bound, Conn, Pid, T} -> T after 2000 -> ct:fail(takeover) end,
            receive {session_replaced, OldRef} -> ok after 1000 -> ct:fail(no_push) end,
            ok = session:disconnect(Old),
            #{bindings := Bindings, monitors := Monitors} = sys:get_state(session_mgr),
            2 = map_size(Bindings),
            4 = map_size(Monitors),
            2 = length(supervisor:which_children(role_sup)),
            Conn ! query,
            receive {reply, Conn, {ok, #{role_id := 101}}} -> ok after 1500 -> ct:fail(query) end,
            RoleMon = monitor(process, Pid),
            exit(Conn, kill),
            receive {'DOWN', ConnMon, process, Conn, killed} -> ok after 1000 -> ct:fail(conn_alive) end,
            {ok, 101, Rotated, #{role_pid := Pid} = Restored} =
                await_resume(Resume, State, erlang:monotonic_time(millisecond) + 1500),
            true = Rotated =/= Resume,
            {ok, #{role_id := 101}} = role:query(Restored),
            {error, 'INVALID_RESUME_TOKEN'} = session:resume(Resume, State),
            {ok, _} = session:logout(Restored),
            {error, 'INVALID_RESUME_TOKEN'} = session:resume(Rotated, State),
            receive {'DOWN', RoleMon, process, Pid, normal} -> ok after 1500 -> ct:fail(role_alive) end,
            {ok, #{role_id := 101}} = role_mgr:load(101),
            {ok, #{role_id := 102}} = role:query(Independent),
            exit(Other, kill),
            receive {role_down, OtherRef} -> ok after 1000 -> ct:fail(no_role_down) end,
            #{bindings := Empty, monitors := NoMonitors} = sys:get_state(session_mgr),
            0 = map_size(Empty),
            0 = map_size(NoMonitors),
            await_no_roles(erlang:monotonic_time(millisecond) + 2000)
        after
            exit(Conn, kill)
        end
    end).

await_no_roles(Deadline) ->
    case supervisor:which_children(role_sup) of
        [] -> ok;
        Children ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> erlang:yield(), await_no_roles(Deadline);
                false -> ct:fail({roles_alive, Children})
            end
    end.

%% 两个先后启动的独立虚拟机只通过标准输入输出与测试进程通信。
node_restart(_Config) ->
    Token = with_node(fun(Peer) ->
        ok = peer:call(Peer, role_mgr, ensure_role, [101]),
        {ok, Role} = peer:call(Peer, role_sup, start_role, [101]),
        {ok, _, T} = peer:call(Peer, session_mgr, bind, [101, Role]),
        T
    end),
    with_node(fun(Peer) ->
        {error, 'INVALID_RESUME_TOKEN'} = peer:call(Peer, session_mgr, resume, [Token]),
        {error, not_found} = peer:call(Peer, role_mgr, load, [101]),
        [] = peer:call(Peer, supervisor, which_children, [role_sup]),
        ok
    end).

with_node(Test) ->
    Paths = [filename:dirname(code:which(Mod)) || Mod <- [session_mgr, ranch, cow_http, cowboy, mysql]],
    {ok, Peer, _} = peer:start_link(#{connection => standard_io, args => ["+S", "2", "-pa" | Paths]}),
    try
        ok = peer:call(Peer, application, load, [card_game_server]),
        ok = peer:call(Peer, application, set_env, [card_game_server, listen_port, 0]),
        {ok, _} = peer:call(Peer, application, ensure_all_started, [card_game_server]),
        Test(Peer)
    after
        peer:stop(Peer)
    end.

await_resume(Token, State, Deadline) ->
    case session:resume(Token, State) of
        {error, 'SESSION_ACTIVE'} ->
            true = erlang:monotonic_time(millisecond) < Deadline,
            erlang:yield(),
            await_resume(Token, State, Deadline);
        Result -> Result
    end.
