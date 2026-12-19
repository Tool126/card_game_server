-module(game_config_tests).

-include_lib("eunit/include/eunit.hrl").

%% 使用应用清单的默认值，每个用例结束后恢复原有应用环境。
transport_test_() ->
    Cases = [
        {"WS needs no certificate", [{transport, ws}],
            fun(Result) -> ?assertMatch({ok, #{transport := ws}}, Result) end},
        {"unsupported transport", [{transport, https}],
            fun(Result) -> ?assertEqual({error, {invalid_config, transport, https}}, Result) end},
        {"missing WSS certificate", [{transport, wss}],
            fun(Result) -> ?assertEqual({error, {invalid_config, tls_certfile, missing_path}}, Result) end},
        {"unreadable WSS certificate", [{transport, wss}, {tls_certfile, "missing/server.crt"}],
            fun(Result) -> ?assertEqual({error, {invalid_config, tls_certfile, enoent}}, Result) end},
        {"invalid WSS certificate", [{transport, wss}, {tls_certfile, ?FILE}],
            fun(Result) -> ?assertEqual({error, {invalid_config, tls_certfile, invalid_pem}}, Result) end}
    ],
    [{Name, ?_test(check_config(Settings, Check))} || {Name, Settings, Check} <- Cases].

check_config(Settings, Check) ->
    App = card_game_server,
    case application:load(App) of
        ok -> ok;
        {error, {already_loaded, App}} -> ok
    end,
    %% 应用环境由测试进程共享。先保存旧值，after 保证断言失败时也能恢复，避免影响下一项测试。
    Keys = lists:usort([tls_certfile, tls_keyfile | proplists:get_keys(Settings)]),
    Saved = [{Key, application:get_env(App, Key)} || Key <- Keys],
    try
        lists:foreach(fun({Key, _}) -> application:unset_env(App, Key) end, Saved),
        lists:foreach(fun({Key, Value}) -> application:set_env(App, Key, Value) end, Settings),
        Check(card_game_server_config:load())
    after
        lists:foreach(fun
            ({Key, undefined}) -> application:unset_env(App, Key);
            ({Key, {ok, Value}}) -> application:set_env(App, Key, Value)
        end, Saved)
    end.

session_default_test() ->
    check_config([], fun(Result) ->
        ?assertMatch({ok, #{session_lifetime_ms := 86400000, session_resume_window_ms := 60000}}, Result)
    end).

config_bounds_test_() ->
    [?_test(check_config([{Key, Value}], fun(Result) ->
        case Valid of
            true -> ?assertMatch({ok, #{Key := Value}}, Result);
            false -> ?assertEqual({error, {invalid_config, Key, Value}}, Result)
        end
    end)) || {Key, Min, Max} <- [
        {websocket_idle_timeout, 1000, 86400000},
        {session_lifetime_ms, 1000, 16#FFFFFFFF},
        {session_resume_window_ms, 1000, 16#FFFFFFFF},
        {websocket_max_message_size, 529, 16777216}
    ], {Value, Valid} <- [{Min-1, false}, {Min, true}, {Max, true},
        {Max+1, false}, {1, false}, {Min * 1.0, false}]].

largest_login_fits_test() ->
    Ticket = binary:copy(<<1>>, 512),
    Body = proto_11_pb:encode_msg(#{ticket => Ticket}, 'Proto_1101.Request'),
    Size = 14 + byte_size(Body),
    check_config([{websocket_max_message_size, Size - 1}], fun(Result) ->
        ?assertEqual({error, {invalid_config, websocket_max_message_size, Size - 1}}, Result)
    end).

mysql_config_test() ->
    Name = "CARD_GAME_DB_PASSWORD",
    Saved = os:getenv(Name),
    Basic = #{user => "game", database => "card_game"},
    try
        true = os:unsetenv(Name),
        check_config([], fun(Result) -> ?assertMatch({ok, #{mysql := disabled}}, Result) end),
        ?assertEqual({error, {invalid_config, mysql, missing_password}}, db:config(Basic)),
        true = os:putenv(Name, "test-only-marker"),
        {ok, Options} = db:config(Basic),
        ?assertEqual(Basic#{host => "127.0.0.1", port => 3306, pool_size => 4}, Options),
        check_config([{mysql, Basic}], fun(Result) ->
            ?assertMatch({ok, #{mysql := Options}}, Result)
        end),
        ?assertMatch({ok, #{pool_size := 32}}, db:config(Basic#{pool_size => 32})),
        lists:foreach(fun({Config, Reason}) ->
            ?assertEqual({error, {invalid_config, mysql, Reason}}, db:config(Config))
        end, [
            {true, expected_map}, {#{}, user}, {#{user => "game"}, database},
            {Basic#{user => ""}, user}, {Basic#{database => <<"game">>}, database},
            {Basic#{host => "bad host"}, host}, {Basic#{port => 0}, port},
            {Basic#{port => 65536}, port}, {Basic#{pool_size => 1.5}, pool_size},
            {Basic#{pool_size => 0}, pool_size}, {Basic#{pool_size => 33}, pool_size},
            {Basic#{password => "test-only-marker"}, unknown_option}
        ])
    after
        case Saved of
            false -> os:unsetenv(Name);
            _ -> os:putenv(Name, Saved)
        end
    end.

mysql_disabled_test() ->
    ?assertNot(db:ready()),
    ?assertEqual({error, unavailable}, db:query(<<"SELECT 1">>, [])),
    ?assertEqual({error, bad_request}, db:query(<<>>, [])),
    ?assertEqual({error, bad_request}, db:query([bad_sql], [])),
    ?assertEqual({error, bad_request}, db:query(<<"SELECT ?">>, bad_params)).
