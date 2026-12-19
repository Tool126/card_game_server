%% 角色记录入口。存储方式由监督树启动时确定，断库期间不得切回内存建角。
-module(role_mgr).
-behaviour(gen_server).

-export([start_link/0, start_link/1, ensure_role/1, load_or_create/1, load/1, ready/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([role_id/0, data/0]).

-define(CALL_TIMEOUT, 1000).
-define(VALID_ROLE_ID(RoleId), (is_integer(RoleId) andalso RoleId > 0 andalso RoleId =< 16#FFFFFFFFFFFFFFFF)).

-type role_id() :: 1..16#FFFFFFFFFFFFFFFF.
-type data() :: #{
    role_id := role_id(),
    name := binary(),
    level := pos_integer(),
    exp := non_neg_integer(),
    created_at := integer()
}.

start_link() ->
    start_link(memory).

start_link(Storage) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Storage, []).

%% 保留服内初始化接口。登录直接使用返回的记录，避免为同一次登录重复加载。
-spec ensure_role(role_id()) -> ok | {error, 'ROLE_UNAVAILABLE' | bad_request}.
ensure_role(RoleId) ->
    case load_or_create(RoleId) of
        {ok, _} -> ok;
        {error, _} = Error -> Error
    end.

-spec load_or_create(role_id()) -> {ok, data()} | {error, 'ROLE_UNAVAILABLE' | bad_request}.
load_or_create(RoleId) ->
    fetch(ensure_role, RoleId).

-spec load(role_id()) -> {ok, data()} | {error, not_found | 'ROLE_UNAVAILABLE' | bad_request}.
load(RoleId) ->
    fetch(load, RoleId).

fetch(Action, RoleId) ->
    Deadline = erlang:monotonic_time(millisecond) + ?CALL_TIMEOUT,
    case request({Action, RoleId, Deadline}, ?CALL_TIMEOUT) of
        mysql ->
            %% 在调用方借用连接，不阻塞其他角色的请求。池直接监控真正的调用方。
            Left = Deadline - erlang:monotonic_time(millisecond),
            if
                Left =< 0 -> {error, 'ROLE_UNAVAILABLE'};
                Action =:= load -> role_db:load(RoleId, Left);
                true -> role_db:load_or_create(new_role(RoleId), Left)
            end;
        Result -> Result
    end.

new_role(RoleId) ->
    #{role_id => RoleId, name => <<"Player", (integer_to_binary(RoleId))/binary>>,
      level => 1, exp => 0, created_at => erlang:system_time(second)}.

-spec ready() -> boolean().
ready() ->
    request(ready, 200) =:= ok.

request(Message, Timeout) ->
    ReqId = gen_server:send_request(?MODULE, Message),
    case gen_server:receive_response(ReqId, Timeout) of
        {reply, Reply} -> Reply;
        timeout -> {error, 'ROLE_UNAVAILABLE'};
        {error, _} -> {error, 'ROLE_UNAVAILABLE'}
    end.

init(memory) -> {ok, #{}};
init(mysql) -> {ok, mysql}.

handle_call(ready, _From, State) ->
    {reply, ok, State};
handle_call({Action, RoleId, Deadline}, {Caller, _}, State)
        when (Action =:= ensure_role orelse Action =:= load), ?VALID_ROLE_ID(RoleId),
             is_integer(Deadline), is_pid(Caller), node(Caller) =:= node() ->
    case erlang:monotonic_time(millisecond) < Deadline andalso is_process_alive(Caller) of
        false -> {reply, {error, 'ROLE_UNAVAILABLE'}, State};
        true when State =:= mysql -> {reply, mysql, State};
        true -> memory_role(Action, RoleId, State)
    end;
handle_call(_Request, _From, State) ->
    {reply, {error, bad_request}, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(_Message, State) ->
    {noreply, State}.

memory_role(Action, RoleId, Roles) ->
    case maps:find(RoleId, Roles) of
        {ok, Data} -> {reply, {ok, Data}, Roles};
        error when Action =:= load -> {reply, {error, not_found}, Roles};
        error ->
            Data = new_role(RoleId),
            {reply, {ok, Data}, Roles#{RoleId => Data}}
    end.
