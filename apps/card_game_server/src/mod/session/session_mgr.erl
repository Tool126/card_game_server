%% 单节点会话登记，按角色 ID 维护连接归属
-module(session_mgr).
-behaviour(gen_server).

-export([start_link/0, bind/1, logout/1, disconnect/1, ready/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% 同步调用的超时上限。超时后走不可用分支
-define(CALL_TIMEOUT, 1000).

-define(PENDING, 0).
-define(COMMITTED, 1).
-define(CANCELLED, 2).

%% 将角色 ID 绑定到当前连接进程
-spec bind(role_mgr:role_id()) ->
    reference() | {error, bad_request | 'AUTH_UNAVAILABLE' | 'SESSION_UNAVAILABLE'}.
bind(RoleId) ->
    Gate = atomics:new(1, []),
    Deadline = erlang:monotonic_time(millisecond) + ?CALL_TIMEOUT,
    case request({bind, RoleId, Deadline, Gate}, ?CALL_TIMEOUT) of
        {reply, Result} -> Result;
        unavailable ->
            %% 只有取消成功时，才能确定登记未生效，允许在原连接重试。
            case atomics:compare_exchange(Gate, 1, ?PENDING, ?CANCELLED) of
                ok -> {error, 'AUTH_UNAVAILABLE'};
                ?COMMITTED -> {error, 'SESSION_UNAVAILABLE'}
            end
    end.

%% 登出当前绑定的连接
-spec logout(reference()) -> ok | stale | {error, 'SESSION_UNAVAILABLE'}.
logout(Ref) ->
    case request({logout, Ref}, ?CALL_TIMEOUT) of
        {reply, Result} -> Result;
        unavailable -> {error, 'SESSION_UNAVAILABLE'}
    end.

%% 就绪探针
-spec ready() -> boolean().
ready() ->
    request(ready, 200) =:= {reply, ok}.

%% 统一的请求-响应封装
request(Message, Timeout) ->
    ReqId = gen_server:send_request(?MODULE, Message),
    case gen_server:receive_response(ReqId, Timeout) of
        {reply, _} = Reply -> Reply;
        timeout -> unavailable;
        {error, {_Reason, _Server}} -> unavailable
    end.

%% 正常关闭时尽力解绑，异常退出时由 DOWN 兜底
-spec disconnect(reference()) -> ok.
disconnect(Ref) ->
    gen_server:cast(?MODULE, {disconnect, self(), Ref}).

%% 初始状态：
%% bindings: #{RoleId => {Pid, Ref}}
%% monitors: #{Ref => RoleId}
init([]) ->
    {ok, #{bindings => #{}, monitors => #{}}}.

handle_call(ready, _From, State) ->
    {reply, ok, State};
%% 绑定请求
handle_call({bind, RoleId, Deadline, Gate}, {Pid, _}, State)
        when is_integer(RoleId), RoleId > 0, RoleId =< 16#FFFFFFFFFFFFFFFF,
             is_integer(Deadline), is_reference(Gate), is_pid(Pid), node(Pid) =:= node() ->
    case erlang:monotonic_time(millisecond) < Deadline andalso is_process_alive(Pid)
            andalso try_commit(Gate) of
        ok ->
            {Ref, NewState} = register_binding(RoleId, Pid, State),
            {reply, Ref, NewState};
        invalid_gate ->
            {reply, {error, bad_request}, State};
        false ->
            %% 已过期、连接已死
            {reply, {error, 'AUTH_UNAVAILABLE'}, State}
    end;
%% 登出请求
handle_call({logout, Ref}, {Pid, _}, State) when is_reference(Ref) ->
    {Result, NewState} = release(Pid, Ref, State),
    {reply, Result, NewState};
handle_call(_Request, _From, State) ->
    {reply, {error, bad_request}, State}.

%% 连接进程正常关闭时发来的解绑通知
handle_cast({disconnect, Pid, Ref}, State) ->
    {_, NewState} = release(Pid, Ref, State),
    {noreply, NewState};
handle_cast(_Message, State) ->
    {noreply, State}.

%% 连接进程异常退出时由 monitor 产生的 DOWN 兜底解绑
handle_info({'DOWN', Ref, process, Pid, _Reason}, State) ->
    {_, NewState} = release(Pid, Ref, State),
    {noreply, NewState};
handle_info(_Message, State) ->
    {noreply, State}.

try_commit(Gate) ->
    try atomics:compare_exchange(Gate, 1, ?PENDING, ?COMMITTED) of
        ok -> ok;
        _ -> false
    catch
        error:badarg -> invalid_gate
    end.

%% 注册绑定
register_binding(RoleId, Pid, #{bindings := Bindings, monitors := Monitors}) ->
    Ref = monitor(process, Pid),
    Remaining = case maps:find(RoleId, Bindings) of
        {ok, {OldPid, OldRef}} ->
            %% 清除旧 monitor 及邮箱中可能残留的 DOWN，避免后续误触发 release
            demonitor(OldRef, [flush]),
            %% 通知旧连接其绑定已被替换
            OldPid ! {session_replaced, OldRef},
            maps:remove(OldRef, Monitors);
        error ->
            Monitors
    end,
    {Ref, #{bindings => Bindings#{RoleId => {Pid, Ref}}, monitors => Remaining#{Ref => RoleId}}}.

%% 释放绑定
release(Pid, Ref, State = #{bindings := Bindings, monitors := Monitors}) ->
    maybe
        {ok, RoleId} ?= maps:find(Ref, Monitors),
        {ok, {Pid, Ref}} ?= maps:find(RoleId, Bindings),
        demonitor(Ref, [flush]),
        {ok, #{bindings => maps:remove(RoleId, Bindings), monitors => maps:remove(Ref, Monitors)}}
    else
        _ -> {stale, State}
    end.
