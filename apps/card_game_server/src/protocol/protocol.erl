%% websocket_handler → protocol → mapping → 负责处理的模块
-module(protocol).

-export([handle_binary/2]).

%% 固定包头共 14 字节
%% ┌────────────────┬────────────┬────────────────────┬──────────────────┐
%% │      Len       │    Cmd     │     RequestId      │       Body       │
%% │    4 bytes     │  2 bytes   │      8 bytes       │     N bytes      │
%% │    uint32      │   uint16   │       uint64       │     Protobuf     │
%% ├────────────────┼────────────┼────────────────────┼──────────────────┤
%% │    包长度      │   协议号    │      请求编号      │     业务数据      │
%% └────────────────┴────────────┴────────────────────┴──────────────────┘
-define(HEADER_AFTER_LENGTH, 10).

%% Body 只包含 Protobuf 正文，拆完包头后交给 protocol_codec 解码
-spec handle_binary(binary(), map()) -> {binary(), map()}.
handle_binary(<<Len:32/little, Cmd:16/little, RequestId:64/little, Body/binary>>, State)
        when Len =:= ?HEADER_AFTER_LENGTH + byte_size(Body) ->
    dispatch(Cmd, RequestId, Body, State);
handle_binary(_, State) ->
    error_response(0, 0, 'MALFORMED_PACKET', State).

%% 客户端请求 ID 必须非零。回包带回原 ID
dispatch(Cmd, 0, _Body, State) ->
    error_response(Cmd, 0, 'INVALID_REQUEST_ID', State);
dispatch(Cmd, RequestId, Body, State) ->
    maybe
        {ok, Handler, Codec} ?= mapping:lookup(Cmd),
        {ok, Request} ?= protocol_codec:decode_request(Codec, Cmd, Body),
        %% 业务只接收和返回 map
        {reply, Reply, NewState} ?= Handler:handle(Cmd, Request, State),
        Response = protocol_codec:encode_response(Codec, Cmd, Reply),
        {packet(Cmd, RequestId, Response), NewState}
    else
        {error, Code} -> error_response(Cmd, RequestId, Code, State)
    end.

%% 无法识别包头或功能组时直接使用 10 组的错误协议
error_response(Cmd, RequestId, Code, State) ->
    Body = protocol_codec:encode_response(proto_10_pb, 1002, #{cmd => Cmd, code => Code}),
    {packet(1002, RequestId, Body), State}.

%% 按编码后正文的实际字节数计算长度
packet(Cmd, RequestId, Body) ->
    Len = ?HEADER_AFTER_LENGTH + byte_size(Body),
    <<Len:32/little, Cmd:16/little, RequestId:64/little, Body/binary>>.
