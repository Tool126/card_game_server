%% 角色记录入口。存储方式由监督树启动时确定，断库期间不得切回内存建角。
-module(role_mgr).
-behaviour(gen_server).

-export([start_link/0, start_link/1, ensure_role/1, load_or_create/1, load/1, update_progress/5, ready/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([role_id/0, data/0, update_result/0]).

-define(CALL_TIMEOUT, 1000).
-define(VALID_ROLE_ID(RoleId), (is_integer(RoleId) andalso RoleId > 0 andalso RoleId =< 16#FFFFFFFFFFFFFFFF)).

-type role_id() :: 1..16#FFFFFFFFFFFFFFFF.
-type data() :: #{
    role_id := role_id(),
    name := binary(),
    level := pos_integer(),
    exp := non_neg_integer(),
    created_at := integer(),
    version := pos_integer()
}.
-type update_result() :: {ok, data()} |
    {error, {version_conflict, data()} | bad_request | commit_unknown | 'ROLE_UNAVAILABLE'}.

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
    access(ensure_role, RoleId, erlang:monotonic_time(millisecond) + ?CALL_TIMEOUT).

-spec load(role_id()) -> {ok, data()} | {error, not_found | 'ROLE_UNAVAILABLE' | bad_request}.
load(RoleId) ->
    access(load, RoleId, erlang:monotonic_time(millisecond) + ?CALL_TIMEOUT).

%% 由角色进程传入原版本和目标值，排队时间也计入请求期限。
-spec update_progress(role_id(), pos_integer(), pos_integer(), non_neg_integer(), integer()) ->
    update_result().
update_progress(Id, Version, Level, Exp, Deadline) when is_integer(Deadline) ->
    access({update_progress, Version, Level, Exp}, Id, Deadline);
update_progress(_, _, _, _, _) ->
    {error, bad_request}.

access(Action, Id, Deadline) ->
    case remaining(Deadline) of
        0 -> {error, 'ROLE_UNAVAILABLE'};
        Time ->
            case request({Action, Id, Deadline}, Time) of
                mysql -> mysql_role(Action, Id, remaining(Deadline));
                Result -> Result
            end
    end.

remaining(Deadline) ->
    max(0, min(?CALL_TIMEOUT, Deadline - erlang:monotonic_time(millisecond))).

%% 由调用方借用连接，不阻塞其他角色的请求。
mysql_role(_, _, 0) -> {error, 'ROLE_UNAVAILABLE'};
mysql_role(load, Id, Time) -> role_db:load(Id, Time);
mysql_role(ensure_role, Id, Time) -> role_db:load_or_create(new_role(Id), Time);
mysql_role({update_progress, Version, Level, Exp}, Id, Time) ->
    role_db:update_progress(Id, Version, Level, Exp, Time).

new_role(RoleId) ->
    #{role_id => RoleId, name => <<"Player", (integer_to_binary(RoleId))/binary>>,
      level => 1, exp => 0, created_at => erlang:system_time(second), version => 1}.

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
        when ?VALID_ROLE_ID(RoleId), is_integer(Deadline), is_pid(Caller), node(Caller) =:= node() ->
    case {valid_action(Action), remaining(Deadline) > 0 andalso is_process_alive(Caller)} of
        {false, _} -> {reply, {error, bad_request}, State};
        {_, false} -> {reply, {error, 'ROLE_UNAVAILABLE'}, State};
        {true, true} when State =:= mysql -> {reply, mysql, State};
        {true, true} -> memory_role(Action, RoleId, State)
    end;
handle_call(_Request, _From, State) ->
    {reply, {error, bad_request}, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(_Message, State) ->
    {noreply, State}.

valid_action(load) -> true;
valid_action(ensure_role) -> true;
valid_action({update_progress, Version, Level, Exp}) ->
    is_integer(Version) andalso Version > 0 andalso Version < 16#FFFFFFFFFFFFFFFF
        andalso is_integer(Level) andalso Level > 0 andalso Level =< 16#FFFFFFFF
        andalso is_integer(Exp) andalso Exp >= 0 andalso Exp =< 16#FFFFFFFFFFFFFFFF;
valid_action(_) -> false.

memory_role(Action, RoleId, Roles) when Action =:= load; Action =:= ensure_role ->
    case maps:find(RoleId, Roles) of
        {ok, Data} -> {reply, {ok, Data}, Roles};
        error when Action =:= load -> {reply, {error, not_found}, Roles};
        error ->
            Data = new_role(RoleId),
            {reply, {ok, Data}, Roles#{RoleId => Data}}
    end;
memory_role({update_progress, Version, Level, Exp}, Id, Roles) ->
    case Roles of
        #{Id := #{version := Version} = Data} ->
            Updated = Data#{level := Level, exp := Exp, version := Version + 1},
            {reply, {ok, Updated}, Roles#{Id := Updated}};
        #{Id := #{version := Next, level := Level, exp := Exp} = Data} when Next =:= Version + 1 ->
            {reply, {ok, Data}, Roles};
        #{Id := Data} ->
            {reply, {error, {version_conflict, Data}}, Roles};
        _ -> {reply, {error, 'ROLE_UNAVAILABLE'}, Roles}
    end.
