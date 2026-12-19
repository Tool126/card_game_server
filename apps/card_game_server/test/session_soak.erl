%% 独立虚拟机内的长时间回归。连接进程走真实会话业务入口，不包含网络耗时。
-module(session_soak).
-export([run/0]).

-define(ROUNDS, 1000).
-define(INTERVAL_MS, 600).

run() ->
    ok = application:load(card_game_server),
    ok = application:set_env(card_game_server, listen_port, 0),
    ok = application:set_env(card_game_server, ticket_verifier, fun(<<1>>) -> {ok, 101} end),
    {ok, _} = application:ensure_all_started(card_game_server),
    try
        cycle(),
        snapshot(0),
        Start = erlang:monotonic_time(millisecond),
        Samples = [begin
            At = Start + Round * ?INTERVAL_MS,
            timer:sleep(max(0, At - erlang:monotonic_time(millisecond))),
            Sample = cycle(),
            case Round rem 100 of 0 -> snapshot(Round); _ -> ok end,
            Sample
        end || Round <- lists:seq(1, ?ROUNDS)],
        {Login, Query, Resume} = lists:unzip3(Samples),
        io:format("elapsed_ms=~p~n", [erlang:monotonic_time(millisecond) - Start]),
        lists:foreach(fun stats/1, [{login, Login}, {query, Query}, {resume, Resume}])
    after
        application:stop(card_game_server)
    end.

stats({Name, Values}) ->
    P95 = lists:nth(ceil(length(Values) * 0.95), lists:sort(Values)),
    io:format("~p count=~p mean_us=~.2f p95_us=~p max_us=~p~n",
        [Name, length(Values), lists:sum(Values) / length(Values), P95, lists:max(Values)]).

cycle() ->
    Parent = self(),
    {Conn, Monitor} = spawn_monitor(fun() ->
        State = session:connected(#{transport => wss}),
        {Time, {ok, 101, Token, Auth}} = timer:tc(session, login, [<<1>>, State]),
        #{role_pid := Pid, binding_ref := Ref} = Auth,
        Parent ! {online, self(), Time, Token, Pid, Ref},
        receive drop -> ok after 3000 -> error(drop_timeout) end
    end),
    {Login, Credential, Role, Binding} = receive
        {online, Conn, Us, T, P, R} -> {Us, T, P, R}
    after 3000 -> error(login_timeout)
    end,
    RoleMon = monitor(process, Role),
    ActiveTimer = check_binding(active, Binding, Role, 2),
    Conn ! drop,
    receive {'DOWN', Monitor, process, Conn, normal} -> ok after 3000 -> error(conn_alive) end,
    await_detach(erlang:monotonic_time(millisecond) + 2000),
    DetachedTimer = check_binding(detached, Binding, Role, 1),
    false = erlang:read_timer(ActiveTimer),
    Fresh = session:connected(#{transport => wss}),
    {Resume, {ok, 101, Next, #{role_pid := Role, binding_ref := NewRef} = Restored}} =
        timer:tc(session, resume, [Credential, Fresh]),
    true = Next =/= Credential andalso NewRef =/= Binding,
    false = erlang:read_timer(DetachedTimer),
    NewTimer = check_binding(active, NewRef, Role, 2),
    {Query, {ok, #{role_id := 101}}} = timer:tc(role, query, [Restored]),
    {ok, _} = session:logout(Restored),
    receive {'DOWN', RoleMon, process, Role, normal} -> ok after 3000 -> error(role_alive) end,
    false = erlang:read_timer(NewTimer),
    #{bindings := B, tokens := H, monitors := M} = sys:get_state(session_mgr),
    0 = map_size(B) + map_size(H) + map_size(M),
    {monitors, []} = process_info(whereis(session_mgr), monitors),
    {Login, Query, Resume}.

check_binding(Phase, Ref, Role, MonitorCount) ->
    #{bindings := B, tokens := H, monitors := M} = sys:get_state(session_mgr),
    1 = map_size(B),
    1 = map_size(H),
    MonitorCount = map_size(M),
    #{101 := #{phase := Phase, ref := Ref, role := Role, timer := Timer}} = B,
    true = is_integer(erlang:read_timer(Timer)),
    Timer.

await_detach(Deadline) ->
    case sys:get_state(session_mgr) of
        #{bindings := #{101 := #{phase := detached}}} -> ok;
        _ ->
            true = erlang:monotonic_time(millisecond) < Deadline,
            erlang:yield(),
            await_detach(Deadline)
    end.

snapshot(Round) ->
    1 = map_size(sys:get_state(role_mgr)),
    [] = supervisor:which_children(role_sup),
    io:format("round=~p processes=~p memory_bytes=~p~n",
        [Round, erlang:system_info(process_count), erlang:memory(total)]).
