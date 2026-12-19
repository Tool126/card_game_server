-module(card_game_server_config).

-export([load/0]).

%% 启动时集中校验应用配置，下游模块使用同一份配置
-spec load() -> {ok, map()} | {error, {invalid_config, atom(), term()}}.
load() ->
    %% {配置名, 检查函数}
    Options = [
        {transport, fun(Mode) -> Mode =:= ws orelse Mode =:= wss end},
        {listen_ip, fun inet:is_ip_address/1},
        {listen_port, fun valid_port/1},
        {websocket_idle_timeout, fun valid_idle_timeout/1},
        {session_lifetime_ms, fun valid_session_lifetime/1},
        {session_resume_window_ms, fun valid_session_lifetime/1},
        {websocket_max_message_size, fun valid_message_size/1}
    ],
    maybe
        {ok, Mysql} ?= db:config(application:get_env(card_game_server, mysql, disabled)),
        load_options(Options, #{mysql => Mysql})
    end.

%% 配置为 WSS 时需要检查证书和私钥
load_options([], #{transport := wss} = Config) ->
    Cert = application:get_env(card_game_server, tls_certfile, undefined),
    Key = application:get_env(card_game_server, tls_keyfile, undefined),
    case gateway_tls:validate(Cert, Key) of
        ok ->
            {ok, Config#{tls_certfile => Cert, tls_keyfile => Key}};
        {error, _} = Error ->
            Error
    end;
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

%% 空闲时间限定在 1 秒到 24 小时，防止误把秒数作为毫秒数传入。
valid_idle_timeout(Value) ->
    is_integer(Value) andalso Value >= 1000 andalso Value =< 86400000.

valid_session_lifetime(Value) ->
    is_integer(Value) andalso Value >= 1000 andalso Value =< 16#FFFFFFFF.

%% 至少容纳完整登录请求（14 字节包头、3 字节字段标记和长度、512 字节凭据）。
valid_message_size(Value) ->
    is_integer(Value) andalso Value >= 529 andalso Value =< 16 * 1024 * 1024.
