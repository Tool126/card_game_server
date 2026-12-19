-module(mapping).

-export([lookup/1]).

%% 每组只登记一次业务模块和 gpb 生成的编解码模块
%% 具体命令由 handler 匹配
-spec lookup(0..65535) -> {ok, module(), module()} | {error, 'UNKNOWN_MODULE'}.
lookup(Cmd) ->
    group(Cmd div 100).

group(10) -> {ok, network_handler, proto_10_pb};
group(11) -> {ok, session_handler, proto_11_pb};
group(20) -> {ok, role_handler, proto_20_pb};
group(_) -> {error, 'UNKNOWN_MODULE'}.
