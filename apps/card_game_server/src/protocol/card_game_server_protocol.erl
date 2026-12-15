-module(card_game_server_protocol).

-export([handle_binary/2]).

%% Len 包括命令号、请求 ID 和正文。
-define(HEADER_AFTER_LENGTH, 10).

-spec handle_binary(binary(), map()) -> {binary(), map()}.
handle_binary(<<Len:32/little, Cmd:16/little, RequestId:64/little, Body/binary>>, State)
        when Len =:= ?HEADER_AFTER_LENGTH + byte_size(Body) ->
    dispatch(Cmd, RequestId, Body, State);
handle_binary(_, State) ->
    error_response(0, 0, 'MALFORMED_PACKET', State).

dispatch(Cmd, 0, _Body, State) ->
    error_response(Cmd, 0, 'INVALID_REQUEST_ID', State);
dispatch(Cmd, RequestId, Body, State) ->
    case card_game_server_mapping:lookup(Cmd) of
        {ok, connection, Codec, Handler, RequestType, ResponseType} ->
            try Codec:decode_msg(Body, RequestType) of
                Request ->
                    {reply, Reply, NewState} = Handler:handle(Cmd, Request, State),
                    Response = Codec:encode_msg(Reply, ResponseType),
                    {packet(Cmd, RequestId, Response), NewState}
            catch
                error:{gpb_error, {decoding_failure, _Details}} ->
                    error_response(Cmd, RequestId, 'MALFORMED_MESSAGE', State)
            end;
        {error, Code} ->
            error_response(Cmd, RequestId, Code, State)
    end.

error_response(Cmd, RequestId, Code, State) ->
    Body = proto_100_pb:encode_msg(#{cmd => Cmd, code => Code}, 'Proto_10099.Response'),
    {packet(10099, RequestId, Body), State}.

packet(Cmd, RequestId, Body) ->
    Len = ?HEADER_AFTER_LENGTH + byte_size(Body),
    <<Len:32/little, Cmd:16/little, RequestId:64/little, Body/binary>>.
