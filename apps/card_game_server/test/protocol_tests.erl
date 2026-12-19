-module(protocol_tests).

-include_lib("eunit/include/eunit.hrl").

%% 10 组内所有编号都应找到同一个处理模块，包括暂未实现的命令。1100 已属于下一组。
network_group_mapping_test() ->
    lists:foreach(fun(Cmd) ->
        ?assertEqual({ok, network_handler, proto_10_pb}, mapping:lookup(Cmd))
    end, lists:seq(1000, 1099)),
    ?assertEqual({ok, session_handler, proto_11_pb}, mapping:lookup(1100)),
    ?assertEqual({error, 'UNKNOWN_COMMAND'}, protocol_codec:decode_request(proto_11_pb, 1100, <<>>)),
    ?assertEqual({error, 'UNKNOWN_MODULE'}, mapping:lookup(65535)).

%% 业务入口只接收和返回 map，无需知道 Protobuf 类型名或包头格式。
network_handler_test() ->
    State = #{connection => self()},
    {reply, #{server_time := Time}, State} = network_handler:handle(1001, #{}, State),
    ?assert(is_integer(Time)),
    ?assertEqual({error, 'UNKNOWN_COMMAND'}, network_handler:handle(1003, #{}, State)).

heartbeat_business_test() ->
    Before = erlang:system_time(second),
    {ok, Time} = network:heartbeat(),
    ?assert(Time >= Before andalso Time =< erlang:system_time(second)).

%% 同一段残缺正文分别交给三个命令，只有允许接收的心跳才应进入解码步骤。
request_codec_test() ->
    Request = proto_10_pb:encode_msg(#{}, 'Proto_1001.Request'),
    ?assertEqual(<<>>, Request),
    ?assertEqual({ok, #{}}, protocol_codec:decode_request(proto_10_pb, 1001, Request)),
    ?assertEqual({error, 'MALFORMED_MESSAGE'}, protocol_codec:decode_request(proto_10_pb, 1001, <<8>>)),
    ?assertEqual({error, 'INVALID_DIRECTION'}, protocol_codec:decode_request(proto_10_pb, 1002, <<8>>)),
    ?assertEqual({error, 'UNKNOWN_COMMAND'}, protocol_codec:decode_request(proto_10_pb, 1003, <<8>>)).

error_fixture_test() ->
    ?assertEqual(#{cmd => 1003, code => 'UNKNOWN_COMMAND'},
        proto_10_pb:decode_msg(<<8, 235, 7, 16, 4>>, 'Proto_1002.Response')).

%% 业务层只能返回已定义的非零枚举原子，避免把未知数字或内部错误详情发给客户端。
invalid_error_code_test() ->
    State = #{phase => connected},
    Expected = {packet(1002, 42, <<8, 205, 8, 16, 12>>), State},
    lists:foreach(fun(Code) ->
        ?assertEqual(Expected, protocol:error_response(1101, 42, Code, State))
    end, [unknown_error, 'ERROR_CODE_UNSPECIFIED', 11, 88, {error, invalid_result}]).

error_codes_round_trip_test() ->
    Codes = common_pb:fetch_enum_def('ErrorCode'),
    ?assertEqual(Codes, proto_10_pb:fetch_enum_def('ErrorCode')),
    lists:foreach(fun(Code) ->
        Result = protocol:error_response(1102, 42, Code, #{}),
        Packet = case Code of
            'SESSION_UNAVAILABLE' -> {close, Bin, #{}} = Result, Bin;
            _ -> {Bin, #{}} = Result, Bin
        end,
        <<_:32, 1002:16/little, 42:64/little, Body/binary>> = Packet,
        ?assertEqual(#{cmd => 1102, code => Code}, proto_10_pb:decode_msg(Body, 'Proto_1002.Response'))
    end, [Code || {Code, N} <- Codes, N =/= 0]).

%% 直接写出客户端发送的字节，避免测试和服务端使用同一个封包函数而漏掉格式错误。
heartbeat_wire_format_test() ->
    Request = <<10, 0, 0, 0, 233, 3, 42, 0, 0, 0, 0, 0, 0, 0>>,
    assert_heartbeat(Request, 42).

heartbeat_fixture_test() ->
    Body = protocol_codec:encode_response(proto_10_pb, 1001, #{server_time => 1700000000}),
    ?assertEqual(<<16, 0, 0, 0, 233, 3, 42, 0, 0, 0, 0, 0, 0, 0,
        8, 128, 226, 207, 170, 6>>, packet(1001, 42, Body)).

heartbeat_with_unknown_field_test() ->
    assert_heartbeat(packet(1001, 42, <<8, 7>>), 42).

maximum_request_id_test() ->
    RequestId = 16#FFFFFFFFFFFFFFFF,
    assert_heartbeat(packet(1001, RequestId, <<>>), RequestId).

assert_heartbeat(Request, RequestId) ->
    Before = erlang:system_time(second),
    State = #{connection => self()},
    {Response, State} = protocol:handle_binary(Request, State),
    After = erlang:system_time(second),
    <<Len:32/little, 1001:16/little, RequestId:64/little, Body/binary>> = Response,
    ?assertEqual(byte_size(Response) - 4, Len),
    #{server_time := Time} = proto_10_pb:decode_msg(Body, 'Proto_1001.Response'),
    ?assert(Time >= Before andalso Time =< After).

%% 每行依次是用例名、请求包、预期回包的请求 ID 和错误正文。最后统一对比完整回包与连接状态。
error_responses_test_() ->
    Cases = [
        {"empty packet", <<>>, 0, <<16, 1>>},
        {"short header", <<10:32/little, 1001:16/little, 42:8>>, 0, <<16, 1>>},
        {"length too small", <<9:32/little, 1001:16/little, 42:64/little>>, 0, <<16, 1>>},
        {"length too large", <<11:32/little, 1001:16/little, 42:64/little>>, 0, <<16, 1>>},
        {"trailing data", <<(packet(1001, 42, <<>>))/binary, 0>>, 0, <<16, 1>>},
        {"malformed protobuf", packet(1001, 42, <<8>>), 42, <<8, 233, 7, 16, 2>>},
        {"zero request ID", packet(1001, 0, <<>>), 0, <<8, 233, 7, 16, 3>>},
        {"unknown command in module 10", packet(1003, 42, <<>>), 42, <<8, 235, 7, 16, 4>>},
        {"server-only error", packet(1002, 42, <<8>>), 42, <<8, 234, 7, 16, 5>>},
        {"unknown module", packet(65535, 42, <<>>), 42, <<8, 255, 255, 3, 16, 6>>},
        {"v1 heartbeat retired", packet(10010, 42, <<>>), 42, <<8, 154, 78, 16, 6>>},
        {"v1 error retired", packet(10099, 42, <<>>), 42, <<8, 243, 78, 16, 6>>},
        {"old ping retired", packet(1, 42, <<>>), 42, <<8, 1, 16, 6>>},
        {"old pong retired", packet(2, 42, <<>>), 42, <<8, 2, 16, 6>>},
        {"old error retired", packet(3, 42, <<>>), 42, <<8, 3, 16, 6>>}
    ],
    State = #{connection => self()},
    [{Name, ?_assertEqual({packet(1002, RequestId, Body), State},
        protocol:handle_binary(Request, State))}
        || {Name, Request, RequestId, Body} <- Cases].

packet(Cmd, RequestId, Body) ->
    Len = 10 + byte_size(Body),
    <<Len:32/little, Cmd:16/little, RequestId:64/little, Body/binary>>.

role_group_test() ->
    ?assertEqual({ok, role_handler, proto_20_pb}, mapping:lookup(2001)),
    ?assertEqual({error, 'UNKNOWN_MODULE'}, mapping:lookup(2100)),
    ?assertEqual({error, 'UNKNOWN_COMMAND'}, role_handler:handle(2099, #{}, #{})),
    ?assertEqual({ok, #{}}, protocol_codec:decode_request(proto_20_pb, 2001, <<>>)),
    ?assertEqual({error, 'MALFORMED_MESSAGE'}, protocol_codec:decode_request(proto_20_pb, 2001, <<8>>)),
    ?assertEqual({error, 'UNKNOWN_COMMAND'}, protocol_codec:decode_request(proto_20_pb, 2000, <<>>)),
    ?assertEqual({error, 'INVALID_STATE'}, role_handler:handle(2001, #{}, #{phase => connected})).

role_response_fixture_test() ->
    Data = #{role_id => 101, name => <<"Player101">>, level => 7, exp => 42, created_at => 123},
    Body = protocol_codec:encode_response(proto_20_pb, 2001, Data),
    ?assertEqual(<<8, 101, 18, 9, "Player101", 24, 7, 32, 42, 40, 123>>, Body),
    ?assertEqual(<<29,0,0,0,209,7,42,0,0,0,0,0,0,0,Body/binary>>, packet(2001, 42, Body)).
