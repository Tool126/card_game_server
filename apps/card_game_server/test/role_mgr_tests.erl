-module(role_mgr_tests).

-include_lib("eunit/include/eunit.hrl").

-export([storage_contract/0]).

%% 内存版和临时 MySQL 实例共用。初始状态中角色 1 必须不存在。
storage_contract() ->
    ?assertEqual({error, not_found}, role_mgr:load(1)),
    ok = role_mgr:ensure_role(1),
    {ok, Data} = role_mgr:load(1),
    ?assertMatch(#{role_id := 1, name := <<"Player1">>, level := 1, exp := 0}, Data),
    ?assert(is_integer(maps:get(created_at, Data))),
    ?assertEqual(ok, role_mgr:ensure_role(1)),
    ?assertEqual({ok, Data}, role_mgr:load_or_create(1)),
    ?assertEqual({error, bad_request}, role_mgr:ensure_role(0)),
    ?assertEqual({error, bad_request}, role_mgr:ensure_role(1 bsl 64)),
    ?assertEqual({error, bad_request}, role_mgr:load(1.0)),
    ?assertEqual({error, bad_request}, role_mgr:load_or_create(-1)),
    Data.

role_data_test() ->
    {ok, Manager} = role_mgr:start_link(),
    try
        Max = 16#FFFFFFFFFFFFFFFF,
        Data = storage_contract(),
        ok = role_mgr:ensure_role(Max),
        ?assertMatch({ok, #{role_id := Max, name := <<"Player18446744073709551615">>}}, role_mgr:load(Max)),
        ?assertEqual({error, bad_request}, gen_server:call(Manager, unknown)),
        gen_server:cast(Manager, unknown),
        Manager ! unknown,
        ?assertEqual({ok, Data}, role_mgr:load(1)),
        ?assertEqual(2, map_size(sys:get_state(Manager)))
    after
        gen_server:stop(Manager)
    end.

mysql_without_pool_test() ->
    {ok, Manager} = role_mgr:start_link(mysql),
    try
        ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role_mgr:load(101)),
        ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role_mgr:ensure_role(101)),
        ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role_mgr:load_or_create(101)),
        ?assertEqual({error, bad_request}, gen_server:call(Manager, unknown)),
        gen_server:cast(Manager, unknown),
        Manager ! unknown,
        ?assertEqual(mysql, sys:get_state(Manager))
    after
        gen_server:stop(Manager)
    end.

dead_caller_test() ->
    {ok, Manager} = role_mgr:start_link(),
    try
        ok = sys:suspend(Manager),
        try
            {Caller, Mon} = spawn_monitor(fun() ->
                Deadline = erlang:monotonic_time(millisecond) + 5000,
                gen_server:send_request(Manager, {ensure_role, 101, Deadline})
            end),
            receive {'DOWN', Mon, process, Caller, normal} -> ok after 1000 -> error(caller_alive) end
        after
            sys:resume(Manager)
        end,
        ?assertEqual({error, not_found}, role_mgr:load(101))
    after
        gen_server:stop(Manager)
    end.

queued_init_timeout_test() ->
    {ok, Manager} = role_mgr:start_link(),
    try
        ok = sys:suspend(Manager),
        try
            ?assertEqual({error, 'ROLE_UNAVAILABLE'}, role_mgr:ensure_role(101))
        after
            sys:resume(Manager)
        end,
        ?assertEqual({error, not_found}, role_mgr:load(101)),
        ?assertEqual(ok, role_mgr:ensure_role(101))
    after
        gen_server:stop(Manager)
    end.
