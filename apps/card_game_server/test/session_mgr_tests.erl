-module(session_mgr_tests).

-include_lib("eunit/include/eunit.hrl").

role_id_bounds_test() ->
    {Roles, Manager, Sup} = start_services(),
    try
        Max = 16#FFFFFFFFFFFFFFFF,
        lists:foreach(fun(RoleId) ->
            Ref = bind(RoleId),
            ?assert(is_reference(Ref)),
            ?assertEqual(ok, session_mgr:logout(Ref))
        end, [1, Max]),
        ?assertEqual({error, bad_request}, session_mgr:bind(0, self())),
        ?assertEqual({error, bad_request}, session_mgr:bind(Max + 1, self())),
        ?assertEqual(empty_sessions(), sys:get_state(Manager))
    after
        stop_services(Roles, Manager, Sup)
    end.

unexpected_messages_preserve_binding_test() ->
    {Roles, Manager, Sup} = start_services(),
    try
        Ref = bind(7001),
        Before = sys:get_state(Manager),
        ok = gen_server:cast(Manager, unknown_cast),
        Manager ! unknown_info,
        Deadline = erlang:monotonic_time(millisecond) + 5000,
        lists:foreach(fun(Request) ->
            ?assertEqual({error, bad_request}, gen_server:call(Manager, Request, 1000))
        end, [unknown_call, {logout, invalid}, {claim, 7001, self(), {login, <<0:256>>}, Deadline, make_ref()},
              {claim, 0, self(), {login, <<0:256>>}, Deadline, atomics:new(1, [])}]),
        ?assertEqual(Before, sys:get_state(Manager)),
        ?assertEqual(ok, session_mgr:logout(Ref))
    after
        stop_services(Roles, Manager, Sup)
    end.

%% 让旧连接故意延后处理顶号通知，直到新连接已拿到成功响应。
takeover_ignores_old_connection_cleanup_test() ->
    {Roles, Manager, Sup} = start_services(),
    Parent = self(),
    OldRef = bind(7001),
    NewPid = spawn_link(fun() ->
        Ref = bind(7001),
        Parent ! {bound, self(), Ref},
        receive logout -> Parent ! {logout, self(), session_mgr:logout(Ref)} end
    end),
    try
        NewRef = receive {bound, NewPid, Ref} -> Ref after 1000 -> error(bind_timeout) end,
        receive {session_replaced, OldRef} -> ok after 1000 -> error(missing_push) end,
        ?assertNotEqual(OldRef, NewRef),
        ?assertEqual(stale, session_mgr:logout(OldRef)),
        ?assertEqual(stale, session_mgr:logout(NewRef)),
        session_mgr:disconnect(OldRef),
        Manager ! {'DOWN', OldRef, process, self(), normal},
        #{bindings := Bindings, monitors := Monitors} = sys:get_state(Manager),
        ?assertEqual([7001], maps:keys(Bindings)),
        ?assertEqual(2, map_size(Monitors)),
        ?assertEqual(7001, maps:get(NewRef, Monitors)),
        ?assertNot(maps:is_key(OldRef, Monitors)),
        ?assertMatch([{7001, _, worker, [role]}], supervisor:which_children(Sup)),
        NewPid ! logout,
        receive {logout, NewPid, Result} -> ?assertEqual(ok, Result) after 1000 -> error(logout_timeout) end,
        ?assertEqual(empty_sessions(), sys:get_state(Manager))
    after
        NewPid ! logout,
        stop_services(Roles, Manager, Sup)
    end.

