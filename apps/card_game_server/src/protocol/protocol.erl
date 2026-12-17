%% websocket_handler → protocol → mapping → 负责处理的模块
-module(protocol).

-export([handle_binary/2, push/2]).

-ifdef(TEST).
-export([error_response/4]).
-endif.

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
-type response() :: {binary(), map()} | {close, binary(), map()}.

-spec handle_binary(binary(), map()) -> response().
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
        %% handler 只组装成功响应，业务错误由 else 统一处理
        {reply, Reply, NewState} ?= Handler:handle(Cmd, Request, State),
        Response = protocol_codec:encode_response(Codec, Cmd, Reply),
        {packet(Cmd, RequestId, Response), NewState}
    else
        {error, Code} -> error_response(Cmd, RequestId, Code, State)
    end.

%% 协议和业务错误均回 1002，保留出错前的连接状态。
-spec error_response(0..65535, non_neg_integer(), term(), map()) -> response().
error_response(Cmd, RequestId, RawCode, State) ->
    Code = checked_error_code(Cmd, RawCode),
    Body = protocol_codec:encode_response(proto_10_pb, 1002, #{cmd => Cmd, code => Code}),
    Packet = packet(1002, RequestId, Body),
    case Code of
        'SESSION_UNAVAILABLE' -> {close, Packet, State};
        _ -> {Packet, State}
    end.

%% gpb 允许未知枚举数字，业务层只允许使用 common.proto 定义的非零枚举原子。
-spec checked_error_code(0..65535, term()) -> common_pb:'ErrorCode'().
checked_error_code(Cmd, Code) ->
    case lists:keyfind(Code, 1, common_pb:fetch_enum_def('ErrorCode')) of
        {Code, Value} when Value > 0 -> Code;
        _ ->
            %% 错误详情可能含有请求数据，只记录命令号。
            logger:error("Invalid error code returned for Cmd ~p", [Cmd]),
            'INTERNAL_ERROR'
    end.

%% 仅供服务端发起，主动推送的请求 ID 固定为零。
-spec push(0..65535, map()) -> binary().
push(Cmd, Message) ->
    {ok, _Handler, Codec} = mapping:lookup(Cmd),
    packet(Cmd, 0, protocol_codec:encode_push(Codec, Cmd, Message)).

%% 按编码后正文的实际字节数计算长度
packet(Cmd, RequestId, Body) ->
    Len = ?HEADER_AFTER_LENGTH + byte_size(Body),
    <<Len:32/little, Cmd:16/little, RequestId:64/little, Body/binary>>.
