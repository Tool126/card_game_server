%% 在独立的本机 WSS 监听器上运行真实客户端。验证器只随测试编译。
-module(session_SUITE).

-export([all/0, clients/1, readiness/1, repeated_restart/1, role_restart/1, role_binding/1, node_restart/1]).

all() -> [clients, readiness, repeated_restart, role_restart, role_binding, node_restart].

clients(Config) ->
    %% Common Test 运行时工作目录是日志目录，按测试源码位置寻找项目脚本。
    Source = proplists:get_value(source, ?MODULE:module_info(compile)),
    Scripts = filename:join([filename:dirname(Source), "../../../scripts"]),
    CertDir = filename:join(proplists:get_value(priv_dir, Config), "certs"),
    try
        run(filename:join(Scripts, "generate_dev_certs.sh"), [CertDir], []),
        {ok, [[{card_game_server, Options}]]} = file:consult(filename:join(CertDir, "sys.config")),
        run_clients(Scripts, CertDir, Options)
    after
        ok = file:del_dir_r(CertDir)
    end.

run_clients(Scripts, CertDir, Options) ->
    Verify = fun
        (<<"alpha">>) -> {ok, 101};
        (<<"beta">>) -> {ok, 102};
        (<<"gamma">>) -> {ok, 103};
        (<<"slow">>) -> timer:sleep(4000), {ok, 101};
        (_) -> {error, invalid_ticket}
    end,
    %% 覆盖真实会话时钟，给前面的慢验证用例留出时间。
    Settings = [{ticket_verifier, Verify}, {listen_port, 0}, {session_lifetime_ms, 5000}
                | proplists:delete(listen_port, Options)],
    ok = application:load(card_game_server),
    try
        ok = application:set_env([{card_game_server, Settings}]),
        {ok, Started} = application:ensure_all_started(card_game_server),
        try
            Url = "wss://127.0.0.1:" ++ integer_to_list(ranch:get_port(gateway)) ++ "/ws",
            run(os:find_executable("node"), [filename:join(Scripts, "session_smoke.mjs"), Url],
                [{"NODE_EXTRA_CA_CERTS", filename:join(CertDir, "ca.crt")}]),
            #{bindings := Bindings, monitors := Monitors, tokens := Tokens} = sys:get_state(session_mgr),
            0 = map_size(Tokens),
            0 = map_size(Bindings),
            0 = map_size(Monitors),
            {ok, #{role_id := 101, name := <<"Player101">>}} = role_mgr:load(101),
            {ok, #{role_id := 102, name := <<"Player102">>}} = role_mgr:load(102),
            {ok, #{role_id := 103, name := <<"Player103">>}} = role_mgr:load(103),
            3 = map_size(sys:get_state(role_mgr)),
            await_no_roles(erlang:monotonic_time(millisecond) + 2000)
        after
            lists:foreach(fun application:stop/1, lists:reverse(Started))
        end
    after
        application:unload(card_game_server)
    end.

run(Program, Args, Env) ->
    Port = open_port({spawn_executable, Program},
        [{args, Args}, {env, Env}, exit_status, stderr_to_stdout, binary, {line, 4096}]),
    collect(Port).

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
        port_close(Port),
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
        {ok, _, Token} = session_mgr:bind(101, Role),
        Manager = whereis(role_mgr),
        Session = whereis(session_mgr),
        RoleSup = whereis(role_sup),
        Gateway = gateway_pid(Sup),
        exit(Session, kill),
        await_restart(Sup, Session, Gateway, erlang:monotonic_time(millisecond) + 3000),
        false = is_process_alive(Role),
        false = is_process_alive(RoleSup),
        {error, 'INVALID_RESUME_TOKEN'} = session:resume(Token, session:connected(#{transport => wss})),
        Manager = whereis(role_mgr),
        {ok, NewRole} = role_sup:start_role(101),
        NewSession = whereis(session_mgr),
        NewGateway = gateway_pid(Sup),
        exit(Manager, kill),
        await_restart(Sup, NewSession, NewGateway, erlang:monotonic_time(millisecond) + 3000),
        false = is_process_alive(NewRole),
        {error, not_found} = role_mgr:load(101),
        200 = status("/health/ready"),
        ok
    end).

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
            await_restart(Sup, Old, OldGateway, erlang:monotonic_time(millisecond) + 3000),
            200 = status("/health/ready")
        end, [first, second])
    end).

gateway_pid(Sup) ->
    {_, Pid, _, _} = lists:keyfind({ranch_embedded_sup, gateway}, 1, supervisor:which_children(Sup)),
    Pid.

await_restart(Sup, Old, OldGateway, Deadline) ->
    Gateway = gateway_pid(Sup),
    Manager = whereis(session_mgr),
    case is_pid(Manager) andalso Manager =/= Old andalso is_pid(Gateway) andalso Gateway =/= OldGateway of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> erlang:yield(), await_restart(Sup, Old, OldGateway, Deadline);
                false -> ct:fail(restart_timeout)
            end
    end.

with_gateway(Test) ->
    ok = application:load(card_game_server),
    try
        ok = application:set_env(card_game_server, listen_port, 0),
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
    Paths = [filename:dirname(code:which(Mod)) || Mod <- [session_mgr, ranch, cow_http, cowboy]],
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
