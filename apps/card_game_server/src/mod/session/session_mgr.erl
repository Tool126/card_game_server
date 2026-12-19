%% 单节点会话登记。角色进程串行发起交接，管理器不反向同步调用角色。
-module(session_mgr).
-behaviour(gen_server).

-export([start_link/1, bind/2, claim/4, logout/1, disconnect/1, ready/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(CALL_TIMEOUT, 1000).
-define(PENDING, 0).
-define(CLAIMING, 1).
-define(COMMITTED, 2).
-define(CANCELLED, 3).

start_link(Lifetime) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Lifetime, []).

%% 在连接进程执行。排队、角色确认和管理器登记共享一个截止时间。
-spec bind(role_mgr:role_id(), pid()) -> {ok, reference()} | {error, common_pb:'ErrorCode'() | bad_request}.
bind(RoleId, RolePid) when is_integer(RoleId), RoleId > 0, RoleId =< 16#FFFFFFFFFFFFFFFF,
                           is_pid(RolePid), node(RolePid) =:= node() ->
    Gate = atomics:new(1, []),
    Deadline = erlang:monotonic_time(millisecond) + ?CALL_TIMEOUT,
    case role:attach(RolePid, RoleId, Deadline, Gate) of
        {error, 'ROLE_UNAVAILABLE'} ->
            case cancel(Gate) of
                {error, 'SESSION_UNAVAILABLE'} = Error ->
                    %% 登记已生效但连接没收到确认，只撤销这一次交接。
                    RolePid ! {cancel_binding, Gate},
                    Error;
                Error -> Error
            end;
        Result -> Result
    end;
bind(_, _) ->
    {error, bad_request}.

%% 仅由角色进程调用。管理器从 From 取得角色 PID，连接 PID 来自角色收到的调用。
-spec claim(role_mgr:role_id(), pid(), integer(), reference()) ->
    {ok, reference(), integer()} | {error, common_pb:'ErrorCode'() | bad_request}.
claim(RoleId, Conn, Deadline, Gate) ->
    case transition(Gate, ?PENDING, ?CLAIMING) of
        ok ->
            Timeout = min(?CALL_TIMEOUT, max(0, Deadline - erlang:monotonic_time(millisecond))),
            case request({claim, RoleId, Conn, Deadline, Gate}, Timeout) of
                {reply, Result} -> Result;
                unavailable -> cancel(Gate)
            end;
        invalid_gate -> {error, bad_request};
        _ -> {error, 'ROLE_UNAVAILABLE'}
    end.

%% 取消与提交只能有一方成功。区分角色还没响应、登记未提交和提交结果不确定。
cancel(Gate) ->
    case transition(Gate, ?PENDING, ?CANCELLED) of
        ok -> {error, 'ROLE_UNAVAILABLE'};
        _ ->
            case transition(Gate, ?CLAIMING, ?CANCELLED) of
                ?COMMITTED -> {error, 'SESSION_UNAVAILABLE'};
                _ -> {error, 'AUTH_UNAVAILABLE'}
            end
    end.

transition(Gate, From, To) ->
    try atomics:compare_exchange(Gate, 1, From, To)
    catch
        error:badarg -> invalid_gate
    end.

-spec logout(reference()) -> ok | stale | {error, 'SESSION_UNAVAILABLE'}.
logout(Ref) ->
    case request({logout, Ref}, ?CALL_TIMEOUT) of
        {reply, Result} -> Result;
        unavailable -> {error, 'SESSION_UNAVAILABLE'}
    end.

-spec ready() -> boolean().
ready() ->
    request(ready, 200) =:= {reply, ok}.

request(Message, Timeout) ->
    ReqId = gen_server:send_request(?MODULE, Message),
    case gen_server:receive_response(ReqId, Timeout) of
        {reply, _} = Reply -> Reply;
        timeout -> unavailable;
        {error, {_Reason, _Server}} -> unavailable
    end.

%% 正常关闭时尽力解绑，异常退出时由 DOWN 兜底。
-spec disconnect(reference()) -> ok.
disconnect(Ref) ->
    gen_server:cast(?MODULE, {disconnect, self(), Ref}).

%% 每份绑定有两个监控引用。连接监控引用同时作为本次绑定标识。
init(Lifetime) when is_integer(Lifetime), Lifetime > 0 ->
    {ok, #{lifetime_ms => Lifetime, bindings => #{}, monitors => #{}}}.

handle_call(ready, _From, State) ->
    {reply, ok, State};
handle_call({claim, RoleId, Conn, Deadline, Gate}, {RolePid, _}, State)
        when is_integer(RoleId), RoleId > 0, RoleId =< 16#FFFFFFFFFFFFFFFF,
             is_pid(Conn), node(Conn) =:= node(), is_pid(RolePid), node(RolePid) =:= node(),
             is_integer(Deadline), is_reference(Gate) ->
    maybe
        true ?= is_process_alive(Conn) andalso is_process_alive(RolePid),
        {role, init, 1} ?= proc_lib:translate_initial_call(RolePid),
        true ?= erlang:monotonic_time(millisecond) < Deadline,
        ok ?= transition(Gate, ?CLAIMING, ?COMMITTED),
        {Ref, ExpiresAt, NewState} = register_binding(RoleId, Conn, RolePid, State),
        {reply, {ok, Ref, ExpiresAt}, NewState}
    else
        false -> {reply, {error, 'AUTH_UNAVAILABLE'}, State};
        ?CANCELLED -> {reply, {error, 'AUTH_UNAVAILABLE'}, State};
        _ -> {reply, {error, bad_request}, State}
    end;
handle_call({logout, Ref}, {Pid, _}, State) when is_reference(Ref) ->
    {Result, NewState} = release(Pid, Ref, logout, State),
    {reply, Result, NewState};
handle_call(_Request, _From, State) ->
    {reply, {error, bad_request}, State}.

handle_cast({disconnect, Pid, Ref}, State) ->
    {_, NewState} = release(Pid, Ref, disconnect, State),
    {noreply, NewState};
handle_cast(_Message, State) ->
    {noreply, State}.

handle_info({'DOWN', Mon, process, Pid, _}, #{bindings := Bindings, monitors := Mons} = State) ->
    case maps:find(Mon, Mons) of
        {ok, RoleId} ->
            case maps:get(RoleId, Bindings) of
                #{role := Pid, role_mon := Mon} = Binding ->
                    {noreply, revoke(RoleId, Binding, role_down, State)};
                #{conn := Pid, ref := Mon} = Binding ->
                    {noreply, revoke(RoleId, Binding, disconnect, State)};
                _ -> {noreply, State}
            end;
        error ->
            {noreply, State}
    end;
handle_info({timeout, Timer, {expire, RoleId, Ref}}, #{bindings := Bindings} = State) ->
    %% 取消定时器时消息可能已在邮箱中，必须同时匹配本次绑定和计时引用。
    maybe
        {ok, #{ref := Ref, timer := Timer} = Binding} ?= maps:find(RoleId, Bindings),
        true ?= expired(Binding),
        {noreply, revoke(RoleId, Binding, session_expired, State)}
    else
        _ -> {noreply, State}
    end;
handle_info(_Message, State) ->
    {noreply, State}.

register_binding(RoleId, Conn, RolePid, #{lifetime_ms := Lifetime, bindings := Old} = State) ->
    Clean = case maps:find(RoleId, Old) of
        {ok, Previous} ->
            Reason = replacement_reason(Previous, RolePid),
            revoke(RoleId, Previous, Reason, State);
        error -> State
    end,
    #{bindings := Bindings, monitors := Mons} = Clean,
    Ref = monitor(process, Conn),
    RoleMon = monitor(process, RolePid),
    ExpiresAt = erlang:monotonic_time(millisecond) + Lifetime,
    Timer = erlang:start_timer(ExpiresAt, self(), {expire, RoleId, Ref}, [{abs, true}]),
    Binding = #{conn => Conn, ref => Ref, role => RolePid, role_mon => RoleMon,
                expires_at => ExpiresAt, timer => Timer},
    NewState = Clean#{bindings := Bindings#{RoleId => Binding},
                      monitors := Mons#{Ref => RoleId, RoleMon => RoleId}},
    {Ref, ExpiresAt, NewState}.

%% 旧角色的 DOWN 或旧会话的定时消息可能晚于同 ID 的新登录。
replacement_reason(#{role := RolePid} = Binding, RolePid) ->
    case expired(Binding) of
        true -> session_expired;
        false -> session_replaced
    end;
replacement_reason(_, _) ->
    role_down.

expired(#{expires_at := ExpiresAt}) ->
    session:expired(erlang:monotonic_time(millisecond), ExpiresAt).

release(Pid, Ref, Reason, #{bindings := Bindings, monitors := Mons} = State) ->
    maybe
        {ok, RoleId} ?= maps:find(Ref, Mons),
        #{conn := Pid, ref := Ref} = Binding ?= maps:get(RoleId, Bindings),
        case Reason =:= logout andalso expired(Binding) of
            true -> {stale, revoke(RoleId, Binding, session_expired, State)};
            false -> {ok, revoke(RoleId, Binding, Reason, State)}
        end
    else
        _ -> {stale, State}
    end.

%% 先撤销登记、计时器和监控，再异步释放角色、通知连接，不依赖客户端收到推送。
revoke(RoleId, #{ref := Ref, role_mon := RoleMon, timer := Timer, conn := Conn, role := Role},
        Reason, #{bindings := Bindings, monitors := Mons} = State) ->
    NewState = State#{bindings := maps:remove(RoleId, Bindings),
                      monitors := maps:without([Ref, RoleMon], Mons)},
    erlang:cancel_timer(Timer),
    demonitor(Ref, [flush]),
    demonitor(RoleMon, [flush]),
    case Reason of
        session_replaced -> Conn ! {session_replaced, Ref};
        role_down -> Conn ! {role_down, Ref};
        session_expired ->
            Role ! {release, Ref},
            Conn ! {session_expired, Ref};
        logout -> Role ! {release, Ref};
        disconnect -> Role ! {release, Ref}
    end,
    NewState.
