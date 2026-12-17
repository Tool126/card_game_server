%% 在独立的本机 WSS 监听器上运行真实客户端。验证器只随测试编译。
-module(session_SUITE).

-export([all/0, clients/1, readiness/1, repeated_restart/1]).

all() -> [clients, readiness, repeated_restart].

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
        (<<"slow">>) -> timer:sleep(4000), {ok, 101};
        (_) -> {error, invalid_ticket}
    end,
    Settings = [{ticket_verifier, Verify}, {listen_port, 0} | proplists:delete(listen_port, Options)],
    ok = application:load(card_game_server),
    try
        ok = application:set_env([{card_game_server, Settings}]),
        {ok, Started} = application:ensure_all_started(card_game_server),
        try
            Url = "wss://127.0.0.1:" ++ integer_to_list(ranch:get_port(gateway)) ++ "/ws",
            run(os:find_executable("node"), [filename:join(Scripts, "session_smoke.mjs"), Url],
                [{"NODE_EXTRA_CA_CERTS", filename:join(CertDir, "ca.crt")}]),
            #{accounts := Accounts, monitors := Monitors} = sys:get_state(session_mgr),
            0 = map_size(Accounts),
            0 = map_size(Monitors),
            ok
        after
            lists:foreach(fun application:stop/1, lists:reverse(Started))
        end
    after
        application:unload(card_game_server)
    end.

run(Program, Args, Env) ->
    Port = open_port({spawn_executable, Program},
        [{args, Args}, {env, Env}, exit_status, stderr_to_stdout, binary]),
    collect(Port).

collect(Port) ->
    receive
        {Port, {data, Data}} -> ct:log("~ts", [Data]), collect(Port);
        {Port, {exit_status, 0}} -> ok;
        {Port, {exit_status, Code}} -> ct:fail({exit_status, Code})
    after 30000 ->
        port_close(Port),
        ct:fail(timeout)
    end.

%% 使用真实监听器，避免只检查进程存在就把阻塞的服务判为就绪。
readiness(_Config) ->
    with_gateway(fun() ->
        ok = sys:suspend(session_mgr),
        try
            200 = status("/health/live"),
            503 = status("/health/ready")
        after
            sys:resume(session_mgr)
        end,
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
