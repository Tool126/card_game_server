%% 连接持有自己的会话状态，角色 ID 与连接的绑定由 session_mgr 统一管理。
-module(session).

-export([connected/1, login/2, resume/2, logout/1, expired/2, matches_binding/2, disconnect/1]).

-define(VERIFY_TIMEOUT, 2000).

-spec connected(map()) -> map().
connected(State) ->
    State#{phase => connected, connected_at => erlang:monotonic_time(millisecond)}.

-type auth_result() :: {ok, role_mgr:role_id(), binary(), map()} | {error, common_pb:'ErrorCode'()}.

-spec login(binary(), map()) -> auth_result().
login(_Ticket, #{phase := connected, transport := ws}) ->
    {error, 'WSS_REQUIRED'};
login(Ticket, #{phase := connected, transport := wss} = State) ->
    maybe
        {ok, RoleId} ?= verify(Ticket),
        %% 角色数据就绪后再绑定，初始化失败不能顶掉已有连接。
        ok ?= role_mgr:ensure_role(RoleId),
        {ok, Pid, Ref, Token} ?= bind(RoleId, true),
        authenticated(RoleId, Pid, Ref, Token, State)
    end;
login(_Ticket, _State) ->
    {error, 'INVALID_STATE'}.

%% 恢复只能使用新连接，不能在已有身份或已经登出的连接上切换角色。
-spec resume(binary(), map()) -> auth_result().
resume(_, #{phase := connected, transport := ws}) ->
    {error, 'WSS_REQUIRED'};
resume(Token, #{phase := connected, transport := wss} = State) when not is_map_key(logged_out, State) ->
    maybe
        {ok, RoleId, Pid, Ref, NewToken} ?= session_mgr:resume(Token),
        authenticated(RoleId, Pid, Ref, NewToken, State)
    end;
resume(_, _) ->
    {error, 'INVALID_STATE'}.

authenticated(RoleId, Pid, Ref, Token, State) ->
    NewState = State#{phase => authenticated, role_id => RoleId, role_pid => Pid, binding_ref => Ref},
    {ok, RoleId, Token, NewState}.

%% 登出后立刻登录时，监督进程可能刚好还在移除旧 PID。只在确认它已退出且未提交时重试一次。
bind(RoleId, Retry) ->
    maybe
        {ok, Pid} ?= role_sup:start_for_login(RoleId),
        case session_mgr:bind(RoleId, Pid) of
            {ok, Ref, Token} -> {ok, Pid, Ref, Token};
            {error, 'ROLE_UNAVAILABLE'} = Error when Retry ->
                case is_process_alive(Pid) of
                    true -> Error;
                    false -> bind(RoleId, false)
                end;
            {error, _} = Error -> Error
        end
    end.

-spec logout(map()) -> {ok, map()} | {error, 'INVALID_STATE' | 'SESSION_UNAVAILABLE'}.
logout(#{phase := authenticated, binding_ref := Ref} = State) ->
    case session_mgr:logout(Ref) of
        ok ->
            NewState = maps:without([role_id, role_pid, binding_ref], State),
            {ok, NewState#{phase := connected, logged_out => true}};
        stale ->
            {error, 'INVALID_STATE'};
        {error, _} = Error -> Error
    end;
logout(_State) ->
    {error, 'INVALID_STATE'}.

%% 管理器和角色在同一节点上使用单调时钟，截止时刻起不再允许操作。
-spec expired(integer(), integer()) -> boolean().
expired(Now, ExpiresAt) ->
    Now >= ExpiresAt.

%% 仅核对当前连接上的通知。执行登出等操作时仍由管理器核验所有权。
-spec matches_binding(reference(), map()) -> boolean().
matches_binding(Ref, #{binding_ref := Ref}) -> true;
matches_binding(_Ref, _State) -> false.

-spec disconnect(map() | undefined) -> ok.
disconnect(#{binding_ref := Ref}) ->
    session_mgr:disconnect(Ref);
disconnect(_State) ->
    ok.

-spec verify(binary()) -> {ok, role_mgr:role_id()} | {error, common_pb:'ErrorCode'()}.
%% 只把凭据交给临时验证进程，管理器仅接收已确认的角色 ID。
verify(Ticket) when is_binary(Ticket), byte_size(Ticket) >= 1, byte_size(Ticket) =< 512 ->
    case application:get_env(card_game_server, ticket_verifier) of
        {ok, Verify} when is_function(Verify, 1) -> verify_with_timeout(Verify, Ticket);
        _ -> {error, 'AUTH_UNAVAILABLE'}
    end;
verify(_) ->
    {error, 'INVALID_TICKET'}.

verify_with_timeout(Verify, Ticket) ->
    {Pid, Mon} = spawn_monitor(fun() ->
        %% 即使连接被强制结束，阻塞的验证器也有独立的存活上限。
        {ok, Timer} = timer:kill_after(?VERIFY_TIMEOUT),
        Result = run_verifier(Verify, Ticket),
        timer:cancel(Timer),
        exit({verified, Result})
    end),
    receive
        {'DOWN', Mon, process, Pid, {verified, Result}} -> Result;
        {'DOWN', Mon, process, Pid, _} ->
            logger:warning("Ticket verifier stopped before returning"),
            {error, 'AUTH_UNAVAILABLE'}
    after ?VERIFY_TIMEOUT ->
        exit(Pid, kill),
        demonitor(Mon, [flush]),
        logger:warning("Ticket verification timed out"),
        {error, 'AUTH_UNAVAILABLE'}
    end.

%% 在外部回调边界隔离异常。异常值和调用参数可能包含凭据，只记录异常类别。
run_verifier(Verify, Ticket) ->
    try Verify(Ticket) of
        {ok, RoleId} when is_integer(RoleId), RoleId > 0, RoleId =< 16#FFFFFFFFFFFFFFFF -> {ok, RoleId};
        {error, invalid_ticket} -> {error, 'INVALID_TICKET'};
        {error, _} -> {error, 'AUTH_UNAVAILABLE'};
        _ ->
            logger:warning("Ticket verifier returned an invalid result"),
            {error, 'AUTH_UNAVAILABLE'}
    catch
        Class:_Reason ->
            logger:error("Ticket verifier failed (~p)", [Class]),
            {error, 'AUTH_UNAVAILABLE'}
    end.
