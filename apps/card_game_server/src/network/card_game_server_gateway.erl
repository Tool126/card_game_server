-module(card_game_server_gateway).

-export([child_spec/1]).

-spec child_spec(map()) -> supervisor:child_spec().
child_spec(#{
    listen_ip := Ip,
    listen_port := Port,
    websocket_idle_timeout := IdleTimeout,
    websocket_max_message_size := MaxMessageSize
}) ->
    %% 设置 WebSocket 参数
    WebSocketOptions = #{
        idle_timeout => IdleTimeout,
        max_frame_size => MaxMessageSize
    },
    %% 创建 HTTP 路由表，决定了客户端访问不同地址时由哪个模块处理
    Dispatch = cowboy_router:compile([
        {'_', [
            {"/health/live", card_game_server_health_handler, <<"live\n">>},
            {"/health/ready", card_game_server_health_handler, <<"ready\n">>},
            {"/ws", card_game_server_websocket_handler, WebSocketOptions}
        ]}
    ]),
    %% Ranch 管理监听套接字，Cowboy 处理接入后的 HTTP 和 WebSocket
    SocketOptions = [address_family(Ip), {ip, Ip}, {port, Port}],
    TransportOptions = #{
        socket_opts => SocketOptions,
        connection_type => supervisor
    },
    ProtocolOptions = #{
        env => #{dispatch => Dispatch},
        connection_type => supervisor
    },
    %% 将监听器放入应用监督树，使其和接入的连接随应用一起关闭
    ranch:child_spec(?MODULE, ranch_tcp, TransportOptions, cowboy_clear, ProtocolOptions).

address_family({_A, _B, _C, _D}) ->
    inet;
address_family(_Ipv6) ->
    inet6.
