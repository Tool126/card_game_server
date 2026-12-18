%% 单服内存数据。按角色 ID 保存角色数据，在线连接由 session_mgr 管理。
-module(role_mgr).
-behaviour(gen_server).

-export([start_link/0, ensure_role/1, load/1, ready/0]).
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
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% 仅在登录验证通过后调用。重复登录直接复用已有角色，读取接口不会隐式建角。
-spec ensure_role(role_id()) -> ok | {error, 'ROLE_UNAVAILABLE' | bad_request}.
ensure_role(RoleId) ->
    Deadline = erlang:monotonic_time(millisecond) + ?CALL_TIMEOUT,
    request({ensure_role, RoleId, Deadline}, ?CALL_TIMEOUT).

-spec load(role_id()) -> {ok, data()} | {error, not_found | 'ROLE_UNAVAILABLE' | bad_request}.
load(RoleId) ->
    request({load, RoleId}, ?CALL_TIMEOUT).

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

init([]) ->
    {ok, #{}}.

handle_call(ready, _From, Roles) ->
    {reply, ok, Roles};
handle_call({ensure_role, RoleId, Deadline}, {Caller, _}, Roles)
        when ?VALID_ROLE_ID(RoleId), is_integer(Deadline), is_pid(Caller), node(Caller) =:= node() ->
    %% 查重与写入在同一次回调中完成，丢弃排队期间已过期或发起进程已退出的请求。
    case erlang:monotonic_time(millisecond) < Deadline andalso is_process_alive(Caller) of
        false ->
            {reply, {error, 'ROLE_UNAVAILABLE'}, Roles};
        true when is_map_key(RoleId, Roles) ->
            {reply, ok, Roles};
        true ->
            Data = #{role_id => RoleId, name => <<"Player", (integer_to_binary(RoleId))/binary>>,
                level => 1, exp => 0, created_at => erlang:system_time(second)},
            {reply, ok, Roles#{RoleId => Data}}
    end;
handle_call({load, RoleId}, _From, Roles) when ?VALID_ROLE_ID(RoleId) ->
    case maps:find(RoleId, Roles) of
        {ok, Data} -> {reply, {ok, Data}, Roles};
        error -> {reply, {error, not_found}, Roles}
    end;
handle_call(_Request, _From, Roles) ->
    {reply, {error, bad_request}, Roles}.

handle_cast(_Message, Roles) ->
    {noreply, Roles}.

handle_info(_Message, Roles) ->
    {noreply, Roles}.
