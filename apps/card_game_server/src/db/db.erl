%% 供服内模块使用。SQL 模板和参数分开传递，连接由池独占分配。
-module(db).

-export([config/1, ready/0, query/2, with_connection/2, transaction/2]).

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

-type result() :: ok | {ok, [binary()], [list()]} |
    {error, busy | unavailable | timeout | bad_request | {mysql, integer(), binary()}}.
-define(OPEN, 0).
-define(COMMITTING, 1).
-define(CANCELLED, 2).

-type query_fun() :: fun((iodata(), list()) -> result()).

%% 多条相关语句共用一条连接和一个超时预算。回调内的 Query 只在本次租用期间有效。
%% 每条语句各自提交，禁止把回调当成事务或将 Query 带出回调。
-spec with_connection(fun((query_fun()) -> term()), pos_integer()) -> term().
with_connection(Fun, Timeout) when is_function(Fun, 1), is_integer(Timeout), Timeout > 0 ->
    Deadline = now_ms() + Timeout,
    db_pool:run(fun(Conn) -> Fun(query_fun(Conn, Deadline)) end, Timeout);
with_connection(_, _) ->
    {error, bad_request}.

%% 仅用于事务内的参数化读写。回调返回 {ok, Value} 才提交，驱动不自动重试。
%% 超时与提交可能同时发生。先拿到 Gate 的一方决定是否还能发出 COMMIT。
-spec transaction(fun((query_fun()) -> {ok, term()} | {error, term()}), pos_integer()) ->
    {ok, term()} | {error, term()}.
transaction(Fun, Timeout) when is_function(Fun, 1), is_integer(Timeout), Timeout > 0 ->
    Deadline = now_ms() + Timeout,
    Gate = atomics:new(1, []),
    Result = db_pool:run(fun(Conn) ->
        Work = fun() ->
            Result = Fun(query_fun(Conn, Deadline)),
            finish_transaction(Result, Gate, Deadline)
        end,
        case mysql:transaction(Conn, Work, 0) of
            {atomic, Value} -> {ok, Value};
            {aborted, {throw, {rollback, Reason}}} -> {error, Reason};
            {aborted, _} -> {error, unavailable}
        end
    end, Timeout),
    case Result of
        {ok, _} -> Result;
        {error, _} ->
            case atomics:compare_exchange(Gate, 1, ?OPEN, ?CANCELLED) of
                ?COMMITTING -> {error, commit_unknown};
                ok -> Result
            end
    end;
transaction(_, _) ->
    {error, bad_request}.

finish_transaction({ok, Value}, Gate, Deadline) ->
    case now_ms() < Deadline andalso atomics:compare_exchange(Gate, 1, ?OPEN, ?COMMITTING) =:= ok of
        true -> Value;
        false -> throw({rollback, timeout})
    end;
finish_transaction({error, Reason}, _, _) ->
    throw({rollback, Reason});
finish_transaction(_, _, _) ->
    throw({rollback, bad_request}).

query_fun(Conn, Deadline) ->
    Owner = self(),
    fun
        (Sql, Params) when self() =:= Owner, is_list(Params) ->
            case now_ms() < Deadline of
                true -> execute(Conn, template(Sql), Params);
                false -> {error, timeout}
            end;
        (_, _) -> {error, bad_request}
    end.

now_ms() ->
    erlang:monotonic_time(millisecond).

%% 单条参数化语句。超时或连接断开时，调用方不能推断写操作没有提交。
-spec query(iodata(), list()) -> result().
query(Sql, Params) when is_list(Params) ->
    case template(Sql) of
        invalid -> {error, bad_request};
        Template -> db_pool:run(fun(Conn) -> execute(Conn, Template, Params) end, 1000)
    end;
query(_, _) ->
    {error, bad_request}.

template(Sql) ->
    try iolist_to_binary(Sql) of
        <<>> -> invalid;
        Template -> Template
    catch
        error:badarg -> invalid
    end.

execute(_, invalid, _) ->
    {error, bad_request};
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
