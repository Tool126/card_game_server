%% 第 10 组命令路由
-module(network_handler).

-export([handle/3]).

-spec handle(0..65535, map(), map()) -> {reply, map(), map()} | {error, 'UNKNOWN_COMMAND'}.
handle(1001, #{}, State) ->
    case network:heartbeat() of
        {ok, Time} ->
            {reply, #{server_time => Time}, State}
    end;
handle(_Cmd, _Request, _State) ->
    {error, 'UNKNOWN_COMMAND'}.
