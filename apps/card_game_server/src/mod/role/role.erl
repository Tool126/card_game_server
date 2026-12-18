%% 每个运行中的角色一个进程。由 role_sup 创建，当前只提供服内读取和停止接口。
-module(role).
-behaviour(gen_server).

-export([start_link/2, get_info/1, stop/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(CALL_TIMEOUT, 1000).

%% 只允许监督进程启动，防止绕过以角色 ID 为键的子进程查重。
-spec start_link(role_mgr:data(), {pid(), reference(), integer()}) ->
    {ok, pid()} | {error, term()} | ignore.
start_link(Data, {Caller, Ref, Deadline}) ->
    case self() =:= whereis(role_sup) of
        false -> {error, bad_request};
        true ->
            case is_process_alive(Caller) andalso erlang:monotonic_time(millisecond) < Deadline of
                true -> gen_server:start_link(?MODULE, {Data, Ref}, []);
                false -> ignore
            end
    end.

-spec get_info(pid()) -> {ok, role_mgr:data()} | {error, 'ROLE_UNAVAILABLE'}.
get_info(Pid) ->
    request(Pid, get_info).

%% 按 PID 停止，防止旧请求误停同账号后续创建的进程。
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

init({Data, Ref}) ->
    %% 启动成功与调用者拿到 PID 之间仍可能断开，未获确认的进程自行回收。
    Timer = erlang:start_timer(?CALL_TIMEOUT, self(), start_timeout),
    {ok, #{data => Data, pending => {Ref, Timer}}}.

handle_call(get_info, _From, #{data := Data} = State) ->
    {reply, {ok, Data}, State};
handle_call({stop, Deadline}, _From, State) when is_integer(Deadline) ->
    %% 排队时调用方可能已超时并继续使用该角色。
    case erlang:monotonic_time(millisecond) < Deadline of
        true -> {stop, normal, ok, State};
        false -> {reply, {error, 'ROLE_UNAVAILABLE'}, State}
    end;
handle_call(_Request, _From, State) ->
    {reply, {error, bad_request}, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info({started, Ref}, #{pending := {Ref, Timer}} = State) ->
    erlang:cancel_timer(Timer),
    {noreply, maps:remove(pending, State)};
handle_info({timeout, Timer, start_timeout}, #{pending := {_, Timer}} = State) ->
    {stop, normal, State};
handle_info(_Message, State) ->
    {noreply, State}.
