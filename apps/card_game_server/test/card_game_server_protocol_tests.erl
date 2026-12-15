-module(card_game_server_protocol_tests).

-include_lib("eunit/include/eunit.hrl").

heartbeat_mapping_test() ->
    {ok, connection, proto_100_pb, pp_login, Request, Response} =
        card_game_server_mapping:lookup(10010),
    ?assertEqual({'Proto_10010.Request', 'Proto_10010.Response'}, {Request, Response}),
    ?assertEqual(<<>>, proto_100_pb:encode_msg(#{}, Request)).

error_fixture_test() ->
    ?assertEqual(#{cmd => 10001, code => 'UNKNOWN_COMMAND'},
        proto_100_pb:decode_msg(<<8, 145, 78, 16, 4>>, 'Proto_10099.Response')).

heartbeat_wire_format_test() ->
    Request = <<10, 0, 0, 0, 26, 39, 42, 0, 0, 0, 0, 0, 0, 0>>,
    assert_heartbeat(Request, 42).

heartbeat_fixture_test() ->
    Body = proto_100_pb:encode_msg(#{server_time => 1700000000}, 'Proto_10010.Response'),
    ?assertEqual(<<16, 0, 0, 0, 26, 39, 42, 0, 0, 0, 0, 0, 0, 0,
        8, 128, 226, 207, 170, 6>>, packet(10010, 42, Body)).

heartbeat_with_unknown_field_test() ->
    assert_heartbeat(packet(10010, 42, <<8, 7>>), 42).

maximum_request_id_test() ->
    RequestId = 16#FFFFFFFFFFFFFFFF,
    assert_heartbeat(packet(10010, RequestId, <<>>), RequestId).

assert_heartbeat(Request, RequestId) ->
    Before = erlang:system_time(second),
    State = #{connection => self()},
    {Response, State} = card_game_server_protocol:handle_binary(Request, State),
    After = erlang:system_time(second),
    <<Len:32/little, 10010:16/little, RequestId:64/little, Body/binary>> = Response,
    ?assertEqual(byte_size(Response) - 4, Len),
    #{server_time := Time} = proto_100_pb:decode_msg(Body, 'Proto_10010.Response'),
    ?assert(Time >= Before andalso Time =< After).

error_responses_test_() ->
    Cases = [
        {"empty packet", <<>>, 0, <<16, 1>>},
        {"short header", <<10:32/little, 10010:16/little, 42:8>>, 0, <<16, 1>>},
        {"length too small", <<9:32/little, 10010:16/little, 42:64/little>>, 0, <<16, 1>>},
        {"length too large", <<11:32/little, 10010:16/little, 42:64/little>>, 0, <<16, 1>>},
        {"trailing data", <<(packet(10010, 42, <<>>))/binary, 0>>, 0, <<16, 1>>},
        {"malformed protobuf", packet(10010, 42, <<8>>), 42, <<8, 154, 78, 16, 2>>},
        {"zero request ID", packet(10010, 0, <<>>), 0, <<8, 154, 78, 16, 3>>},
        {"unknown command in module 100", packet(10001, 42, <<>>), 42, <<8, 145, 78, 16, 4>>},
        {"server-only error", packet(10099, 42, <<8>>), 42, <<8, 243, 78, 16, 5>>},
        {"unknown module", packet(65535, 42, <<>>), 42, <<8, 255, 255, 3, 16, 6>>},
        {"old ping retired", packet(1, 42, <<>>), 42, <<8, 1, 16, 6>>},
        {"old pong retired", packet(2, 42, <<>>), 42, <<8, 2, 16, 6>>},
        {"old error retired", packet(3, 42, <<>>), 42, <<8, 3, 16, 6>>}
    ],
    State = #{connection => self()},
    [{Name, ?_assertEqual({packet(10099, RequestId, Body), State},
        card_game_server_protocol:handle_binary(Request, State))}
        || {Name, Request, RequestId, Body} <- Cases].

packet(Cmd, RequestId, Body) ->
    Len = 10 + byte_size(Body),
    <<Len:32/little, Cmd:16/little, RequestId:64/little, Body/binary>>.
