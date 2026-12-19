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
        {error, {already_started, Pid}} -> {ok, Pid};
        {error, _} -> {error, 'ROLE_UNAVAILABLE'}
    end.

start_role(RoleId, Mode) ->
    %% 先确定监督进程，避免把重启前读到的数据交给新的监督树。
    case whereis(?MODULE) of
        undefined -> {error, 'ROLE_UNAVAILABLE'};
        Sup ->
            maybe
                {ok, Data} ?= role_data(RoleId, Mode),
                start_child(Sup, Data, Mode)
            end
    end.

role_data(RoleId, local) -> role_mgr:load(RoleId);
role_data(RoleId, login) -> role_mgr:load_or_create(RoleId).

start_child(Sup, #{role_id := RoleId} = Data, Mode) ->
    Ref = make_ref(),
    Deadline = erlang:monotonic_time(millisecond) + ?START_TIMEOUT,
    Start = {role, start_link, [Data, {self(), Ref, Deadline}]},
    Child = #{id => RoleId, start => Start, restart => temporary},
    case bounded_call(fun() -> supervisor:start_child(Sup, Child) end, ?START_TIMEOUT) of
        {ok, Pid} when is_pid(Pid) ->
            %% 调用方可能在等待结果时被挂起，不能确认已经超时的启动。
            case erlang:monotonic_time(millisecond) < Deadline andalso is_process_alive(Pid) of
                true ->
                    case Mode of
                        local -> Pid ! {started, Ref};
                        login -> ok
                    end,
                    {ok, Pid};
                false -> {error, 'ROLE_UNAVAILABLE'}
            end;
        {error, {already_started, Pid}} ->
            {error, {already_started, Pid}};
        _ ->
            {error, 'ROLE_UNAVAILABLE'}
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
