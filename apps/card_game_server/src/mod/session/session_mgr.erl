%% 单节点会话登记。角色进程串行发起交接，管理器不反向同步调用角色。
-module(session_mgr).
-behaviour(gen_server).

-export([start_link/2, bind/2, resume/1, claim/5, active/1, logout/1, disconnect/1, ready/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([intent/0]).

-define(CALL_TIMEOUT, 1000).
-define(PENDING, 0).
-define(CLAIMING, 1).
-define(COMMITTED, 2).
-define(CANCELLED, 3).
-define(REVOKED, 4).
-define(CONFIRMED, 5).

%% 只有连接进程接触原始凭据。角色进程和管理器之间只传递摘要。
-type intent() :: {login, binary()} | {resume, binary(), binary()}.

start_link(Lifetime, Window) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, {Lifetime, Window}, []).

-spec bind(role_mgr:role_id(), pid()) ->
    {ok, reference(), binary()} | {error, common_pb:'ErrorCode'() | bad_request}.
bind(RoleId, RolePid) when is_integer(RoleId), RoleId > 0, RoleId =< 16#FFFFFFFFFFFFFFFF,
                           is_pid(RolePid), node(RolePid) =:= node() ->
    attach(RoleId, RolePid, login);
bind(_, _) ->
    {error, bad_request}.

%% 查找只定位当前角色。提交时仍要核对凭据，避免并发恢复或重新登录时重复消费。
-spec resume(binary()) ->
    {ok, role_mgr:role_id(), pid(), reference(), binary()} | {error, common_pb:'ErrorCode'()}.
resume(<<_:256>> = Token) ->
    Hash = crypto:hash(sha256, Token),
    case request({lookup, Hash}, ?CALL_TIMEOUT) of
        {reply, {ok, RoleId, RolePid}} ->
            maybe
                {ok, Ref, NewToken} ?= attach(RoleId, RolePid, {resume, Hash}),
                {ok, RoleId, RolePid, Ref, NewToken}
            end;
        {reply, {error, _} = Error} -> Error;
        unavailable -> {error, 'AUTH_UNAVAILABLE'}
    end;
resume(_) ->
    {error, 'INVALID_RESUME_TOKEN'}.

attach(RoleId, RolePid, Mode) ->
    try crypto:strong_rand_bytes(32) of
        Token ->
            Hash = crypto:hash(sha256, Token),
            Intent = case Mode of
                login -> {login, Hash};
                {resume, OldHash} -> {resume, OldHash, Hash}
            end,
            maybe
                {ok, Ref} ?= attach_role(RoleId, RolePid, Intent),
                {ok, Ref, Token}
            end
    catch
        error:low_entropy -> {error, 'AUTH_UNAVAILABLE'}
    end.

%% 排队、角色确认和管理器登记共享一个截止时间。
attach_role(RoleId, RolePid, Intent) ->
    Gate = atomics:new(1, []),
    Deadline = erlang:monotonic_time(millisecond) + ?CALL_TIMEOUT,
    case role:attach(RolePid, RoleId, Intent, Deadline, Gate) of
        {ok, _} = Result ->
            %% 连接收到角色确认后才允许断线保留。若已被顶号，不能重新激活旧绑定。
            transition(Gate, ?COMMITTED, ?CONFIRMED),
            Result;
        {error, 'ROLE_UNAVAILABLE'} ->
            case cancel(Gate) of
                {error, 'SESSION_UNAVAILABLE'} = Error ->
                    RolePid ! {cancel_binding, Gate},
                    Error;
                Error -> Error
            end;
        Result -> Result
    end.

-spec claim(role_mgr:role_id(), pid(), intent(), integer(), reference()) ->
    {ok, reference(), integer(), pid()} | {error, common_pb:'ErrorCode'() | bad_request}.
claim(RoleId, Conn, Intent, Deadline, Gate) ->
    case transition(Gate, ?PENDING, ?CLAIMING) of
        ok ->
            Timeout = min(?CALL_TIMEOUT, max(0, Deadline - now_ms())),
            case request({claim, RoleId, Conn, Intent, Deadline, Gate}, Timeout) of
                {reply, Result} -> Result;
                unavailable -> cancel(Gate)
            end;
        invalid_gate -> {error, bad_request};
        _ -> {error, 'ROLE_UNAVAILABLE'}
    end.

%% 角色执行排队中的操作时，也能立即看见管理器对本次绑定的撤权。
-spec active(reference()) -> boolean().
active(Gate) ->
    atomics:get(Gate, 1) =:= ?CONFIRMED.

cancel(Gate) ->
    case transition(Gate, ?PENDING, ?CANCELLED) of
        ok -> {error, 'ROLE_UNAVAILABLE'};
        _ ->
            case transition(Gate, ?CLAIMING, ?CANCELLED) of
                ?COMMITTED -> {error, 'SESSION_UNAVAILABLE'};
                ?REVOKED -> {error, 'SESSION_UNAVAILABLE'};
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

%% 主动关闭不保留恢复资格，意外断线仅由连接监控处理。
-spec disconnect(reference()) -> ok.
disconnect(Ref) ->
    gen_server:cast(?MODULE, {disconnect, self(), Ref}).

init({Lifetime, Window}) when is_integer(Lifetime), Lifetime > 0, is_integer(Window), Window > 0 ->
    {ok, #{lifetime_ms => Lifetime, window_ms => Window, bindings => #{}, monitors => #{}, tokens => #{}}}.

handle_call(ready, _From, State) ->
    {reply, ok, State};
handle_call({lookup, <<_:256>> = Hash}, _From, State) ->
    {Result, NewState} = lookup(Hash, State),
    {reply, Result, NewState};
handle_call({claim, RoleId, Conn, Intent, Deadline, Gate}, {RolePid, _}, State)
        when is_integer(RoleId), RoleId > 0, RoleId =< 16#FFFFFFFFFFFFFFFF,
             is_pid(Conn), node(Conn) =:= node(), is_pid(RolePid), node(RolePid) =:= node(),
             is_integer(Deadline), is_reference(Gate) ->
    maybe
        true ?= is_process_alive(Conn) andalso is_process_alive(RolePid),
        {role, init, 1} ?= proc_lib:translate_initial_call(RolePid),
        true ?= now_ms() < Deadline,
        commit(Intent, RoleId, RolePid, Conn, Gate, State)
    else
        false -> {reply, {error, 'AUTH_UNAVAILABLE'}, State};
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
                    {noreply, detach(RoleId, Binding, State)};
                _ -> {noreply, State}
            end;
        error -> {noreply, State}
    end;
handle_info({timeout, Timer, {expire, RoleId, Ref}}, #{bindings := Bindings} = State) ->
    maybe
        {ok, #{ref := Ref, timer := Timer} = Binding} ?= maps:find(RoleId, Bindings),
        true ?= expired(Binding),
        {noreply, revoke(RoleId, Binding, session_expired, State)}
    else
        _ -> {noreply, State}
    end;
handle_info(_Message, State) ->
    {noreply, State}.

%% 在线和待恢复共用摘要索引。只有 detached 可恢复，不允许恢复请求抢占在线连接。
lookup(Hash, #{tokens := Tokens, bindings := Bindings} = State) ->
    case maps:find(Hash, Tokens) of
        error -> {{error, 'INVALID_RESUME_TOKEN'}, State};
        {ok, RoleId} ->
            #{role := Pid, phase := Phase} = Binding = maps:get(RoleId, Bindings),
            case {expired(Binding), is_process_alive(Pid), Phase} of
                {true, _, _} ->
                    {{error, 'INVALID_RESUME_TOKEN'}, revoke(RoleId, Binding, session_expired, State)};
                {_, false, _} ->
                    {{error, 'INVALID_RESUME_TOKEN'}, revoke(RoleId, Binding, role_down, State)};
                {false, true, detached} -> {{ok, RoleId, Pid}, State};
                {false, true, active} -> {{error, 'SESSION_ACTIVE'}, State}
            end
    end.

commit({login, <<_:256>> = Hash}, Id, Pid, Conn, Gate, #{lifetime_ms := Lifetime} = State) ->
    register_binding(Id, Pid, Conn, Gate, Hash, now_ms() + Lifetime, State);
commit({resume, <<_:256>> = Old, <<_:256>> = Hash}, Id, Pid, Conn, Gate, State) ->
    case lookup(Old, State) of
        {{ok, Id, Pid}, #{bindings := #{Id := #{expires_at := ExpiresAt}}}} ->
            register_binding(Id, Pid, Conn, Gate, Hash, ExpiresAt, State);
        {_, NewState} -> {reply, {error, 'INVALID_RESUME_TOKEN'}, NewState}
    end;
commit(_, _, _, _, _, State) ->
    {reply, {error, bad_request}, State}.

register_binding(Id, Pid, Conn, Gate, Hash, ExpiresAt, #{bindings := Old, tokens := Tokens} = State) ->
    maybe
        false ?= maps:is_key(Hash, Tokens),
        ok ?= transition(Gate, ?CLAIMING, ?COMMITTED),
        Clean = case maps:find(Id, Old) of
            {ok, Previous} -> revoke(Id, Previous, replacement_reason(Previous, Pid), State);
            error -> State
        end,
        #{bindings := Bindings, monitors := Mons, tokens := Remaining} = Clean,
        Ref = monitor(process, Conn),
        RoleMon = monitor(process, Pid),
        Timer = start_timer(ExpiresAt, Id, Ref),
        Binding = #{phase => active, conn => Conn, ref => Ref, role => Pid, role_mon => RoleMon,
                    gate => Gate, hash => Hash, expires_at => ExpiresAt, timer => Timer},
        NewState = Clean#{bindings := Bindings#{Id => Binding}, tokens := Remaining#{Hash => Id},
                          monitors := Mons#{Ref => Id, RoleMon => Id}},
        {reply, {ok, Ref, ExpiresAt, self()}, NewState}
    else
        true -> {reply, {error, 'AUTH_UNAVAILABLE'}, State};
        ?CANCELLED -> {reply, {error, 'AUTH_UNAVAILABLE'}, State};
        _ -> {reply, {error, bad_request}, State}
    end.

replacement_reason(#{phase := detached}, _) -> rebind;
replacement_reason(#{role := RolePid} = Binding, RolePid) ->
    case expired(Binding) of
        true -> session_expired;
        false -> session_replaced
    end;
replacement_reason(_, _) -> role_down.

%% 只留下角色监控和摘要，保留绝对期限。每次定时消息都带绑定与定时器双重引用。
detach(Id, #{ref := Ref, role := Pid, expires_at := Expiry, gate := Gate, timer := Timer} = Binding,
        #{window_ms := Window, bindings := Bindings, monitors := Mons} = State) ->
    Now = now_ms(),
    case not active(Gate) orelse session:expired(Now, Expiry) orelse not is_process_alive(Pid) of
        true -> revoke(Id, Binding, disconnect, State);
        false ->
            atomics:put(Gate, 1, ?REVOKED),
            erlang:cancel_timer(Timer),
            Until = min(Expiry, Now + Window),
            Kept = maps:without([conn, gate], Binding),
            Detached = Kept#{phase := detached, resume_until => Until, timer := start_timer(Until, Id, Ref)},
            Pid ! {detach, Ref},
            State#{bindings := Bindings#{Id := Detached}, monitors := maps:remove(Ref, Mons)}
    end.

now_ms() -> erlang:monotonic_time(millisecond).

start_timer(At, Id, Ref) ->
    erlang:start_timer(At, self(), {expire, Id, Ref}, [{abs, true}]).

expired(#{resume_until := Until, expires_at := At}) ->
    session:expired(now_ms(), min(Until, At));
expired(#{expires_at := At}) ->
    session:expired(now_ms(), At).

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

revoke(Id, #{ref := Ref, role_mon := RoleMon, timer := Timer, hash := Hash} = Binding,
        Reason, #{bindings := Bindings, monitors := Mons, tokens := Tokens} = State) ->
    NewState = State#{bindings := maps:remove(Id, Bindings), tokens := maps:remove(Hash, Tokens),
                      monitors := maps:without([Ref, RoleMon], Mons)},
    erlang:cancel_timer(Timer),
    demonitor(RoleMon, [flush]),
    finish(Binding, Reason),
    NewState.

finish(#{phase := detached}, rebind) -> ok;
finish(#{phase := detached, role := Role, ref := Ref}, _) -> Role ! {release, Ref};
finish(#{conn := Conn, role := Role, gate := Gate, ref := Ref}, Reason) ->
    atomics:put(Gate, 1, ?REVOKED),
    demonitor(Ref, [flush]),
    case Reason of
        session_replaced -> Conn ! {session_replaced, Ref};
        role_down -> Conn ! {role_down, Ref};
        session_expired ->
            Role ! {release, Ref},
            Conn ! {session_expired, Ref};
        logout -> Role ! {release, Ref};
        disconnect -> Role ! {release, Ref}
    end.
