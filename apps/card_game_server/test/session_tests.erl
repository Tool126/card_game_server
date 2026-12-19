-module(session_tests).

-include_lib("eunit/include/eunit.hrl").

%% 直接用固定字节验证 v2 包头、字段编号和错误优先级。
session_wire_test() ->
    Wss = connected(wss),
    Ws = connected(ws),
    ?assertMatch(#{phase := connected, transport := wss, connected_at := _}, Wss),
    ?assertMatch({_, Wss}, send(1001, <<>>, Wss)),
    ?assertEqual({packet(1002, <<8, 177, 9, 16, 6>>), Wss}, send(1201, <<>>, Wss)),
    ?assertEqual({packet(1002, <<8, 206, 8, 16, 7>>), Wss}, send(1102, <<>>, Wss)),
    ?assertEqual({packet(1002, <<8, 208, 8, 16, 5>>), Wss}, send(1104, <<8>>, Wss)),
    ?assertEqual({packet(1002, <<8, 209, 8, 16, 5>>), Wss}, send(1105, <<8>>, Wss)),
    ?assertEqual({packet(1002, <<8, 205, 8, 16, 2>>), Wss}, send(1101, <<10>>, Wss)),
    ?assertEqual({packet(1002, <<8, 205, 8, 16, 9>>), Ws}, send(1101, <<10, 1, 1>>, Ws)),
    ?assertEqual({packet(1002, <<8, 205, 8, 16, 10>>), Wss}, send(1101, <<10, 1, 1>>, Wss)),
    ?assertEqual({packet(1002, <<8, 205, 8, 16, 8>>), Wss}, send(1101, <<>>, Wss)),
    Limit = proto_11_pb:encode_msg(#{ticket => binary:copy(<<1>>, 512)}, 'Proto_1101.Request'),
    ?assertEqual({packet(1002, <<8, 205, 8, 16, 10>>), Wss}, send(1101, Limit, Wss)),
    Long = proto_11_pb:encode_msg(#{ticket => binary:copy(<<1>>, 513)}, 'Proto_1101.Request'),
    ?assertEqual({packet(1002, <<8, 205, 8, 16, 8>>), Wss}, send(1101, Long, Wss)).

connected(Mode) ->
    {[], State} = websocket_handler:websocket_init(#{transport => Mode}),
    State.

packet(Cmd, Body) ->
    <<(10 + byte_size(Body)):32/little, Cmd:16/little, 42:64/little, Body/binary>>.

send(Cmd, Body, State) ->
    protocol:handle_binary(packet(Cmd, Body), State).

role_id_response_test() ->
    ?assertEqual(#{role_id => 101, resume_token => <<>>}, proto_11_pb:decode_msg(<<16, 101>>, 'Proto_1101.Response')).

%% 新老玩家使用相同的登录请求。用非默认数据确认再次登录不会重置进度。
direct_login_test() ->
    {ok, Roles} = role_mgr:start_link(),
    {ok, Sup} = role_sup:start_link(),
    {ok, Sessions} = session_mgr:start_link(60000, 60000),
    State = connected(wss),
    Ticket = <<10, 1, 1>>,
    try
        with_verifier(fun
            (<<1>>) -> {ok, 101};
            (_) -> {error, invalid_ticket}
        end, fun() ->
            ?assertEqual({packet(1002, <<8, 205, 8, 16, 8>>), State}, send(1101, <<10, 1, 2>>, State)),
            ?assertEqual(#{}, sys:get_state(Roles)),
            {Success, First} = send(1101, Ticket, State),
            <<46:32/little, 1101:16/little, 42:64/little, 16, 101, 26, 32, Token:32/binary>> = Success,
            #{phase := authenticated, role_id := 101, role_pid := Pid} = First,
            ?assertEqual([{101, Pid, worker, [role]}], supervisor:which_children(Sup)),
            Mon = monitor(process, Pid),
            {ok, Data} = role_mgr:load(101),
            ?assertMatch(#{role_id := 101, name := <<"Player101">>, level := 1, exp := 0}, Data),
            ?assertEqual({packet(1102, <<>>), State#{logged_out => true}}, send(1102, <<>>, First)),
            receive {'DOWN', Mon, process, Pid, normal} -> ok after 1000 -> error(not_stopped) end,
            ?assertEqual({packet(1002, <<8,209,15,16,7>>), State}, send(2001, <<>>, State)),
            Saved = Data#{level := 7, exp := 42, created_at := 123},
            sys:replace_state(Roles, fun(Records) -> Records#{101 := Saved} end),
            {<<46:32/little, 1101:16/little, 42:64/little, 16, 101, 26, 32, New:32/binary>>, Second} =
                send(1101, Ticket, State),
            ?assert(Token =/= New),
            ?assertEqual(#{101 => Saved}, sys:get_state(Roles)),
            ?assertNotEqual(Pid, maps:get(role_pid, Second)),
            Expected = packet(2001, <<8,101,18,9,"Player101",24,7,32,42,40,123>>),
            ?assertEqual({Expected, Second}, send(2001, <<>>, Second)),
            ?assertEqual({Expected, Second}, send(2001, <<8,102>>, Second)),
            ?assertEqual({ok, State#{logged_out => true}}, session:logout(Second))
        end)
    after
        gen_server:stop(Sessions),
        gen_server:stop(Sup),
        gen_server:stop(Roles)
    end.

retired_registration_test() ->
    State = connected(wss),
    ?assertEqual({packet(1002, <<8, 210, 8, 16, 4>>), State}, send(1106, <<10, 1, 1>>, State)).

%% 角色服务故障时不能先登记新连接，否则旧连接会收到错误的顶号通知。
role_unavailable_preserves_binding_test() ->
    with_online(fun(State, #{binding_ref := OldRef} = Old) ->
        ok = sys:suspend(role_sup),
        try
            ?assertEqual({packet(1002, <<8, 205, 8, 16, 15>>), State}, send(1101, <<10, 1, 1>>, State))
        after
            sys:resume(role_sup)
        end,
        ?assertMatch({ok, #{role_id := 101}}, role:query(Old)),
        ?assertEqual(ok, session_mgr:logout(OldRef)),
        receive {session_replaced, OldRef} -> error(unexpected_takeover) after 0 -> ok end
    end).

%% 角色数据服务阻塞时，连接保持未登录，恢复后可以用同一条连接重试。
role_timeout_retry_test() ->
    {ok, Roles} = role_mgr:start_link(),
    {ok, Sup} = role_sup:start_link(),
    {ok, Sessions} = session_mgr:start_link(60000, 60000),
    State = connected(wss),
    try
        with_verifier(fun(_) -> {ok, 101} end, fun() ->
            ok = sys:suspend(Roles),
            try
                ?assertEqual({error, 'ROLE_UNAVAILABLE'}, session:login(<<1>>, State))
            after
                sys:resume(Roles)
            end,
            ?assertEqual(#{}, sys:get_state(Roles)),
            ?assertEqual(empty_sessions(), sys:get_state(Sessions)),
            {ok, 101, _, Auth} = session:login(<<1>>, State),
            ?assertMatch({ok, #{role_id := 101}}, role_mgr:load(101)),
            ?assertEqual({ok, State#{logged_out => true}}, session:logout(Auth))
        end)
    after
        gen_server:stop(Sessions),
        gen_server:stop(Sup),
        gen_server:stop(Roles)
    end.

session_lifecycle_test() ->
    {ok, Roles} = role_mgr:start_link(),
    {ok, Sup} = role_sup:start_link(),
    {ok, Manager} = session_mgr:start_link(60000, 60000),
    Previous = application:get_env(card_game_server, ticket_verifier),
    Verify = fun
        (<<1>>) -> {ok, 1};
        (<<2>>) -> {ok, 0};
        (_) -> {error, invalid_ticket}
    end,
    try
        ok = application:set_env(card_game_server, ticket_verifier, Verify),
        State = connected(wss),
        ?assertEqual({packet(1002, <<8, 205, 8, 16, 10>>), State}, send(1101, <<10, 1, 2>>, State)),
        ?assertEqual({packet(1002, <<8, 205, 8, 16, 8>>), State}, send(1101, <<10, 1, 3>>, State)),
        {ok, 1, _, LoggedIn} = session:login(<<1>>, State),
        ?assertMatch(#{phase := authenticated, role_id := 1}, LoggedIn),
        ?assertEqual({ok, State#{logged_out => true}}, session:logout(LoggedIn)),
        {Success, Auth} = send(1101, <<10, 1, 1>>, State),
        <<46:32/little, 1101:16/little, 42:64/little, 16, 1, 26, 32, Token:32/binary>> = Success,
        #{phase := authenticated, binding_ref := Ref, role_id := 1} = Auth,
        ?assertMatch({_, Auth}, send(1001, <<>>, Auth)),
        ?assertEqual({packet(1002, <<8, 205, 8, 16, 7>>), Auth}, send(1101, <<10, 1, 1>>, Auth)),
        ?assertEqual({packet(1102, <<>>), State#{logged_out => true}}, send(1102, <<>>, Auth)),
        {<<46:32/little, 1101:16/little, 42:64/little, 16, 1, 26, 32, New:32/binary>>, Next} =
            send(1101, <<10, 1, 1>>, State#{logged_out => true}),
        ?assert(Token =/= New),
        ?assertNotEqual(Ref, maps:get(binding_ref, Next)),
        ?assertEqual({[], Next}, websocket_handler:websocket_info({session_replaced, Ref}, Next)),
        ok = websocket_handler:terminate(normal, undefined, Next),
        ?assertEqual(empty_sessions(), sys:get_state(Manager))
    after
        case Previous of
            undefined -> application:unset_env(card_game_server, ticket_verifier);
            {ok, Value} -> application:set_env(card_game_server, ticket_verifier, Value)
        end,
        gen_server:stop(Manager),
        gen_server:stop(Sup),
        gen_server:stop(Roles)
    end.

%% 直接调用业务入口，不需要 Cmd、Protobuf 或 Cowboy。
session_rules_test() ->
    Ws = session:connected(#{transport => ws}),
    ?assertEqual({error, 'WSS_REQUIRED'}, session:login(<<1>>, Ws)),
    Wss = session:connected(#{transport => wss}),
    ?assertEqual({error, 'INVALID_TICKET'}, session:login(<<>>, Wss)),
    ?assertEqual({error, 'INVALID_STATE'}, session:logout(Wss)),
    ?assertEqual({error, 'INVALID_STATE'}, session:login(<<1>>, Wss#{phase := authenticated})),
    ?assertEqual({error, 'UNKNOWN_COMMAND'}, session_handler:handle(1199, #{}, Wss)).

session_notification_test() ->
    Ref = make_ref(),
    State = #{phase => authenticated, binding_ref => Ref},
    ?assertEqual({[], State}, websocket_handler:websocket_info({session_replaced, make_ref()}, State)),
    Connected = session:connected(#{transport => wss}),
    ?assertEqual({[], Connected}, websocket_handler:websocket_info({session_replaced, Ref}, Connected)),
    ?assertEqual({[], State}, websocket_handler:websocket_info(unrelated, State)),
    Push = <<12:32/little, 1105:16/little, 0:64/little, 8, 1>>,
    ?assertEqual({[{binary, Push}, {close, 4001, <<"Session replaced">>}], State},
        websocket_handler:websocket_info({session_replaced, Ref}, State)).

%% 业务错误原样穿过 handler，协议层统一保留原命令、请求编号和连接状态。
login_error_passthrough_test() ->
    State = connected(wss),
    Error = {error, 'INVALID_TICKET'},
    ?assertEqual(Error, session:login(<<>>, State)),
    ?assertEqual(Error, session_handler:handle(1101, #{ticket => <<>>}, State)),
    RequestId = 16#FFFFFFFFFFFFFFFF,
    Request = <<10:32/little, 1101:16/little, RequestId:64/little>>,
    {Response, State} = protocol:handle_binary(Request, State),
    <<15:32/little, 1002:16/little, RequestId:64/little, Body/binary>> = Response,
    ?assertEqual(#{cmd => 1101, code => 'INVALID_TICKET'},
        proto_10_pb:decode_msg(Body, 'Proto_1002.Response')).

verifier_failure_test() ->
    State = connected(wss),
    Unavailable = {packet(1002, <<8, 205, 8, 16, 10>>), State},
    with_verifier(fun(_) -> error(backend_failure) end, fun() ->
        ?assertEqual(Unavailable, send(1101, <<10, 1, 1>>, State)),
        ?assertMatch({_, State}, send(1001, <<>>, State))
    end).

%% 即使验证器把票据放进异常原因，日志也只应包含故障类别。
credential_logging_test() ->
    Ticket = <<"test-ticket-marker">>,
    Token = binary:copy(<<"test-token-mark!">>, 2),
    Login = <<10, (byte_size(Ticket)), Ticket/binary>>,
    Resume = <<10, 32, Token/binary>>,
    Markers = [Ticket, Token, packet(1101, Login), packet(1103, Resume)],
    Patterns = binary:compile_pattern(Markers ++ [binary:encode_hex(B, lowercase) || B <- Markers]),
    Filter = fun(Event, Owner) ->
        Data = term_to_binary(Event),
        case binary:match(Data, Patterns) of
            nomatch -> ok;
            _ -> Owner ! credential_logged
        end,
        case binary:match(Data, <<"Ticket verifier failed">>) of
            nomatch -> ok;
            _ -> Owner ! verifier_logged
        end,
        ignore
    end,
    ok = logger:add_primary_filter(session_log_test, {Filter, self()}),
    try
        with_online(fun(State, _Auth) ->
            with_verifier(fun(Input) -> error({backend_failure, Input}) end, fun() ->
                ?assertEqual({packet(1002, <<8,205,8,16,10>>), State}, send(1101, Login, State)),
                ?assertEqual({packet(1002, <<8,207,8,16,16>>), State}, send(1103, Resume, State))
            end)
        end),
        receive verifier_logged -> ok after 1000 -> error(missing_verifier_log) end,
        receive credential_logged -> error(sensitive_log) after 0 -> ok end
    after
        ok = logger:remove_primary_filter(session_log_test)
    end.

%% 验证过程中连接异常退出，阻塞中的验证进程也必须自行结束。
orphan_verifier_timeout_test() ->
    Parent = self(),
    Verify = fun(_) ->
        Parent ! {verifying, self()},
        receive stop -> {error, invalid_ticket} end
    end,
    with_verifier(Verify, fun() ->
        {Conn, Mon} = spawn_monitor(fun() -> session:login(<<1>>, connected(wss)) end),
        Worker = receive {verifying, Pid} -> Pid after 1000 -> error(no_verifier) end,
        WorkerMon = monitor(process, Worker),
        try
            exit(Conn, kill),
            receive {'DOWN', Mon, process, Conn, killed} -> ok after 1000 -> error(connection_alive) end,
            receive {'DOWN', WorkerMon, process, Worker, killed} -> ok after 3000 -> error(worker_alive) end
        after
            Worker ! stop
        end
    end).

%% 调用真实的管理器回调，但暂扣回复，稳定模拟已提交后连接等待超时。
committed_login_timeout_test() ->
    {ok, Roles} = role_mgr:start_link(),
    {ok, Sup} = role_sup:start_link(),
    State = connected(wss),
    Manager = spawn_link(fun() ->
        {ok, Initial} = session_mgr:init({60000, 60000}),
        receive
            {'$gen_call', From, Request} ->
                {reply, Ref, _} = session_mgr:handle_call(Request, From, Initial),
                receive reply -> gen_server:reply(From, Ref) end
        end
    end),
    Mon = monitor(process, Manager),
    true = register(session_mgr, Manager),
    try
        with_verifier(fun(_) -> {ok, 101} end, fun() ->
            Response = packet(1002, <<8, 205, 8, 16, 11>>),
            ?assertMatch({[{binary, Response}, {close, 1011, _}], State},
                websocket_handler:websocket_handle({binary, packet(1101, <<10, 1, 1>>)}, State))
        end)
    after
        gen_server:stop(Sup),
        gen_server:stop(Roles),
        Manager ! reply,
        receive {'DOWN', Mon, process, Manager, normal} -> ok after 1000 -> error(manager_alive) end
    end.

logout_timeout_test() ->
    with_online(fun(_, Auth) ->
        Manager = whereis(session_mgr),
        ok = sys:suspend(Manager),
        try
            Response = packet(1002, <<8, 206, 8, 16, 11>>),
            ?assertMatch({[{binary, Response}, {close, 1011, _}], Auth},
                websocket_handler:websocket_handle({binary, packet(1102, <<>>)}, Auth)),
            ok = websocket_handler:terminate(normal, undefined, Auth)
        after
            sys:resume(Manager)
        end,
        ?assertEqual(empty_sessions(), sys:get_state(Manager))
    end).

missing_manager_test() ->
    State = connected(wss),
    {ok, Roles} = role_mgr:start_link(),
    {ok, Sup} = role_sup:start_link(),
    try
        with_verifier(fun(_) -> {ok, 101} end, fun() ->
            ?assertEqual({packet(1002, <<8, 205, 8, 16, 10>>), State}, send(1101, <<10, 1, 1>>, State))
        end)
    after
        gen_server:stop(Sup),
        gen_server:stop(Roles)
    end,
    Auth = State#{phase := authenticated, role_id => 101, binding_ref => make_ref()},
    ?assertMatch({[{binary, _}, {close, 1011, _}], Auth},
        websocket_handler:websocket_handle({binary, packet(1102, <<>>)}, Auth)).

with_verifier(Fun, Test) ->
    Previous = application:get_env(card_game_server, ticket_verifier),
    try
        ok = application:set_env(card_game_server, ticket_verifier, Fun),
        Test()
    after
        case Previous of
            undefined -> application:unset_env(card_game_server, ticket_verifier);
            {ok, Value} -> application:set_env(card_game_server, ticket_verifier, Value)
        end
    end.

with_online(Test) ->
    with_online(60000, Test).

with_online(Lifetime, Test) ->
    {ok, Roles} = role_mgr:start_link(),
    {ok, Sessions} = session_mgr:start_link(Lifetime, 60000),
    {ok, Sup} = role_sup:start_link(),
    try
        with_verifier(fun(<<Id>>) -> {ok, Id} end, fun() ->
            State = connected(wss),
            {ok, 101, _, Auth} = session:login(<<101>>, State),
            Test(State, Auth)
        end)
    after
        gen_server:stop(Sup),
        gen_server:stop(Sessions),
        gen_server:stop(Roles)
    end.

progress_update_test() ->
    with_online(fun(State, Auth) ->
        {ok, #{version := 1} = Initial} = role:query(Auth),
        lists:foreach(fun({Version, Level, Exp}) ->
            ?assertEqual({error, bad_request}, role:update_progress(Auth, Version, Level, Exp))
        end, [{0, 1, 1}, {1 bsl 64, 1, 1}, {1, 0, 1}, {1, 1 bsl 32, 1},
              {1, 1, -1}, {1, 1, 1 bsl 64}, {1, 1, 1.0}]),
        ?assertEqual({error, 'INVALID_STATE'}, role:update_progress(State, 1, 1, 5)),
        ?assertEqual({error, 'INVALID_STATE'}, role:update_progress(Auth#{role_id := 102}, 1, 1, 5)),
        Parent = self(),
        spawn_link(fun() -> Parent ! {foreign, role:update_progress(Auth, 1, 1, 5)} end),
        receive {foreign, Result} -> ?assertEqual({error, 'INVALID_STATE'}, Result)
        after 1500 -> error(no_reply) end,
        ?assertEqual({ok, Initial}, role_mgr:load(101)),
        Saved = Initial#{level := 7, exp := 42, version := 2},
        ?assertEqual({ok, Saved}, role:update_progress(Auth, 1, 7, 42)),
        ?assertEqual({ok, Saved}, role:update_progress(Auth, 1, 7, 42)),
        ?assertEqual({error, version_conflict}, role:update_progress(Auth, 1, 7, 43)),
        ?assertEqual({error, version_conflict}, role:update_progress(Auth, 3, 1, 0)),
        ?assertEqual({ok, Saved}, role:query(Auth)),
        ?assertEqual({ok, Saved}, role_mgr:load(101)),
        {ok, _} = session:logout(Auth),
        {ok, 101, _, Again} = session:login(<<101>>, State),
        ?assertEqual({ok, Saved}, role:query(Again)),
        ?assertMatch({ok, #{version := 3}},
            role:update_progress(Again, 2, 16#FFFFFFFF, 16#FFFFFFFFFFFFFFFF))
    end).

queued_update_timeout_test() ->
    with_online(fun(_, #{role_pid := Pid} = Auth) ->
        Before = role:query(Auth),
        ok = sys:suspend(Pid),
        try
            ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role:update_progress(Auth, 1, 3, 5))
        after
            sys:resume(Pid)
        end,
        ?assertEqual(Before, role:query(Auth)),
        ?assertEqual(Before, role_mgr:load(101))
    end).

%% 即使旧连接尚未处理顶号通知，它也不能再查询、登出或停止角色。
role_takeover_test() ->
    with_online(fun(State, #{role_pid := Pid, binding_ref := OldRef} = Old) ->
        Parent = self(),
        New = spawn_link(fun() ->
            {ok, 101, _, Auth} = session:login(<<101>>, State),
            Parent ! {attached, self(), Auth},
            receive query -> Parent ! {queried, role:query(Auth)} end,
            receive logout -> Parent ! {logged_out, session:logout(Auth)} end
        end),
        try
            Current = receive {attached, New, S} -> S after 1500 -> error(no_login) end,
            ?assertEqual(Pid, maps:get(role_pid, Current)),
            ?assertNotEqual(OldRef, maps:get(binding_ref, Current)),
            ?assertEqual({error, 'INVALID_STATE'}, role:query(Current)),
            ?assertEqual({error, 'INVALID_STATE'}, role:update_progress(Old, 1, 9, 70)),
            ?assertEqual({packet(1002, <<8,209,15,16,7>>), Old}, send(2001, <<>>, Old)),
            ?assertEqual({error, 'INVALID_STATE'}, session:logout(Old)),
            ok = session:disconnect(Old),
            ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role:stop(Pid)),
            Pid ! {release, OldRef},
            Pid ! {cancel_binding, make_ref()},
            New ! query,
            receive {queried, R} -> ?assertMatch({ok, #{role_id := 101}}, R) after 1500 -> error(no_query) end,
            receive {session_replaced, OldRef} -> ok after 1000 -> error(no_push) end,
            New ! logout,
            receive {logged_out, L} -> ?assertEqual({ok, State#{logged_out => true}}, L) after 1500 -> error(no_logout) end
        after
            New ! query,
            New ! logout
        end
    end).

role_query_timeout_and_failed_takeover_test() ->
    with_online(fun(State, #{role_pid := Pid} = Auth) ->
        ok = sys:suspend(Pid),
        try
            ?assertEqual({packet(1002, <<8,209,15,16,15>>), Auth}, send(2001, <<>>, Auth)),
            ?assertEqual({error, 'ROLE_UNAVAILABLE'}, session:login(<<101>>, State)),
            ?assertEqual(true, session_mgr:ready())
        after
            sys:resume(Pid)
        end,
        ?assertMatch({ok, #{role_id := 101}}, role:query(Auth)),
        ?assertEqual({error, 'INVALID_STATE'}, role:query(Auth#{role_id := 102})),
        ?assertEqual({error, 'INVALID_STATE'}, role:query(Auth#{binding_ref := make_ref()})),
        ?assertEqual({ok, State#{logged_out => true}}, session:logout(Auth))
    end).

expiry_boundary_test() ->
    ?assertNot(session:expired(-101, -100)),
    ?assert(session:expired(-100, -100)),
    ?assert(session:expired(-99, -100)).

%% 暂挂管理器，直到真实截止时间。角色不能依赖管理器先收到定时消息。
delayed_expiry_test() ->
    with_online(1000, fun(State, #{role_pid := Pid, binding_ref := Ref} = Auth) ->
        Mon = monitor(process, Pid),
        #{bindings := #{101 := #{expires_at := ExpiresAt, timer := Timer}}} = sys:get_state(session_mgr),
        ?assertMatch({ok, #{role_id := 101}}, role:query(Auth)),
        ?assertMatch({_, Auth}, send(1001, <<>>, Auth)),
        ?assertMatch(#{bindings := #{101 := #{expires_at := ExpiresAt, timer := Timer}}},
            sys:get_state(session_mgr)),
        ok = sys:suspend(session_mgr),
        try
            Wait = erlang:start_timer(ExpiresAt, self(), deadline, [{abs, true}]),
            receive {timeout, Wait, deadline} -> ok after 2000 -> error(no_deadline) end,
            ?assertEqual({packet(1002, <<8, 209, 15, 16, 7>>), Auth}, send(2001, <<>>, Auth)),
            ?assertEqual({error, 'INVALID_STATE'}, role:update_progress(Auth, 1, 9, 70)),
            ?assert(is_process_alive(Pid))
        after
            sys:resume(session_mgr)
        end,
        Notice = receive {session_expired, Ref} = Msg -> Msg after 1000 -> error(no_expiry) end,
        receive {'DOWN', Mon, process, Pid, normal} -> ok after 1000 -> error(role_alive) end,
        Push = <<12:32/little, 1104:16/little, 0:64/little, 8, 1>>,
        ?assertMatch({[{binary, Push}, {close, 4002, _}], Auth}, websocket_handler:websocket_info(Notice, Auth)),
        ?assertEqual({error, 'INVALID_STATE'}, session:logout(Auth)),
        {ok, 101, _, Next} = session:login(<<101>>, State),
        ?assertEqual({[], Next}, websocket_handler:websocket_info(Notice, Next)),
        ?assertMatch({ok, #{role_id := 101}}, role:query(Next)),
        ?assertEqual({ok, State#{logged_out => true}}, session:logout(Next))
    end).

role_crash_test() ->
    with_online(fun(State, #{role_pid := Pid, binding_ref := Ref} = Old) ->
        #{bindings := #{101 := #{role_mon := OldMon, timer := Timer}}} = sys:get_state(session_mgr),
        exit(Pid, kill),
        Notice = receive {role_down, Ref} = Msg -> Msg after 1000 -> error(no_close) end,
        Push = <<12:32/little, 1104:16/little, 0:64/little, 8, 2>>,
        ?assertMatch({[{binary, Push}, {close, 1011, _}], Old}, websocket_handler:websocket_info(Notice, Old)),
        ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role:query(Old)),
        ?assertEqual(false, erlang:read_timer(Timer)),
        ?assertEqual(empty_sessions(), sys:get_state(session_mgr)),
        {ok, 101, _, Auth} = session:login(<<101>>, State),
        ?assertNotEqual(Pid, maps:get(role_pid, Auth)),
        session_mgr ! {'DOWN', OldMon, process, Pid, killed},
        session_mgr ! {timeout, Timer, {expire, 101, Ref}},
        ?assert(session_mgr:ready()),
        ?assertEqual({[], Auth}, websocket_handler:websocket_info(Notice, Auth)),
        ?assertMatch({ok, #{role_id := 101}}, role:query(Auth)),
        ?assertEqual({ok, State#{logged_out => true}}, session:logout(Auth))
    end).

%% 登录方在启动和绑定之间退出。另一个连接即使采用同一 PID 也不能被旧的启动超时回收。
unbound_role_cleanup_test() ->
    with_online(fun(_State, _Auth) ->
        ok = role_mgr:ensure_role(102),
        Parent = self(),
        {Conn, Mon} = spawn_monitor(fun() ->
            {ok, Pid} = role_sup:start_for_login(102),
            Parent ! {started, Pid}
        end),
        Role = receive {started, RP} -> RP after 1000 -> error(no_start) end,
        RoleMon = monitor(process, Role),
        receive {'DOWN', Mon, process, Conn, normal} -> ok after 1000 -> error(conn_alive) end,
        receive {'DOWN', RoleMon, process, Role, normal} -> ok after 2000 -> error(orphan_role) end,
        ?assertMatch({ok, #{role_id := 102}}, role_mgr:load(102)),
        {ok, Other} = role_sup:start_for_login(102),
        #{pending := {_, Timer}} = sys:get_state(Other),
        {ok, 102, _, Bound} = session:login(<<102>>, connected(wss)),
        Other ! {timeout, Timer, start_timeout},
        ?assertMatch({ok, #{role_id := 102}}, role:query(Bound))
    end).

%% 服内已启动的角色也要核对 ID。错误的归属、非角色调用或无效请求不得影响原会话。
invalid_role_binding_test() ->
    with_online(fun(_, #{role_pid := Pid} = Auth) ->
        ?assertEqual({error, 'ROLE_UNAVAILABLE'}, session_mgr:bind(102, Pid)),
        ?assertEqual({error, 'ROLE_UNAVAILABLE'}, session_mgr:bind(101, whereis(role_sup))),
        Deadline = erlang:monotonic_time(millisecond) + 1000,
        ?assertEqual({error, bad_request}, session_mgr:claim(101, self(), {login, <<0:256>>}, Deadline, atomics:new(1, []))),
        ?assertEqual({error, bad_request}, role:attach(Pid, 101, {login, <<0:256>>}, Deadline, make_ref())),
        ?assertMatch({ok, #{role_id := 101}}, role:query(Auth)),
        ?assertEqual([101], maps:keys(maps:get(bindings, sys:get_state(session_mgr))))
    end).

%% 已有的服内进程在登记取消时必须保留，成功绑定后由会话管理其生存期。
local_role_reuse_test() ->
    with_online(fun(State, _) ->
        ok = role_mgr:ensure_role(102),
        {ok, Pid} = role_sup:start_role(102),
        ok = sys:suspend(session_mgr),
        try
            ?assertEqual({error, 'AUTH_UNAVAILABLE'}, session:login(<<102>>, State))
        after
            sys:resume(session_mgr)
        end,
        ?assertMatch({ok, #{role_id := 102}}, role:get_info(Pid)),
        ?assertNot(maps:is_key(102, maps:get(bindings, sys:get_state(session_mgr)))),
        {ok, 102, _, #{role_pid := Pid} = Auth} = session:login(<<102>>, State),
        ?assertEqual({ok, State#{logged_out => true}}, session:logout(Auth))
    end).

empty_sessions() ->
    #{lifetime_ms => 60000, window_ms => 60000, bindings => #{}, monitors => #{}, tokens => #{}}.

resume_wire_errors_test() ->
    Wss = connected(wss),
    Ws = connected(ws),
    ?assertEqual({packet(1002, <<8, 207, 8, 16, 9>>), Ws}, send(1103, <<>>, Ws)),
    ?assertEqual({packet(1002, <<8, 207, 8, 16, 2>>), Wss}, send(1103, <<10>>, Wss)),
    lists:foreach(fun(Size) ->
        Body = <<10, Size, 0:(Size*8)>>,
        ?assertEqual({packet(1002, <<8, 207, 8, 16, 16>>), Wss}, send(1103, Body, Wss))
    end, [0, 1, 31, 33]),
    with_online(fun(State, Auth) ->
        Before = sys:get_state(role_mgr),
        ?assertEqual({packet(1002, <<8, 207, 8, 16, 16>>), State}, send(1103, <<10,32,0:256>>, State)),
        ?assertEqual({packet(1002, <<8, 207, 8, 16, 7>>), Auth}, send(1103, <<>>, Auth)),
        ?assertEqual(Before, sys:get_state(role_mgr)),
        ?assertMatch({ok, #{role_id := 101}}, role:query(Auth))
    end).
