-module(card_game_server_mapping).

-export([lookup/1]).

%% 先按百位分组选择编解码和处理模块，再按完整命令号检查方向。
-spec lookup(0..65535) ->
    {ok, connection, module(), module(), atom(), atom()} |
    {error, 'UNKNOWN_MODULE' | 'UNKNOWN_COMMAND' | 'INVALID_DIRECTION'}.
lookup(Cmd) ->
    case group(Cmd div 100) of
        {Target, Codec, Handler} ->
            case command(Cmd) of
                {Request, Response} ->
                    {ok, Target, Codec, Handler, Request, Response};
                server_only ->
                    {error, 'INVALID_DIRECTION'};
                unknown ->
                    {error, 'UNKNOWN_COMMAND'}
            end;
        unknown ->
            {error, 'UNKNOWN_MODULE'}
    end.

group(100) -> {connection, proto_100_pb, pp_login};
group(_) -> unknown.

command(10010) -> {'Proto_10010.Request', 'Proto_10010.Response'};
command(10099) -> server_only;
command(_) -> unknown.
