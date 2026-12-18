-module(session_mgr_tests).

-include_lib("eunit/include/eunit.hrl").

role_id_bounds_test() ->
    {ok, Manager} = session_mgr:start_link(),
    try
        Max = 16#FFFFFFFFFFFFFFFF,
        lists:foreach(fun(RoleId) ->
            Ref = session_mgr:bind(RoleId),
            ?assert(is_reference(Ref)),
            ?assertEqual(ok, session_mgr:logout(Ref))
        end, [1, Max]),
        ?assertEqual({error, bad_request}, session_mgr:bind(0)),
        ?assertEqual({error, bad_request}, session_mgr:bind(Max + 1)),
        ?assertEqual(#{bindings => #{}, monitors => #{}}, sys:get_state(Manager))
    after
        gen_server:stop(Manager)
    end.

unexpected_messages_preserve_binding_test() ->
    {ok, Manager} = session_mgr:start_link(),
    try
        Ref = session_mgr:bind(7001),
        Before = sys:get_state(Manager),
        ok = gen_server:cast(Manager, unknown_cast),
        Manager ! unknown_info,
        Deadline = erlang:monotonic_time(millisecond) + 5000,
        lists:foreach(fun(Request) ->
            ?assertEqual({error, bad_request}, gen_server:call(Manager, Request, 1000))
        end, [unknown_call, {logout, invalid}, {bind, 7001, Deadline, make_ref()},
              {bind, 0, Deadline, atomics:new(1, [])}]),
        ?assertEqual(Before, sys:get_state(Manager)),
        ?assertEqual(ok, session_mgr:logout(Ref))
    after
        gen_server:stop(Manager)
    end.

%% 让旧连接故意延后处理顶号通知，直到新连接已拿到成功响应。
takeover_ignores_old_connection_cleanup_test() ->
    {ok, Manager} = session_mgr:start_link(),
    Parent = self(),
    OldRef = session_mgr:bind(7001),
    NewPid = spawn_link(fun() ->
        Ref = session_mgr:bind(7001),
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
        ?assertEqual(#{bindings => #{7001 => {NewPid, NewRef}}, monitors => #{NewRef => 7001}},
            sys:get_state(Manager)),
        NewPid ! logout,
        receive {logout, NewPid, Result} -> ?assertEqual(ok, Result) after 1000 -> error(logout_timeout) end,
        ?assertEqual(#{bindings => #{}, monitors => #{}}, sys:get_state(Manager))
    after
        NewPid ! logout,
        gen_server:stop(Manager)
    end.

%% kill 不执行 terminate/3，只有管理器自己的监控能清理登记。
abnormal_disconnect_test() ->
    {ok, Manager} = session_mgr:start_link(),
    Parent = self(),
    {Pid, Mon} = spawn_monitor(fun() ->
        Parent ! {bound, self(), session_mgr:bind(7002)},
        receive stop -> ok end
    end),
    try
        receive {bound, Pid, _} -> ok after 1000 -> error(bind_timeout) end,
        exit(Pid, kill),
        receive {'DOWN', Mon, process, Pid, killed} -> ok after 1000 -> error(kill_timeout) end,
        await_empty(Manager, erlang:monotonic_time(millisecond) + 1000)
    after
        Pid ! stop,
        gen_server:stop(Manager)
    end.

await_empty(Manager, Deadline) ->
    case sys:get_state(Manager) of
        #{bindings := Bindings, monitors := Monitors}
                when map_size(Bindings) =:= 0, map_size(Monitors) =:= 0 -> ok;
        _ ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline),
            await_empty(Manager, Deadline)
    end.

%% 即使调用方仍然存活，排队期间已超时的请求也不能接管账号。
queued_login_timeout_test_() ->
    {timeout, 8, fun() ->
        {ok, Manager} = session_mgr:start_link(),
        OldRef = session_mgr:bind(101),
        try
            ok = sys:suspend(Manager),
            Result = try session_mgr:bind(101) after sys:resume(Manager) end,
            ?assertEqual({error, 'AUTH_UNAVAILABLE'}, Result),
            ?assertEqual(ok, session_mgr:logout(OldRef)),
            receive {session_replaced, OldRef} -> error(unexpected_takeover) after 0 -> ok end
        after
            gen_server:stop(Manager)
        end
    end}.

%% 管理器收到请求前，发起登录的进程已退出。
dead_caller_test() ->
    {ok, Manager} = session_mgr:start_link(),
    OldRef = session_mgr:bind(101),
    try
        ok = sys:suspend(Manager),
        try
            {Pid, Mon} = spawn_monitor(fun() -> session_mgr:bind(101) end),
            await_queued(Manager, erlang:monotonic_time(millisecond) + 1000),
            exit(Pid, kill),
            receive {'DOWN', Mon, process, Pid, killed} -> ok after 1000 -> error(kill_timeout) end
        after
            sys:resume(Manager)
        end,
        ?assertEqual(ok, session_mgr:logout(OldRef))
    after
        gen_server:stop(Manager)
    end.

await_queued(Manager, Deadline) ->
    case process_info(Manager, message_queue_len) of
        {message_queue_len, 0} ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline),
            erlang:yield(),
            await_queued(Manager, Deadline);
        _ -> ok
    end.
