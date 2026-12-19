-module(role_tests).

-include_lib("eunit/include/eunit.hrl").

role_lifecycle_test() ->
    with_roles(fun() ->
        ?assertEqual({error, not_found}, role_sup:start_role(101)),
        ok = role_mgr:ensure_role(101),
        ?assertEqual([], supervisor:which_children(role_sup)),
        {ok, Data} = role_mgr:load(101),
        ?assertEqual({error, bad_request}, role:start_link(101, {self(), make_ref(), 0})),
        {ok, Pid} = role_sup:start_role(101),
        ?assertMatch({ok, #{restart := temporary}}, supervisor:get_childspec(role_sup, 101)),
        ?assertEqual({error, bad_request}, gen_server:call(Pid, unknown)),
        gen_server:cast(Pid, unknown),
        Pid ! unknown,
        ?assertEqual({ok, Data}, role:get_info(Pid)),
        ?assertEqual(ok, role:stop(Pid)),
        ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role:get_info(Pid)),
        await_removed(101),
        {ok, Next} = role_sup:start_role(101),
        ?assertNotEqual(Pid, Next),
        ?assertEqual(ok, role:stop(Pid)),
        ?assertEqual({ok, Data}, role:get_info(Next))
    end).

wrong_target_test() ->
    with_roles(fun() ->
        ok = role_mgr:ensure_role(101),
        lists:foreach(fun(Pid) ->
            ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role:get_info(Pid)),
            ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role:stop(Pid)),
            ?assert(is_process_alive(Pid))
        end, [whereis(role_mgr), whereis(role_sup)]),
        ?assertMatch({ok, #{role_id := 101}}, role_mgr:load(101))
    end).

queued_stop_timeout_test() ->
    with_roles(fun() ->
        ok = role_mgr:ensure_role(101),
        {ok, Pid} = role_sup:start_role(101),
        ok = sys:suspend(Pid),
        try
            ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role:stop(Pid))
        after
            sys:resume(Pid)
        end,
        ?assertMatch({ok, #{role_id := 101}}, role:get_info(Pid))
    end).

concurrent_start_test() ->
    with_roles(fun() ->
        ok = role_mgr:ensure_role(101),
        Parent = self(),
        Workers = [spawn_link(fun() ->
            receive start -> Parent ! {self(), role_sup:start_role(101)} end
        end) || _ <- lists:seq(1, 24)],
        [W ! start || W <- Workers],
        Results = [receive {W, R} -> R after 2000 -> error(start_timeout) end || W <- Workers],
        [{101, Pid, worker, [role]}] = supervisor:which_children(role_sup),
        ?assertEqual(1, length([ok || {ok, _} <- Results])),
        ?assertEqual(23, length([ok || R <- Results, R =:= {error, {already_started, Pid}}])),
        ?assertMatch({ok, #{role_id := 101}}, role:get_info(Pid))
    end).

crash_isolation_test() ->
    with_roles(fun() ->
        ok = role_mgr:ensure_role(101),
        ok = role_mgr:ensure_role(102),
        {ok, A} = role_sup:start_role(101),
        {ok, B} = role_sup:start_role(102),
        Ref = monitor(process, A),
        exit(A, kill),
        receive {'DOWN', Ref, process, A, killed} -> ok after 1000 -> error(role_alive) end,
        await_removed(101),
        ?assertEqual([{102, B, worker, [role]}], supervisor:which_children(role_sup)),
        ?assertMatch({ok, #{role_id := 102}}, role:get_info(B)),
        {ok, NewA} = role_sup:start_role(101),
        ?assertNotEqual(A, NewA),
        ?assertEqual(role_mgr:load(101), role:get_info(NewA))
    end).

unconfirmed_role_is_reaped_test() ->
    with_roles(fun() ->
        ok = role_mgr:ensure_role(101),
        Deadline = erlang:monotonic_time(millisecond) + 1000,
        Start = {role, start_link, [101, {self(), make_ref(), Deadline}]},
        {ok, Pid} = supervisor:start_child(role_sup, #{id => 101, start => Start, restart => temporary}),
        Ref = monitor(process, Pid),
        ?assertEqual({error, bad_request}, role:prepare(Pid, make_ref(), local, 101)),
        ok = role:prepare(Pid, make_ref(), login, 101),
        receive {'DOWN', Ref, process, Pid, normal} -> ok after 2000 -> error(role_alive) end,
        await_removed(101)
    end).

%% 模拟旧角色在新的启动请求排队期间提交进度。新进程必须读到新版本。
queued_start_reads_latest_test() ->
    with_roles(fun() ->
        ok = role_mgr:ensure_role(101),
        Sup = whereis(role_sup),
        Parent = self(),
        ok = sys:suspend(Sup),
        try
            spawn_link(fun() -> Parent ! {started, role_sup:start_role(101)} end),
            Deadline = erlang:monotonic_time(millisecond) + 1000,
            await_request(Sup, Deadline),
            {ok, #{version := 2}} = role_mgr:update_progress(101, 1, 7, 42, Deadline)
        after
            sys:resume(Sup)
        end,
        receive
            {started, {ok, Pid}} -> ?assertEqual(role_mgr:load(101), role:get_info(Pid))
        after 1500 -> error(no_start)
        end
    end).

queued_start_timeout_test() ->
    with_roles(fun() ->
        ok = role_mgr:ensure_role(101),
        ok = sys:suspend(role_sup),
        try
            ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role_sup:start_role(101))
        after
            sys:resume(role_sup)
        end,
        ?assertEqual([], supervisor:which_children(role_sup))
    end).

dead_starter_test() ->
    with_roles(fun() ->
        ok = role_mgr:ensure_role(101),
        Sup = whereis(role_sup),
        ok = sys:suspend(Sup),
        try
            {Starter, Ref} = spawn_monitor(fun() -> role_sup:start_role(101) end),
            await_request(Sup, erlang:monotonic_time(millisecond) + 1000),
            exit(Starter, kill),
            receive {'DOWN', Ref, process, Starter, killed} -> ok after 1000 -> error(starter_alive) end
        after
            sys:resume(Sup)
        end,
        ?assertEqual([], supervisor:which_children(Sup))
    end).

await_request(Sup, Deadline) ->
    case process_info(Sup, message_queue_len) of
        {message_queue_len, 0} ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline),
            erlang:yield(),
            await_request(Sup, Deadline);
        _ -> ok
    end.

unavailable_services_test() ->
    ?assertEqual(false, role_sup:ready()),
    ?assertEqual(false, role_mgr:ready()),
    ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role_sup:start_role(101)),
    {ok, Sup} = role_sup:start_link(),
    try
        ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role_sup:start_role(101)),
        ?assertEqual([], supervisor:which_children(Sup))
    after
        gen_server:stop(Sup)
    end.

await_removed(RoleId) ->
    await_removed(RoleId, erlang:monotonic_time(millisecond) + 1000).

await_removed(RoleId, Deadline) ->
    case supervisor:get_childspec(role_sup, RoleId) of
        {error, not_found} -> ok;
        {ok, _} ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline),
            erlang:yield(),
            await_removed(RoleId, Deadline)
    end.

with_roles(Test) ->
    {ok, Manager} = role_mgr:start_link(),
    try
        {ok, Sup} = role_sup:start_link(),
        try Test()
        after gen_server:stop(Sup)
        end
    after
        gen_server:stop(Manager)
    end.
