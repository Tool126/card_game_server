-module(pp_login).

-export([handle/3]).

%% 连接进程处理心跳，保留当前连接状态。
-spec handle(10010, map(), map()) -> {reply, map(), map()}.
handle(10010, #{}, State) ->
    {reply, #{server_time => erlang:system_time(second)}, State}.
