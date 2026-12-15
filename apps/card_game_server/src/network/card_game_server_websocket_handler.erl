-module(card_game_server_websocket_handler).

%% 声明该模块实现了 cowboy_websocket 要求的回调，将由连接进程调用
-behaviour(cowboy_websocket).

-export([init/2, websocket_handle/2, websocket_info/2]).

-define(SUBPROTOCOL_HEADER, <<"sec-websocket-protocol">>).
-define(SUBPROTOCOL, <<"card-game.v1">>).

%% 在握手阶段调用
init(Req, Options) ->
    Offered = cowboy_req:parse_header(?SUBPROTOCOL_HEADER, Req, []),
    %% 检查客户端是否支持 card-game.v1 子协议
    case lists:member(?SUBPROTOCOL, Offered) of
        true ->
            UpgradeReq = cowboy_req:set_resp_header(?SUBPROTOCOL_HEADER, ?SUBPROTOCOL, Req),
            %% 协议升级为 WebSocket，连接进程的初始 State 为 #{}
            {cowboy_websocket, UpgradeReq, #{}, Options};
        false ->
            RejectedReq = cowboy_req:reply(400, #{}, <<"Expected WebSocket subprotocol card-game.v1">>, Req),
            {ok, RejectedReq, undefined}
    end.

%% 收到帧时调用
websocket_handle({binary, Data}, State) ->
    %% 交给业务协议模块解析并生成响应，回一个二进制帧给客户端，并更新连接状态
    {Response, NewState} = card_game_server_protocol:handle_binary(Data, State),
    {[{binary, Response}], NewState};
%% 本游戏协议只接受二进制包，拒绝文本帧
websocket_handle({text, _Text}, State) ->
    {[{close, 1003, <<"Expected binary game packet">>}], State};
websocket_handle(_ControlFrame, State) ->
    {[], State}.

%% 收到 Erlang 消息时调用
websocket_info(_Message, State) ->
    {[], State}.