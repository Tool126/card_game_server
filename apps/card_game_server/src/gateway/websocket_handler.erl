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

%% 管理器已撤销旧绑定。迟到的通知不能关闭同一连接上后来建立的会话。
websocket_info({session_replaced, Ref}, State) ->
    push_and_close(Ref, 1105, 'REPLACED', {close, 4001, <<"Session replaced">>}, State);
websocket_info({session_expired, Ref}, State) ->
    push_and_close(Ref, 1104, 'EXPIRED', {close, 4002, <<"Session expired">>}, State);
websocket_info({role_down, Ref}, State) ->
    push_and_close(Ref, 1104, 'ROLE_DOWN', {close, 1011, <<"Role unavailable">>}, State);
websocket_info(_Message, State) ->
    {[], State}.

push_and_close(Ref, Cmd, Reason, Close, State) ->
    case session:matches_binding(Ref, State) of
        true ->
            Push = protocol:push(Cmd, #{reason => Reason}),
            {[{binary, Push}, Close], State};
        false ->
            {[], State}
    end.

%% 网络中断、空闲超时交给管理器的 DOWN 处理，确保原连接已退出再开放恢复。
%% 主动关闭、协议错误和结果不确定的关闭则先发撤权消息，与 DOWN 保持顺序。
terminate(timeout, _Req, _State) ->
    ok;
terminate({error, Reason}, _Req, _State)
        when Reason =:= closed; Reason =:= econnreset; Reason =:= etimedout;
             Reason =:= timeout; Reason =:= enotconn; Reason =:= epipe ->
    ok;
terminate(_Reason, _Req, State) ->
    session:disconnect(State).
