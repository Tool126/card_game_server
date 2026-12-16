%% 网络协议组
-module(network_handler).

-export([handle/3]).

-spec handle(0..65535, map(), map()) -> {reply, map(), map()} | {error, 'UNKNOWN_COMMAND'}.
handle(1001, #{}, State) ->
    {reply, #{server_time => erlang:system_time(second)}, State};
handle(_Cmd, _Request, _State) ->
    {error, 'UNKNOWN_COMMAND'}.
