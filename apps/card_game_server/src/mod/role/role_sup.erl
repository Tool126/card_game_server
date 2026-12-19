%% 动态子进程以角色 ID 为唯一键，temporary 子进程退出后由 OTP 移除。
-module(role_sup).
-behaviour(supervisor).

-export([start_link/0, start_role/1, start_for_login/1, ready/0]).
-export([init/1]).

-define(START_TIMEOUT, 1000).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    {ok, {#{strategy => one_for_one}, []}}.

-spec start_role(role_mgr:role_id()) ->
    {ok, pid()} | {error, {already_started, pid()} | not_found | 'ROLE_UNAVAILABLE' | bad_request}.
start_role(RoleId) ->
    start_role(RoleId, local).

%% 仅供验证通过的登录路径调用。绑定成功前保留启动定时器。
-spec start_for_login(role_mgr:role_id()) -> {ok, pid()} | {error, 'ROLE_UNAVAILABLE'}.
start_for_login(RoleId) ->
    case start_role(RoleId, login) of
        {ok, Pid} -> {ok, Pid};
        {error, _} -> {error, 'ROLE_UNAVAILABLE'}
    end.

%% 先按 ID 占用唯一的子进程，再由调用方读库。等待启动期间旧进程仍可能提交进度。
start_role(RoleId, Mode) when is_integer(RoleId), RoleId > 0, RoleId =< 16#FFFFFFFFFFFFFFFF ->
    case whereis(?MODULE) of
        undefined -> {error, 'ROLE_UNAVAILABLE'};
        Sup -> start_child(Sup, RoleId, Mode)
    end;
start_role(_, _) ->
    {error, bad_request}.

start_child(Sup, RoleId, Mode) ->
    Ref = make_ref(),
    Deadline = erlang:monotonic_time(millisecond) + ?START_TIMEOUT,
    Start = {role, start_link, [RoleId, {self(), Ref, Deadline}]},
    Child = #{id => RoleId, start => Start, restart => temporary},
    case bounded_call(fun() -> supervisor:start_child(Sup, Child) end, ?START_TIMEOUT) of
        {ok, Pid} when is_pid(Pid) ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> prepare(Pid, RoleId, Mode, Ref);
                false -> {error, 'ROLE_UNAVAILABLE'}
            end;
        {error, {already_started, Pid}} when Mode =:= login ->
            prepare(Pid, RoleId, login, Ref);
        {error, {already_started, Pid}} ->
            {error, {already_started, Pid}};
        _ ->
            {error, 'ROLE_UNAVAILABLE'}
    end.

prepare(Pid, RoleId, Mode, Ref) ->
    case role:prepare(Pid, Ref, Mode, RoleId) of
        ok -> {ok, Pid};
        {error, _} = Error -> Error
    end.

-spec ready() -> boolean().
ready() ->
    %% 只探测一次查找。角色 ID 从 1 开始，查询 0 可以避免遍历全部在线角色。
    bounded_call(fun() -> supervisor:get_childspec(?MODULE, 0) end, 200) =:= {error, not_found}.

%% supervisor 的同步接口默认无限等待。即使发起进程退出，临时进程也有独立期限。
bounded_call(Call, Timeout) ->
    {Pid, Mon} = spawn_monitor(fun() ->
        {ok, Timer} = timer:kill_after(Timeout),
        Result = Call(),
        timer:cancel(Timer),
        exit({result, Result})
    end),
    receive
        {'DOWN', Mon, process, Pid, {result, Result}} -> Result;
        {'DOWN', Mon, process, Pid, _Reason} -> unavailable
    after Timeout ->
        exit(Pid, kill),
        demonitor(Mon, [flush]),
        unavailable
    end.
