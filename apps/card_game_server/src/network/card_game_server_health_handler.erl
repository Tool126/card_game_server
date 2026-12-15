-module(card_game_server_health_handler).

-behaviour(cowboy_handler).
-export([init/2]).

%% 路由为 live 和 ready 提供不同的 Body，当前两个端点均探测 HTTP 接入能力。
init(Req, Body) ->
    Headers = #{
        <<"content-type">> => <<"text/plain; charset=utf-8">>,
        <<"cache-control">> => <<"no-store">>
    },
    Response = case cowboy_req:method(Req) of
        Method when Method =:= <<"GET">>; Method =:= <<"HEAD">> ->
            cowboy_req:reply(200, Headers, Body, Req);
        _ ->
            cowboy_req:reply(405, Headers#{<<"allow">> => <<"GET, HEAD">>}, Req)
    end,
    {ok, Response, Body}.
