-module(card_game_server_config).

-export([load/0]).

%% 启动时集中校验应用配置，下游模块使用同一份配置
-spec load() -> {ok, map()} | {error, {invalid_config, atom(), term()}}.
load() ->
    Options = [
        {listen_ip, fun inet:is_ip_address/1},
        {listen_port, fun valid_port/1},
        {websocket_idle_timeout, fun positive_integer/1},
        {websocket_max_message_size, fun positive_integer/1}
    ],
    load_options(Options, #{}).

load_options([], Config) ->
    {ok, Config};
load_options([{Key, IsValid} | Remaining], Config) ->
    Value = application:get_env(card_game_server, Key, undefined),
    case IsValid(Value) of
        true ->
            load_options(Remaining, Config#{Key => Value});
        false ->
            {error, {invalid_config, Key, Value}}
    end.

valid_port(Port) ->
    is_integer(Port) andalso Port >= 0 andalso Port =< 65535.

positive_integer(Value) ->
    is_integer(Value) andalso Value > 0.
