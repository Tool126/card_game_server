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
    ?assertEqual(#{role_id => 101}, proto_11_pb:decode_msg(<<16, 101>>, 'Proto_1101.Response')).

%% 新老玩家使用相同的登录请求。用非默认数据确认再次登录不会重置进度。
direct_login_test() ->
    {ok, Roles} = role_mgr:start_link(),
    {ok, Sessions} = session_mgr:start_link(),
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
            ?assertEqual(packet(1101, <<16, 101>>), Success),
            ?assertMatch(#{phase := authenticated, role_id := 101}, First),
            {ok, Data} = role_mgr:load(101),
            ?assertMatch(#{role_id := 101, name := <<"Player101">>, level := 1, exp := 0}, Data),
            ?assertEqual({packet(1102, <<>>), State}, send(1102, <<>>, First)),
            Saved = Data#{level := 7, exp := 42, created_at := 123},
            sys:replace_state(Roles, fun(Records) -> Records#{101 := Saved} end),
            {Success, Second} = send(1101, Ticket, State),
            ?assertEqual(#{101 => Saved}, sys:get_state(Roles)),
            ?assertEqual({ok, State}, session:logout(Second))
        end)
    after
        gen_server:stop(Sessions),
        gen_server:stop(Roles)
    end.

retired_registration_test() ->
    State = connected(wss),
    ?assertEqual({packet(1002, <<8, 210, 8, 16, 4>>), State}, send(1106, <<10, 1, 1>>, State)).

%% 角色服务故障时不能先登记新连接，否则旧连接会收到错误的顶号通知。
role_unavailable_preserves_binding_test() ->
    {ok, Sessions} = session_mgr:start_link(),
    try
        OldRef = session_mgr:bind(101),
        State = connected(wss),
        with_verifier(fun(_) -> {ok, 101} end, fun() ->
            ?assertEqual({packet(1002, <<8, 205, 8, 16, 15>>), State}, send(1101, <<10, 1, 1>>, State))
        end),
        ?assertEqual(ok, session_mgr:logout(OldRef)),
        receive {session_replaced, OldRef} -> error(unexpected_takeover) after 0 -> ok end
    after
        gen_server:stop(Sessions)
    end.

%% 角色数据服务阻塞时，连接保持未登录，恢复后可以用同一条连接重试。
role_timeout_retry_test() ->
    {ok, Roles} = role_mgr:start_link(),
    {ok, Sessions} = session_mgr:start_link(),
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
            ?assertEqual(#{bindings => #{}, monitors => #{}}, sys:get_state(Sessions)),
            {ok, 101, Auth} = session:login(<<1>>, State),
            ?assertMatch({ok, #{role_id := 101}}, role_mgr:load(101)),
            ?assertEqual({ok, State}, session:logout(Auth))
        end)
    after
        gen_server:stop(Sessions),
        gen_server:stop(Roles)
    end.

session_lifecycle_test() ->
    {ok, Roles} = role_mgr:start_link(),
    {ok, Manager} = session_mgr:start_link(),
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
        {ok, 1, LoggedIn} = session:login(<<1>>, State),
        ?assertMatch(#{phase := authenticated, role_id := 1}, LoggedIn),
        ?assertEqual({ok, State}, session:logout(LoggedIn)),
        {Success, Auth} = send(1101, <<10, 1, 1>>, State),
        ?assertEqual(packet(1101, <<16, 1>>), Success),
        #{phase := authenticated, binding_ref := Ref, role_id := 1} = Auth,
        ?assertMatch({_, Auth}, send(1001, <<>>, Auth)),
        ?assertEqual({packet(1002, <<8, 205, 8, 16, 7>>), Auth}, send(1101, <<10, 1, 1>>, Auth)),
        ?assertEqual({packet(1102, <<>>), State}, send(1102, <<>>, Auth)),
        {Success, Next} = send(1101, <<10, 1, 1>>, State),
        ?assertNotEqual(Ref, maps:get(binding_ref, Next)),
        ?assertEqual({[], Next}, websocket_handler:websocket_info({session_replaced, Ref}, Next)),
        ok = websocket_handler:terminate(normal, undefined, Next),
        ?assertEqual(#{bindings => #{}, monitors => #{}}, sys:get_state(Manager))
    after
        case Previous of
            undefined -> application:unset_env(card_game_server, ticket_verifier);
            {ok, Value} -> application:set_env(card_game_server, ticket_verifier, Value)
        end,
        gen_server:stop(Manager),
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
    State = connected(wss),
    Manager = spawn_link(fun() ->
        {ok, Initial} = session_mgr:init([]),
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
        gen_server:stop(Roles),
        Manager ! reply,
        receive {'DOWN', Mon, process, Manager, normal} -> ok after 1000 -> error(manager_alive) end
    end.

logout_timeout_test() ->
    {ok, Manager} = session_mgr:start_link(),
    try
        Ref = session_mgr:bind(101),
        Auth = (connected(wss))#{phase := authenticated, role_id => 101, binding_ref => Ref},
        ok = sys:suspend(Manager),
        try
            Response = packet(1002, <<8, 206, 8, 16, 11>>),
            ?assertMatch({[{binary, Response}, {close, 1011, _}], Auth},
                websocket_handler:websocket_handle({binary, packet(1102, <<>>)}, Auth)),
            ok = websocket_handler:terminate(normal, undefined, Auth)
        after
            sys:resume(Manager)
        end,
        ?assertEqual(#{bindings => #{}, monitors => #{}}, sys:get_state(Manager))
    after
        gen_server:stop(Manager)
    end.

missing_manager_test() ->
    State = connected(wss),
    {ok, Roles} = role_mgr:start_link(),
    try
        with_verifier(fun(_) -> {ok, 101} end, fun() ->
            ?assertEqual({packet(1002, <<8, 205, 8, 16, 10>>), State}, send(1101, <<10, 1, 1>>, State))
        end)
    after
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
