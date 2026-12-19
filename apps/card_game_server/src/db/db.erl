%% 供服内模块使用。SQL 模板和参数分开传递，连接由池独占分配。
-module(db).

-export([config/1, ready/0, query/2]).

-spec config(term()) -> {ok, disabled | map()} | {error, {invalid_config, mysql, atom()}}.
config(disabled) ->
    {ok, disabled};
config(Settings) when is_map(Settings) ->
    Defaults = #{host => "127.0.0.1", port => 3306, pool_size => 4},
    Options = maps:merge(Defaults, Settings),
    %% 不回显配置内容，也不把密码放入监督进程的子进程启动参数。
    Checks = [
        {unknown_option, maps:without([host, port, user, database, pool_size], Settings) =:= #{}},
        {host, valid_string(maps:get(host, Options))},
        {port, in_range(maps:get(port, Options), 65535)},
        {user, valid_string(maps:get(user, Options, []))},
        {database, valid_string(maps:get(database, Options, []))},
        {pool_size, in_range(maps:get(pool_size, Options), 32)},
        {missing_password, os:getenv("CARD_GAME_DB_PASSWORD", "") =/= ""}
    ],
    case [Key || {Key, false} <- Checks] of
        [] -> {ok, Options};
        [Reason | _] -> {error, {invalid_config, mysql, Reason}}
    end;
config(_) ->
    {error, {invalid_config, mysql, expected_map}}.

valid_string(Value) ->
    is_list(Value) andalso Value =/= [] andalso io_lib:printable_latin1_list(Value)
        andalso lists:all(fun(C) -> C > 32 andalso C < 127 end, Value).

in_range(Value, Max) ->
    is_integer(Value) andalso Value > 0 andalso Value =< Max.

%% 实际访问版本记录和角色表。空库、缺表、版本不匹配或连接耗尽均不可就绪。
-spec ready() -> boolean().
ready() ->
    Probe = <<"SELECT (SELECT MAX(version) FROM schema_migrations), COUNT(*) "
              "FROM roles WHERE role_id = 0">>,
    case db_pool:run(fun(Conn) -> mysql:query(Conn, Probe) end, 200) of
        {ok, _, [[1, 0]]} -> true;
        _ -> false
    end.

%% 单条参数化语句。超时或连接断开时，调用方不能推断写操作没有提交。
-spec query(iodata(), list()) ->
    ok | {ok, [binary()], [list()]} |
    {error, busy | unavailable | timeout | bad_request | {mysql, integer(), binary()}}.
query(Sql, Params) when (is_binary(Sql) orelse is_list(Sql)), is_list(Params) ->
    try iolist_to_binary(Sql) of
        <<>> -> {error, bad_request};
        Template -> db_pool:run(fun(Conn) -> execute(Conn, Template, Params) end, 1000)
    catch
        error:badarg -> {error, bad_request}
    end;
query(_, _) ->
    {error, bad_request}.

execute(Conn, Sql, Params) ->
    %% reset_connection 会清除服务端预处理语句，不能复用驱动的自动语句缓存。
    Result = case mysql:prepare(Conn, Sql) of
        {ok, Statement} ->
            try mysql:execute(Conn, Statement, Params)
            catch error:badarg -> {error, bad_request}
            after ok = mysql:unprepare(Conn, Statement)
            end;
        {error, _} = Error -> Error
    end,
    case Result of
        {error, {Code, SqlState, _Detail}} -> {error, {mysql, Code, SqlState}};
        _ -> Result
    end.
