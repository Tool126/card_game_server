-module(gateway).

-export([child_spec/1]).

-spec child_spec(map()) -> supervisor:child_spec().
child_spec(Config = #{
    listen_ip := Ip,
    listen_port := Port,
    websocket_idle_timeout := IdleTimeout,
    websocket_max_message_size := MaxMessageSize
}) ->
    %% WebSocketOptions 配置
    WebSocketOptions = #{
        idle_timeout => IdleTimeout,
        max_frame_size => MaxMessageSize
    },
    %% '_' 匹配任意主机名
    %% 每条路由的第三项会传给处理模块的 init/2 作为第二个参数
    Dispatch = cowboy_router:compile([
        {'_', [
            {"/health/live", health_handler, live},
            {"/health/ready", health_handler, {ready, maps:get(mysql, Config) =/= disabled}},
            {"/ws", websocket_handler, {maps:get(transport, Config), WebSocketOptions}}
        ]}
    ]),
    %% Ranch 管理监听套接字，Cowboy 处理接入后的 HTTP 和 WebSocket
    %% 决定用普通还是加密 WebSocket（wss）来监听
    {Transport, Protocol, ExtraOptions} = transport(Config),
    SocketOptions = [address_family(Ip), {ip, Ip}, {port, Port} | ExtraOptions],
    TransportOptions = #{
        socket_opts => SocketOptions,
        connection_type => supervisor
    },
    ProtocolOptions = #{
        env => #{dispatch => Dispatch},
        connection_type => supervisor
    },
    %% 将监听器放入应用监督树，使其和接入的连接随应用一起关闭
    ranch:child_spec(?MODULE, Transport, TransportOptions, Protocol, ProtocolOptions).

%% 每次启动只选一组传输方式
transport(#{transport := ws}) ->
    {ranch_tcp, cowboy_clear, []};
%% WSS 在 WebSocket 握手前完成 TLS 握手，后续游戏包格式相同
transport(#{transport := wss, tls_certfile := Cert, tls_keyfile := Key}) ->
    {ranch_ssl, cowboy_tls, [
        {certs_keys, [#{certfile => Cert, keyfile => Key}]},
        {versions, ['tlsv1.3', 'tlsv1.2']},
        {alpn_preferred_protocols, [<<"http/1.1">>]}
    ]}.

%% 配置模块已校验 IP
address_family({_A, _B, _C, _D}) ->
    inet;
address_family(_Ipv6) ->
    inet6.
