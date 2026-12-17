%% 单节点账号登记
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

%% 绑定一个账号到当前连接进程
-spec bind(1..16#FFFFFFFFFFFFFFFF) ->
    reference() | {error, bad_request | 'AUTH_UNAVAILABLE' | 'SESSION_UNAVAILABLE'}.
bind(AccountId) ->
    Gate = atomics:new(1, []),
    Deadline = erlang:monotonic_time(millisecond) + ?CALL_TIMEOUT,
    case request({bind, AccountId, Deadline, Gate}, ?CALL_TIMEOUT) of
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
    Id = gen_server:send_request(?MODULE, Message),
    case gen_server:receive_response(Id, Timeout) of
        {reply, _} = Reply -> Reply;
        timeout -> unavailable;
        {error, {_Reason, _Server}} -> unavailable
    end.

%% 正常关闭时尽力解绑，异常退出时由 DOWN 兜底
-spec disconnect(reference()) -> ok.
disconnect(Ref) ->
    gen_server:cast(?MODULE, {disconnect, self(), Ref}).

%% 初始状态：
%% accounts: #{AccountId => {Pid, Ref}}
%% monitors: #{Ref => AccountId}
init([]) ->
    {ok, #{accounts => #{}, monitors => #{}}}.

handle_call(ready, _From, State) ->
    {reply, ok, State};
%% 绑定请求
handle_call({bind, Id, Deadline, Gate}, {Pid, _}, State)
        when is_integer(Id), Id > 0, Id =< 16#FFFFFFFFFFFFFFFF,
             is_integer(Deadline), is_reference(Gate), is_pid(Pid), node(Pid) =:= node() ->
    case erlang:monotonic_time(millisecond) < Deadline andalso is_process_alive(Pid)
            andalso try_commit(Gate) of
        ok ->
            {Ref, NewState} = register_binding(Id, Pid, State),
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
register_binding(Id, Pid, #{accounts := Accounts, monitors := Monitors}) ->
    Ref = monitor(process, Pid),
    Remaining = case maps:find(Id, Accounts) of
        {ok, {OldPid, OldRef}} ->
            %% 清除旧 monitor 及邮箱中可能残留的 DOWN，避免后续误触发 release
            demonitor(OldRef, [flush]),
            %% 通知旧连接其绑定已被替换
            OldPid ! {session_replaced, OldRef},
            maps:remove(OldRef, Monitors);
        error ->
            Monitors
    end,
    {Ref, #{accounts => Accounts#{Id => {Pid, Ref}}, monitors => Remaining#{Ref => Id}}}.

%% 释放绑定
release(Pid, Ref, State = #{accounts := Accounts, monitors := Monitors}) ->
    maybe
        {ok, Id} ?= maps:find(Ref, Monitors),
        {ok, {Pid, Ref}} ?= maps:find(Id, Accounts),
        demonitor(Ref, [flush]),
        {ok, #{accounts => maps:remove(Id, Accounts), monitors => maps:remove(Ref, Monitors)}}
    else
        _ -> {stale, State}
    end.
