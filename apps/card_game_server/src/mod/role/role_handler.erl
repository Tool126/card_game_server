%% 第 20 组只负责请求路由与协议适配。
-module(role_handler).

-export([handle/3]).

-spec handle(0..65535, map(), map()) ->
    {reply, map(), map()} | {error, common_pb:'ErrorCode'()}.
handle(2001, #{}, State) ->
    case role:query(State) of
        {ok, Info} ->
            {reply, maps:with([role_id, name, level, exp, created_at], Info), State};
        {error, Code} ->
            {error, Code}
    end;
handle(_Cmd, _Request, _State) ->
    {error, 'UNKNOWN_COMMAND'}.
