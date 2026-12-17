%% 第 10 组的业务逻辑在连接进程中执行。
-module(network).

-export([heartbeat/0]).

-spec heartbeat() -> {ok, integer()}.
heartbeat() ->
    {ok, erlang:system_time(second)}.
