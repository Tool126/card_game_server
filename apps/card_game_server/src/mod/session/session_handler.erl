%% 第 11 组只组装成功响应，错误交给协议层统一封装。
-module(session_handler).

-export([handle/3]).

-spec handle(0..65535, map(), map()) ->
    {reply, map(), map()} | {error, common_pb:'ErrorCode'()}.
handle(1101, Request, State) ->
    Ticket = maps:get(ticket, Request, <<>>),
    case session:login(Ticket, State) of
        {ok, RoleId, Token, NewState} ->
            {reply, #{role_id => RoleId, resume_token => Token}, NewState};
        {error, Code} ->
            {error, Code}
    end;
handle(1102, #{}, State) ->
    case session:logout(State) of
        {ok, NewState} ->
            {reply, #{}, NewState};
        {error, Code} ->
            {error, Code}
    end;
handle(1103, Request, State) ->
    Token = maps:get(resume_token, Request, <<>>),
    case session:resume(Token, State) of
        {ok, RoleId, NewToken, NewState} ->
            {reply, #{role_id => RoleId, resume_token => NewToken}, NewState};
        {error, Code} ->
            {error, Code}
    end;
handle(_Cmd, _Request, _State) ->
    {error, 'UNKNOWN_COMMAND'}.
