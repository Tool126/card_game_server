-module(websocket_handler).

%% 该模块实现了 cowboy_websocket 要求的回调，将由连接进程调用
-behaviour(cowboy_websocket).

-export([init/2, websocket_init/1, websocket_handle/2, websocket_info/2, terminate/3]).

-define(SUBPROTOCOL_HEADER, <<"sec-websocket-protocol">>).
-define(SUBPROTOCOL, <<"card-game.v2">>).

%% Cowboy 匹配到 /ws 后调用 init/2
init(Req, {Transport, Options}) ->
    Offered = cowboy_req:parse_header(?SUBPROTOCOL_HEADER, Req, []),
    case lists:member(?SUBPROTOCOL, Offered) of
        true ->
            UpgradeReq = cowboy_req:set_resp_header(?SUBPROTOCOL_HEADER, ?SUBPROTOCOL, Req),
            %% 传输方式来自实际监听配置，客户端不能通过请求头指定。
            {cowboy_websocket, UpgradeReq, #{transport => Transport}, Options};
        false ->
            RejectedReq = cowboy_req:reply(400, #{}, <<"Expected WebSocket subprotocol card-game.v2">>, Req),
            {ok, RejectedReq, undefined}
    end.

websocket_init(State) ->
    {[], session:connected(State)}.

websocket_handle({binary, Data}, State) ->
    case protocol:handle_binary(Data, State) of
        {Response, NewState} ->
            {[{binary, Response}], NewState};
        {close, Response, NewState} ->
            {[{binary, Response}, {close, 1011, <<"Session unavailable">>}], NewState}
    end;
%% 文本消息会关闭连接（这里的 1003 是 WebSocket 关闭码，与游戏包里的 Cmd 分开使用）
websocket_handle({text, _Text}, State) ->
    {[{close, 1003, <<"Expected binary game packet">>}], State};
websocket_handle(_ControlFrame, State) ->
    {[], State}.

%% 管理器已撤销旧绑定。只向仍持有该引用的连接发送顶号通知。
websocket_info({session_replaced, Ref}, State) ->
    case session:matches_binding(Ref, State) of
        true ->
            Push = protocol:push(1105, #{reason => 'REPLACED'}),
            {[{binary, Push}, {close, 4001, <<"Session replaced">>}], State};
        false ->
            {[], State}
    end;
%% 角色进程退出后，旧通知不得关闭同一连接上后来建立的会话。
websocket_info({role_down, Ref}, State) ->
    case session:matches_binding(Ref, State) of
        true -> {[{close, 1011, <<"Role unavailable">>}], State};
        false -> {[], State}
    end;
websocket_info(_Message, State) ->
    {[], State}.

terminate(_Reason, _Req, State) ->
    session:disconnect(State).
