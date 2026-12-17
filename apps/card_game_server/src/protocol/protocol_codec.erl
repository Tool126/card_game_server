%% 在游戏包的二进制正文和业务使用的 map 之间转换
-module(protocol_codec).

-export([decode_request/3, encode_response/3, encode_push/3]).

-spec decode_request(module(), 0..65535, binary()) ->
    {ok, map()} | {error, 'UNKNOWN_COMMAND' | 'INVALID_DIRECTION' | 'MALFORMED_MESSAGE'}.
decode_request(Codec, Cmd, Body) ->
    Name = message_name(Cmd),
    case lookup(Codec, <<Name/binary, ".Request">>) of
        undefined ->
            %% 例如 1002 只定义了 Response。先判断方向，避免把它的正文当成坏请求。
            case lookup(Codec, Name) of
                undefined -> {error, 'UNKNOWN_COMMAND'};
                _ -> {error, 'INVALID_DIRECTION'}
            end;
        RequestType ->
            try Codec:decode_msg(Body, RequestType) of
                Request -> {ok, Request}
            catch
                error:{gpb_error, {decoding_failure, _}} -> {error, 'MALFORMED_MESSAGE'}
            end
    end.

-spec encode_response(module(), 0..65535, map()) -> binary().
encode_response(Codec, Cmd, Reply) ->
    Name = message_name(Cmd),
    ResponseType = Codec:fqbin_to_msg_name(<<Name/binary, ".Response">>),
    Codec:encode_msg(Reply, ResponseType).

-spec encode_push(module(), 0..65535, map()) -> binary().
encode_push(Codec, Cmd, Push) ->
    Name = message_name(Cmd),
    PushType = Codec:fqbin_to_msg_name(<<Name/binary, ".Push">>),
    Codec:encode_msg(Push, PushType).

message_name(Cmd) ->
    <<"card_game.Proto_", (integer_to_binary(Cmd))/binary>>.

lookup(Codec, Name) ->
    try Codec:fqbin_to_msg_name(Name)
    catch
        error:{gpb_error, {badmsg, Name}} -> undefined
    end.