%% 只修改管理器中的截止时间，模拟到期事件尚未出队，随后显式投递事件。
expire_binding(Manager, RoleId) ->
    sys:replace_state(Manager, fun(#{bindings := Bindings} = State) ->
        Binding = maps:get(RoleId, Bindings),
        Expired = Binding#{expires_at := erlang:monotonic_time(millisecond)},
        State#{bindings := Bindings#{RoleId := Expired}}
    end).

expiry_matches_both_references_test() ->
    {Roles, Manager, Sup} = start_services(),
    try
        Old = bind(101),
        #{bindings := #{101 := #{timer := OldTimer}}} = sys:get_state(Manager),
        Ref = bind(101),
        receive {session_replaced, Old} -> ok after 1000 -> error(no_takeover) end,
        ?assertEqual(false, erlang:read_timer(OldTimer)),
        Other = bind(102),
        Before = sys:get_state(Manager),
        #{bindings := #{101 := #{timer := Timer}, 102 := #{role := OtherPid, timer := OtherTimer}}} = Before,
        Manager ! {timeout, Timer, {expire, 101, Ref}},
        ?assertEqual(Before, sys:get_state(Manager)),
        Expired = expire_binding(Manager, 101),
        Manager ! {timeout, OldTimer, {expire, 101, Old}},
        Manager ! {timeout, OldTimer, {expire, 101, Ref}},
        Manager ! {timeout, Timer, {expire, 101, Old}},
        ?assertEqual(Expired, sys:get_state(Manager)),
        Manager ! {timeout, Timer, {expire, 101, Ref}},
        Manager ! {timeout, Timer, {expire, 101, Ref}},
        receive {session_expired, Ref} -> ok after 1000 -> error(no_expiry) end,
        ?assertEqual(stale, session_mgr:logout(Ref)),
        receive {session_expired, Ref} -> error(duplicate_expiry) after 0 -> ok end,
        ?assertEqual(false, erlang:read_timer(Timer)),
        Auth = #{phase => authenticated, role_id => 102, role_pid => OtherPid, binding_ref => Other},
        ?assertMatch({ok, #{role_id := 102}}, role:query(Auth)),
        ?assertEqual(ok, session_mgr:logout(Other)),
        ?assertEqual(false, erlang:read_timer(OtherTimer))
    after
        stop_services(Roles, Manager, Sup)
    end.

expired_login_and_logout_test() ->
    {Roles, Manager, Sup} = start_services(),
    try
        Ref = bind(101),
        expire_binding(Manager, 101),
        New = bind(101),
        receive {session_expired, Ref} -> ok after 1000 -> error(no_expiry) end,
        receive {session_replaced, Ref} -> error(unexpected_takeover) after 0 -> ok end,
        #{bindings := #{101 := #{role := Pid}}} = sys:get_state(Manager),
        State = #{phase => authenticated, role_id => 101, role_pid => Pid, binding_ref => New},
        ?assertMatch({ok, #{role_id := 101}}, role:query(State)),
        expire_binding(Manager, 101),
        ?assertEqual(stale, session_mgr:logout(New)),
        receive {session_expired, New} -> ok after 1000 -> error(no_expiry) end,
        await_empty(Manager, erlang:monotonic_time(millisecond) + 1000)
    after
        stop_services(Roles, Manager, Sup)
    end.

%% 到期消息已经排队，但连接在管理器通知前消失，仍须清理角色和两个监控。
expiry_without_receiver_test() ->
    {Roles, Manager, Sup} = start_services(),
    Parent = self(),
    {Conn, Mon} = spawn_monitor(fun() ->
        Parent ! {bound, self(), bind(101)},
        receive stop -> ok end
    end),
    try
        Ref = receive {bound, Conn, R} -> R after 1000 -> error(no_login) end,
        #{bindings := #{101 := #{role := Role, timer := Timer}}} = expire_binding(Manager, 101),
        RoleMon = monitor(process, Role),
        ok = sys:suspend(Manager),
        try
            Manager ! {timeout, Timer, {expire, 101, Ref}},
            Conn ! stop,
            receive {'DOWN', Mon, process, Conn, normal} -> ok after 1000 -> error(conn_alive) end
        after
            sys:resume(Manager)
        end,
        receive {'DOWN', RoleMon, process, Role, normal} -> ok after 1000 -> error(role_alive) end,
        ?assertEqual(false, erlang:read_timer(Timer)),
        await_empty(Manager, erlang:monotonic_time(millisecond) + 1000),
        ?assertMatch({ok, #{role_id := 101}}, role_mgr:load(101))
    after
        Conn ! stop,
        stop_services(Roles, Manager, Sup)
    end.

%% kill 不执行 terminate/3，只有管理器自己的监控能清理登记。
abnormal_disconnect_test() ->
    {Roles, Manager, Sup} = start_services(),
    Parent = self(),
    {Pid, Mon} = spawn_monitor(fun() ->
        Parent ! {bound, self(), bind(7002)},
        receive stop -> ok end
    end),
    try
        receive {bound, Pid, _} -> ok after 1000 -> error(bind_timeout) end,
        exit(Pid, kill),
        receive {'DOWN', Mon, process, Pid, killed} -> ok after 1000 -> error(kill_timeout) end,
        #{phase := detached, role := Role, timer := Timer, ref := Ref} =
            await_detached(Manager, 7002, erlang:monotonic_time(millisecond) + 1000),
        ?assert(is_process_alive(Role)),
        expire_binding(Manager, 7002),
        Manager ! {timeout, Timer, {expire, 7002, Ref}},
        await_empty(Manager, erlang:monotonic_time(millisecond) + 1000)
    after
        Pid ! stop,
        stop_services(Roles, Manager, Sup)
    end.

await_detached(Manager, Id, Deadline) ->
    case sys:get_state(Manager) of
        #{bindings := #{Id := #{phase := detached} = Binding}} -> Binding;
        _ ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline),
            erlang:yield(),
            await_detached(Manager, Id, Deadline)
    end.

await_empty(Manager, Deadline) ->
    case sys:get_state(Manager) of
        #{bindings := Bindings, monitors := Monitors, tokens := Tokens}
                when map_size(Bindings) =:= 0, map_size(Monitors) =:= 0, map_size(Tokens) =:= 0 -> ok;
        _ ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline),
            await_empty(Manager, Deadline)
    end.

%% 即使调用方仍然存活，排队期间已超时的请求也不能接管账号。
queued_login_timeout_test_() ->
    {timeout, 8, fun() ->
        {Roles, Manager, Sup} = start_services(),
        OldRef = bind(101),
        try
            ok = sys:suspend(Manager),
            Result = try bind(101) after sys:resume(Manager) end,
            ?assertEqual({error, 'AUTH_UNAVAILABLE'}, Result),
            ?assertEqual(ok, session_mgr:logout(OldRef)),
            receive {session_replaced, OldRef} -> error(unexpected_takeover) after 0 -> ok end
        after
            stop_services(Roles, Manager, Sup)
        end
    end}.

%% 管理器收到请求前，发起登录的进程已退出。
dead_caller_test() ->
    {Roles, Manager, Sup} = start_services(),
    OldRef = bind(101),
    try
        ok = sys:suspend(Manager),
        try
            {Pid, Mon} = spawn_monitor(fun() -> bind(101) end),
            await_queued(Manager, erlang:monotonic_time(millisecond) + 1000),
            exit(Pid, kill),
            receive {'DOWN', Mon, process, Pid, killed} -> ok after 1000 -> error(kill_timeout) end
        after
            sys:resume(Manager)
        end,
        ?assertEqual(ok, session_mgr:logout(OldRef))
    after
        stop_services(Roles, Manager, Sup)
    end.

await_queued(Manager, Deadline) ->
    case process_info(Manager, message_queue_len) of
        {message_queue_len, 0} ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline),
            erlang:yield(),
            await_queued(Manager, Deadline);
        _ -> ok
    end.

start_services() ->
    {ok, Roles} = role_mgr:start_link(),
    {ok, Manager} = session_mgr:start_link(60000, 60000),
    {ok, Sup} = role_sup:start_link(),
    {Roles, Manager, Sup}.

stop_services(Roles, Manager, Sup) ->
    gen_server:stop(Sup),
    gen_server:stop(Manager),
    gen_server:stop(Roles).

bind(RoleId) ->
    ok = role_mgr:ensure_role(RoleId),
    {ok, Role} = role_sup:start_for_login(RoleId),
    case session_mgr:bind(RoleId, Role) of
        {ok, Ref, <<_:256>>} -> Ref;
        {error, _} = Error -> Error
    end.

empty_sessions() ->
    #{lifetime_ms => 60000, window_ms => 60000, bindings => #{}, monitors => #{}, tokens => #{}}.

%% 模拟客户端掉线。测试进程只收到登录结果，不保留原连接进程。
with_detached(Test) ->
    {Roles, Manager, Sup} = start_services(),
    Parent = self(),
    try
        {Conn, Mon} = spawn_monitor(fun() ->
            ok = role_mgr:ensure_role(101),
            {ok, Role} = role_sup:start_for_login(101),
            {ok, Ref, Token} = session_mgr:bind(101, Role),
            Parent ! {online, self(), Role, Ref, Token}
        end),
        {Role, Ref, Token} = receive
            {online, Conn, Pid, R, T} -> {Pid, R, T}
        after 1000 -> error(no_login)
        end,
        receive {'DOWN', Mon, process, Conn, normal} -> ok after 1000 -> error(conn_alive) end,
        Binding = await_detached(Manager, 101, erlang:monotonic_time(millisecond) + 1000),
        #{role := Role, ref := Ref, phase := detached, hash := Hash} = Binding,
        ?assertNot(maps:is_key(conn, Binding)),
        ?assertEqual(crypto:hash(sha256, Token), Hash),
        #{tokens := Tokens, monitors := Mons} = sys:get_state(Manager),
        ?assertEqual(#{Hash => 101}, Tokens),
        ?assertEqual(1, map_size(Mons)),
        Test(Token, Conn, Binding)
    after
        stop_services(Roles, Manager, Sup)
    end.

fresh() -> session:connected(#{transport => wss}).

resume_rotation_and_stale_events_test() ->
    with_detached(fun(Token, OldConn, #{role := Role, ref := OldRef, timer := Timer,
                                       role_mon := OldMon, expires_at := Expiry, resume_until := Until}) ->
        ?assertEqual(Expiry, Until),
        {ok, 101, Next, #{role_pid := Role, binding_ref := Ref} = Auth} = session:resume(Token, fresh()),
        ?assert(Next =/= Token),
        ?assertNotEqual(OldRef, Ref),
        ?assertEqual(false, erlang:read_timer(Timer)),
        session_mgr ! {timeout, Timer, {expire, 101, OldRef}},
        session_mgr ! {'DOWN', OldRef, process, OldConn, normal},
        session_mgr ! {'DOWN', OldMon, process, Role, normal},
        gen_server:cast(session_mgr, {disconnect, OldConn, OldRef}),
        Role ! {detach, OldRef},
        Role ! {release, OldRef},
        #{bindings := #{101 := #{expires_at := Expiry, phase := active, ref := Ref}},
          monitors := Mons, tokens := Tokens} = sys:get_state(session_mgr),
        ?assertEqual(2, map_size(Mons)),
        ?assertEqual(#{crypto:hash(sha256, Next) => 101}, Tokens),
        ?assertMatch({ok, #{role_id := 101}}, role:query(Auth)),
        ?assertEqual({error, 'INVALID_RESUME_TOKEN'}, session:resume(Token, fresh())),
        ?assertEqual({error, 'SESSION_ACTIVE'}, session:resume(Next, fresh())),
        ?assertEqual({error, 'INVALID_STATE'}, session:resume(Next, Auth)),
        {ok, Out} = session:logout(Auth),
        ?assertEqual({error, 'INVALID_STATE'}, session:resume(Next, Out)),
        ?assertEqual({error, 'INVALID_RESUME_TOKEN'}, session:resume(Next, fresh())),
        ?assertEqual(empty_sessions(), sys:get_state(session_mgr))
    end).

%% 阻塞角色邮箱，让所有竞争者都通过第一次查找，再放行提交。
concurrent_resume_test() ->
    Count = 20,
    with_detached(fun(Token, _, #{role := Role}) ->
        Parent = self(),
        ok = sys:suspend(Role),
        Clients = [spawn_link(fun() ->
            case session:resume(Token, fresh()) of
                {ok, 101, _, #{role_pid := Role} = Auth} ->
                    Parent ! {result, self(), ok},
                    receive done ->
                        {ok, #{role_id := 101}} = role:query(Auth),
                        {ok, _} = session:logout(Auth),
                        Parent ! logged_out
                    end;
                {error, Code} -> Parent ! {result, self(), Code}
            end
        end) || _ <- lists:seq(1, Count)],
        try
            await_calls(Role, Count, erlang:monotonic_time(millisecond) + 800)
        after
            sys:resume(Role)
        end,
        Results = [receive {result, C, R} -> {C, R} after 1500 -> error(no_reply) end || C <- Clients],
        [Winner] = [C || {C, ok} <- Results],
        ?assertEqual(Count - 1, length([C || {C, 'INVALID_RESUME_TOKEN'} <- Results])),
        Winner ! done,
        receive logged_out -> ok after 1500 -> error(no_logout) end,
        ?assertEqual(empty_sessions(), sys:get_state(session_mgr))
    end).

await_calls(Pid, Count, Deadline) ->
    {messages, Messages} = process_info(Pid, messages),
    case length([ok || {'$gen_call', _, {attach, _, _, _, _}} <- Messages]) of
        Count -> ok;
        _ ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline),
            erlang:yield(),
            await_calls(Pid, Count, Deadline)
    end.

%% 登录在恢复查找后、提交前生效。先入队的登录必须作废旧凭据。
login_before_resume_commit_test() ->
    with_detached(fun(Token, _, #{role := Role}) ->
        Parent = self(),
        ok = sys:suspend(Role),
        Login = spawn_link(fun() ->
            Ref = bind(101),
            Parent ! {login, self()},
            receive done -> Parent ! {logout, session_mgr:logout(Ref)} end
        end),
        try
            Deadline = erlang:monotonic_time(millisecond) + 800,
            await_calls(Role, 1, Deadline),
            spawn_link(fun() -> Parent ! {resume, session:resume(Token, fresh())} end),
            await_calls(Role, 2, Deadline)
        after
            sys:resume(Role)
        end,
        receive {login, Login} -> ok after 1500 -> error(no_login) end,
        receive {resume, Result} -> ?assertEqual({error, 'INVALID_RESUME_TOKEN'}, Result)
        after 1500 -> error(no_result) end,
        Login ! done,
        receive {logout, ok} -> ok after 1500 -> error(no_logout) end
    end).

%% 不等实际窗口结束，精确模拟查找通过后、角色真正处理时已到截止点。
resume_deadline_during_queue_test() ->
    with_detached(fun(Token, _, #{role := Role}) ->
        Mon = monitor(process, Role),
        Parent = self(),
        ok = sys:suspend(Role),
        try
            spawn_link(fun() -> Parent ! {resume, session:resume(Token, fresh())} end),
            await_calls(Role, 1, erlang:monotonic_time(millisecond) + 800),
            sys:replace_state(session_mgr, fun(#{bindings := #{101 := B}} = S) ->
                S#{bindings := #{101 => B#{resume_until := erlang:monotonic_time(millisecond)}}}
            end)
        after
            sys:resume(Role)
        end,
        receive {resume, Result} -> ?assertEqual({error, 'INVALID_RESUME_TOKEN'}, Result)
        after 1500 -> error(no_result) end,
        receive {'DOWN', Mon, process, Role, normal} -> ok after 1500 -> error(role_alive) end,
        ?assertEqual(empty_sessions(), sys:get_state(session_mgr))
    end).

resume_timeout_keeps_token_test() ->
    with_detached(fun(Token, _, #{role := Role}) ->
        ok = sys:suspend(Role),
        try
            ?assertEqual({error, 'ROLE_UNAVAILABLE'}, session:resume(Token, fresh()))
        after
            sys:resume(Role)
        end,
        {ok, 101, _, Auth} = session:resume(Token, fresh()),
        {ok, _} = session:logout(Auth)
    end).

detached_role_down_test() ->
    with_detached(fun(Token, _, #{role := Role, timer := Timer}) ->
        exit(Role, kill),
        await_empty(session_mgr, erlang:monotonic_time(millisecond) + 1000),
        ?assertEqual(false, erlang:read_timer(Timer)),
        ?assertEqual({error, 'INVALID_RESUME_TOKEN'}, session:resume(Token, fresh())),
        ?assertMatch({ok, #{role_id := 101}}, role_mgr:load(101))
    end).

resume_window_timer_test() ->
    {ok, Roles} = role_mgr:start_link(),
    {ok, Manager} = session_mgr:start_link(60000, 1000),
    {ok, Sup} = role_sup:start_link(),
    try
        Parent = self(),
        ok = role_mgr:ensure_role(101),
        {ok, Pid} = role_sup:start_role(101),
        Mon = monitor(process, Pid),
        spawn_link(fun() -> Parent ! {bound, session_mgr:bind(101, Pid)} end),
        Token = receive {bound, {ok, _, T}} -> T after 1000 -> error(no_binding) end,
        #{expires_at := Expiry, resume_until := Until} =
            await_detached(Manager, 101, erlang:monotonic_time(millisecond) + 1000),
        ?assert(Until < Expiry),
        receive {'DOWN', Mon, process, Pid, normal} -> ok after 2000 -> error(not_released) end,
        ?assert(erlang:monotonic_time(millisecond) >= Until),
        ?assertEqual({error, 'INVALID_RESUME_TOKEN'}, session:resume(Token, fresh())),
        await_empty(Manager, erlang:monotonic_time(millisecond) + 1000)
    after
        stop_services(Roles, Manager, Sup)
    end.

%% 角色提交已成功，连接还没拿到确认就退出。没有交付过的凭据不能进入等待窗口。
unconfirmed_disconnect_test() ->
    {Roles, Manager, Sup} = start_services(),
    try
        ok = role_mgr:ensure_role(101),
        {ok, Role} = role_sup:start_role(101),
        Mon = monitor(process, Role),
        Parent = self(),
        spawn_link(fun() ->
            Intent = {login, crypto:hash(sha256, <<0:256>>)},
            Deadline = erlang:monotonic_time(millisecond) + 1000,
            {ok, _} = role:attach(Role, 101, Intent, Deadline, atomics:new(1, [])),
            Parent ! committed
        end),
        receive committed -> ok after 1500 -> error(no_commit) end,
        receive {'DOWN', Mon, process, Role, normal} -> ok after 1500 -> error(role_alive) end,
        ?assertEqual(empty_sessions(), sys:get_state(Manager))
    after
        stop_services(Roles, Manager, Sup)
    end.
