-module(websocket_handler).

%% 该模块实现了 cowboy_websocket 要求的回调，将由连接进程调用
-behaviour(cowboy_websocket).

-export([init/2, websocket_handle/2, websocket_info/2]).

-define(SUBPROTOCOL_HEADER, <<"sec-websocket-protocol">>).
-define(SUBPROTOCOL, <<"card-game.v2">>).

%% Cowboy 匹配到 /ws 后调用 init/2
init(Req, Options) ->
    Offered = cowboy_req:parse_header(?SUBPROTOCOL_HEADER, Req, []),
    case lists:member(?SUBPROTOCOL, Offered) of
        true ->
            UpgradeReq = cowboy_req:set_resp_header(?SUBPROTOCOL_HEADER, ?SUBPROTOCOL, Req),
            %% 协议升级为 WebSocket，连接进程的初始 State 为 #{}
            {cowboy_websocket, UpgradeReq, #{}, Options};
        false ->
            RejectedReq = cowboy_req:reply(400, #{}, <<"Expected WebSocket subprotocol card-game.v2">>, Req),
            {ok, RejectedReq, undefined}
    end.

websocket_handle({binary, Data}, State) ->
    %% {响应, 连接进程状态}
    {Response, NewState} = protocol:handle_binary(Data, State),
    {[{binary, Response}], NewState};
%% 文本消息会关闭连接（这里的 1003 是 WebSocket 关闭码，与游戏包里的 Cmd 分开使用）
websocket_handle({text, _Text}, State) ->
    {[{close, 1003, <<"Expected binary game packet">>}], State};
websocket_handle(_ControlFrame, State) ->
    {[], State}.

%% 其他进程发到连接进程邮箱的普通消息
websocket_info(_Message, State) ->
    {[], State}.
