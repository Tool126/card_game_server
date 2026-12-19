%% 每个运行中的角色一个进程。由 role_sup 创建，交接与客户端查询在同一邮箱中串行处理。
-module(role).
-behaviour(gen_server).

-export([start_link/2, prepare/4, attach/5, query/1, update_progress/4, get_info/1, stop/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(CALL_TIMEOUT, 1000).

%% 只允许监督进程启动，防止绕过以角色 ID 为键的子进程查重。
-spec start_link(role_mgr:role_id(), {pid(), reference(), integer()}) ->
    {ok, pid()} | {error, term()} | ignore.
start_link(RoleId, {Caller, Ref, Deadline}) ->
    case self() =:= whereis(role_sup) of
        false -> {error, bad_request};
        true ->
            case is_process_alive(Caller) andalso erlang:monotonic_time(millisecond) < Deadline of
                true -> gen_server:start_link(?MODULE, {RoleId, Ref}, []);
                false -> ignore
            end
    end.

%% 不在 supervisor 的启动回调中等待读库。并发登录只采用首份成功加载的资料。
-spec prepare(pid(), reference(), local | login, role_mgr:role_id()) ->
    ok | {error, not_found | 'ROLE_UNAVAILABLE' | bad_request}.
prepare(Pid, Ref, Mode, RoleId) ->
    Result = case Mode of
        local -> role_mgr:load(RoleId);
        login -> role_mgr:load_or_create(RoleId)
    end,
    case {Mode, Result} of
        %% 同一连接随后发送 attach，邮箱顺序保证先加载再绑定。无需在两者之间等待回执。
        {login, {ok, Data}} -> gen_server:cast(Pid, {loaded, Ref, Data});
        _ -> request(Pid, {prepare, Ref, Result})
    end.

-spec attach(pid(), role_mgr:role_id(), session_mgr:intent(), integer(), reference()) ->
    {ok, reference()} | {error, common_pb:'ErrorCode'() | bad_request}.
attach(Pid, RoleId, Intent, Deadline, Gate) ->
    request(Pid, {attach, RoleId, Intent, Deadline, Gate}).

%% 客户端只能查询当前绑定，不能复用不带身份的服内读取接口。
-spec query(map()) -> {ok, role_mgr:data()} | {error, 'INVALID_STATE' | 'ROLE_UNAVAILABLE'}.
query(Auth) ->
    bound_request(Auth, query).

%% 服内业务根据当前版本计算目标进度。重试必须沿用原版本和目标值。
-spec update_progress(map(), pos_integer(), pos_integer(), non_neg_integer()) ->
    {ok, role_mgr:data()} | {error, bad_request | version_conflict | commit_unknown |
                            'INVALID_STATE' | 'ROLE_UNAVAILABLE'}.
update_progress(Auth, Version, Level, Exp) ->
    Deadline = erlang:monotonic_time(millisecond) + ?CALL_TIMEOUT,
    bound_request(Auth, {update_progress, Version, Level, Exp, Deadline}).

bound_request(#{phase := authenticated, role_id := RoleId, role_pid := Pid, binding_ref := Ref}, Action)
        when is_pid(Pid), is_reference(Ref) ->
    request(Pid, {bound, RoleId, Ref, Action});
bound_request(_, _) ->
    {error, 'INVALID_STATE'}.

-spec get_info(pid()) -> {ok, role_mgr:data()} | {error, 'ROLE_UNAVAILABLE'}.
get_info(Pid) ->
    request(Pid, get_info).

%% 只停止未绑定的服内角色。在线角色由管理器携带当前绑定引用释放。
-spec stop(pid()) -> ok | {error, 'ROLE_UNAVAILABLE'}.
stop(Pid) ->
    Deadline = erlang:monotonic_time(millisecond) + ?CALL_TIMEOUT,
    request(Pid, {stop, Deadline}).

%% 发错 PID 时不能向监督进程投递未知调用，也不能直接终止其他 OTP 进程。
request(Pid, Message) when is_pid(Pid), node(Pid) =:= node() ->
    case proc_lib:translate_initial_call(Pid) of
        {?MODULE, init, 1} ->
            ReqId = gen_server:send_request(Pid, Message),
            case gen_server:receive_response(ReqId, ?CALL_TIMEOUT) of
                {reply, Result} -> Result;
                timeout -> {error, 'ROLE_UNAVAILABLE'};
                {error, _} -> unavailable(Pid, Message)
            end;
        _ -> unavailable(Pid, Message)
    end;
request(_Pid, _Message) ->
    {error, 'ROLE_UNAVAILABLE'}.

%% 并发停止同一角色时，已退出也视为成功。
unavailable(Pid, {stop, _}) ->
    case is_process_alive(Pid) of
        false -> ok;
        true -> {error, 'ROLE_UNAVAILABLE'}
    end;
unavailable(_Pid, _Message) ->
    {error, 'ROLE_UNAVAILABLE'}.

init({RoleId, Ref}) ->
    %% 启动成功与调用者拿到 PID 之间仍可能断开，未获确认的进程自行回收。
    Timer = erlang:start_timer(2 * ?CALL_TIMEOUT, self(), start_timeout),
    {ok, #{loading => RoleId, pending => {Ref, Timer}}}.

handle_call({prepare, Ref, {ok, #{role_id := Id} = Data}}, _From,
        #{loading := Id, pending := {Ref, _}} = State) ->
    {reply, ok, loaded(Data, State)};
handle_call({prepare, Ref, {error, _} = Error}, _From, #{loading := _, pending := {Ref, _}} = State) ->
    {stop, normal, Error, State};
handle_call({prepare, _, {error, _} = Error}, _From, State) ->
    {reply, Error, State};

%% 角色确认身份后才提交。等待期间管理器只发异步通知，不会同步回调此进程。
handle_call({attach, RoleId, Intent, Deadline, Gate}, {Conn, _}, #{data := #{role_id := RoleId}} = State)
        when is_integer(Deadline), is_reference(Gate), is_pid(Conn), node(Conn) =:= node() ->
    case session_mgr:claim(RoleId, Conn, Intent, Deadline, Gate) of
        {ok, Ref, ExpiresAt, Manager} ->
            NewState = confirm_start(State),
            Binding = #{conn => Conn, ref => Ref, gate => Gate, expires_at => ExpiresAt, manager => Manager},
            {reply, {ok, Ref}, NewState#{binding => Binding}};
        {error, 'SESSION_UNAVAILABLE'} = Error ->
            {stop, normal, Error, State};
        {error, _} = Error ->
            {reply, Error, State}
    end;
handle_call({attach, _RoleId, _Intent, _Deadline, _Gate}, _From, State) ->
    {reply, {error, 'ROLE_UNAVAILABLE'}, State};
handle_call({bound, RoleId, Ref, Action}, {Conn, _},
        #{binding := #{conn := Conn, ref := Ref, gate := Gate, expires_at := ExpiresAt, manager := Manager},
          data := #{role_id := RoleId}} = State) ->
    %% 管理器异常退出时来不及撤销 Gate，监督树关闭旧连接前也必须拒绝查询。
    case whereis(session_mgr) =:= Manager andalso session_mgr:active(Gate)
            andalso not session:expired(erlang:monotonic_time(millisecond), ExpiresAt) of
        true -> bound_action(Action, State);
        false -> {reply, {error, 'INVALID_STATE'}, State}
    end;
handle_call({bound, _, _, _}, _From, State) ->
    {reply, {error, 'INVALID_STATE'}, State};
handle_call(get_info, _From, #{data := _} = State) ->
    bound_action(query, State);
handle_call({stop, _}, _From, #{binding := _} = State) ->
    {reply, {error, 'ROLE_UNAVAILABLE'}, State};
handle_call({stop, Deadline}, _From, State) when is_integer(Deadline) ->
    %% 排队时调用方可能已超时并继续使用该角色。
    case erlang:monotonic_time(millisecond) < Deadline of
        true -> {stop, normal, ok, State};
        false -> {reply, {error, 'ROLE_UNAVAILABLE'}, State}
    end;
handle_call(_Request, _From, State) ->
    {reply, {error, bad_request}, State}.

%% COMMIT 回执丢失时，旧快照不能再用于查询。下次读取先核对，写入则由版本条件核对。
bound_action(query, #{refresh := true, data := #{role_id := Id}} = State) ->
    case role_mgr:load(Id) of
        {ok, Data} -> {reply, {ok, Data}, confirmed(Data, State)};
        {error, _} -> {reply, {error, 'ROLE_UNAVAILABLE'}, State}
    end;
bound_action(query, #{data := Data} = State) ->
    {reply, {ok, Data}, State};
bound_action({update_progress, Version, Level, Exp, Deadline}, #{data := #{role_id := Id}} = State)
        when is_integer(Deadline) ->
    case role_mgr:update_progress(Id, Version, Level, Exp, Deadline) of
        {ok, Data} -> {reply, {ok, Data}, confirmed(Data, State)};
        {error, {version_conflict, Current}} ->
            {reply, {error, version_conflict}, confirmed(Current, State)};
        {error, commit_unknown} = Error -> {reply, Error, State#{refresh => true}};
        {error, _} = Error -> {reply, Error, State}
    end;
bound_action(_, State) ->
    {reply, {error, bad_request}, State}.

confirmed(Data, State) ->
    maps:remove(refresh, State#{data := Data}).

loaded(Data, State) ->
    (confirm_start(maps:remove(loading, State)))#{data => Data}.

%% 已在线的进程忽略并发登录读到的快照，防止覆盖刚提交的进度。
handle_cast({loaded, Ref, #{role_id := Id} = Data}, #{loading := Id} = State) when is_reference(Ref) ->
    Timer = erlang:start_timer(?CALL_TIMEOUT, self(), start_timeout),
    {noreply, (loaded(Data, State))#{pending => {Ref, Timer}}};
handle_cast(_Message, State) ->
    {noreply, State}.

handle_info({detach, Ref}, #{binding := #{ref := Ref} = Binding} = State) ->
    {noreply, State#{binding := maps:remove(conn, Binding)}};
handle_info({release, Ref}, #{binding := #{ref := Ref}} = State) ->
    {stop, normal, State};
handle_info({cancel_binding, Gate}, #{binding := #{gate := Gate}} = State) ->
    {stop, normal, State};
handle_info({timeout, Timer, start_timeout}, #{pending := {_, Timer}} = State) ->
    {stop, normal, State};
handle_info(_Message, State) ->
    {noreply, State}.

confirm_start(#{pending := {_, Timer}} = State) ->
    erlang:cancel_timer(Timer),
    maps:remove(pending, State);
confirm_start(State) ->
    State.
