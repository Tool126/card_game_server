%% 固定容量，不在池内排队。每条连接同时只交给一个临时任务，池本身不等待 SQL。
-module(db_pool).
-behaviour(gen_server).

-export([start_link/1, run/2]).
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(CONNECT_MS, 2000).
-define(RETRY_MS, 500).

start_link(Options) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Options, []).

%% 仅供 db 模块调用。排队、执行和归还连接共享一个截止时间。
-spec run(fun((pid()) -> term()), pos_integer()) -> term().
run(Fun, Timeout) when is_function(Fun, 1), is_integer(Timeout), Timeout > 0, Timeout =< 16#FFFFFFFF ->
    Deadline = now_ms() + Timeout,
    Id = gen_server:send_request(?MODULE, {run, Fun, Deadline}),
    case gen_server:receive_response(Id, Timeout) of
        {reply, Reply} -> Reply;
        timeout -> {error, timeout};
        {error, _} -> {error, unavailable}
    end;
run(_, _) ->
    {error, bad_request}.

init(#{pool_size := Size} = Options) ->
    process_flag(trap_exit, true),
    {ok, #{options => maps:remove(pool_size, Options), size => Size, idle => [],
           jobs => #{}, retry => undefined, delay => ?RETRY_MS}, {continue, fill}}.

handle_call({run, Fun, Deadline}, {Caller, _} = From, #{idle := Idle, jobs := Jobs} = State)
        when is_function(Fun, 1), is_integer(Deadline), is_pid(Caller), node(Caller) =:= node() ->
    Left = Deadline - now_ms(),
    case Left > 0 andalso is_process_alive(Caller) of
        false -> {reply, {error, timeout}, State};
        true when Left > 16#FFFFFFFF -> {reply, {error, bad_request}, State};
        true when Idle =:= [], map_size(Jobs) =:= 0 -> {reply, {error, unavailable}, State};
        true when Idle =:= [] -> {reply, {error, busy}, State};
        true ->
            [Conn | Rest] = Idle,
            {noreply, start_job(Conn, Fun, From, Left, State#{idle := Rest})}
    end;
handle_call(_Request, _From, State) ->
    {reply, {error, bad_request}, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_continue(fill, State) ->
    {noreply, fill(State)}.

handle_info({timeout, Ref, retry}, #{retry := Ref} = State) when is_reference(Ref) ->
    {noreply, fill(State#{retry := undefined})};
handle_info({done, Task, Result}, #{jobs := Jobs} = State) when is_map_key(Task, Jobs) ->
    #{conn := Conn} = maps:get(Task, Jobs),
    Clean = finish(Task, Result, State),
    {noreply, Clean#{idle := [Conn | maps:get(idle, Clean)], delay := ?RETRY_MS}};
handle_info({timeout, Timer, {job, Task}}, #{jobs := Jobs} = State) ->
    case Jobs of
        #{Task := #{timer := Timer}} -> {noreply, discard(Task, timeout, State)};
        _ -> {noreply, State}
    end;
handle_info({'DOWN', Ref, process, _, _}, State) when is_reference(Ref) ->
    %% 借用方已退出，不能把仍在执行的连接交给下一个请求。
    {noreply, discard_matching(monitor, Ref, State)};
handle_info({'EXIT', Task, _Reason}, #{jobs := Jobs} = State) when is_map_key(Task, Jobs) ->
    {noreply, discard(Task, unavailable, State)};
handle_info({'EXIT', Pid, _Reason}, #{idle := Idle} = State) ->
    case lists:member(Pid, Idle) of
        true -> {noreply, retry(State#{idle := lists:delete(Pid, Idle)})};
        false -> {noreply, discard_matching(conn, Pid, State)}
    end;
handle_info(_Message, State) ->
    {noreply, State}.

terminate(_Reason, #{idle := Idle, jobs := Jobs}) ->
    lists:foreach(fun(Pid) -> exit(Pid, shutdown) end, Idle),
    maps:foreach(fun(Task, #{conn := Conn}) ->
        exit(Task, kill),
        exit(Conn, kill)
    end, Jobs).

fill(#{size := Size, idle := Idle, jobs := Jobs} = State) ->
    Missing = Size - length(Idle) - map_size(Jobs),
    lists:foldl(fun(_, Acc) -> connect(Acc) end, State, lists:seq(1, Missing)).

connect(#{options := Options} = State) ->
    %% lazy 只启动已链接的驱动进程，网络握手在独立任务中触发。
    case os:getenv("CARD_GAME_DB_PASSWORD") of
        Missing when Missing =:= false; Missing =:= "" -> retry(State);
        Password ->
            Opts = [{password, Password}, {connect_mode, lazy}, {connect_timeout, ?CONNECT_MS},
                    {log_warnings, false} | maps:to_list(Options)],
            case mysql:start_link(Opts) of
                {ok, Conn} ->
                    Check = fun(C) ->
                        {ok, _, [[1]]} = mysql:query(C, <<"SELECT 1">>),
                        ok
                    end,
                    start_job(Conn, Check, connecting, ?CONNECT_MS, State);
                {error, _} -> retry(State)
            end
    end.

start_job(Conn, Fun, From, Timeout, #{jobs := Jobs} = State) ->
    Parent = self(),
    Mon = case From of
        connecting -> undefined;
        {Caller, _} -> monitor(process, Caller)
    end,
    Task = spawn_link(fun() ->
        Result = Fun(Conn),
        %% 不允许将未提交事务当成成功。驱动拒绝重置时关闭连接，让 MySQL 回滚。
        try mysql:reset_connection(Conn) of
            ok -> ok;
            {error, _} -> exit({shutdown, reset_failed})
        catch
            error:reset_connection_in_transaction -> exit({shutdown, open_transaction})
        end,
        Parent ! {done, self(), Result}
    end),
    Timer = erlang:start_timer(Timeout, self(), {job, Task}),
    Job = #{conn => Conn, from => From, monitor => Mon, timer => Timer},
    State#{jobs := Jobs#{Task => Job}}.

finish(Task, Result, #{jobs := Jobs} = State) ->
    {#{from := From, monitor := Mon, timer := Timer}, Remaining} = maps:take(Task, Jobs),
    erlang:cancel_timer(Timer),
    case Mon of
        undefined -> ok;
        _ ->
            demonitor(Mon, [flush]),
            gen_server:reply(From, Result)
    end,
    State#{jobs := Remaining}.

discard_matching(Key, Value, #{jobs := Jobs} = State) ->
    maps:fold(fun(Task, Job, Acc) ->
        case maps:get(Key, Job) of
            Value -> discard(Task, unavailable, Acc);
            _ -> Acc
        end
    end, State, Jobs).

discard(Task, Reason, #{jobs := Jobs} = State) ->
    #{conn := Conn} = maps:get(Task, Jobs),
    exit(Task, kill),
    exit(Conn, kill),
    retry(finish(Task, {error, Reason}, State)).

%% 多条连接同时断开只安排一次补充，持续断库时逐次延长等待。
retry(#{retry := undefined, delay := Delay} = State) ->
    Ref = erlang:start_timer(Delay, self(), retry),
    State#{retry := Ref, delay := min(Delay * 2, 10000)};
retry(State) ->
    State.

now_ms() ->
    erlang:monotonic_time(millisecond).
