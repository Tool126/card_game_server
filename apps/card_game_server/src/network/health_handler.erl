-module(health_handler).

-behaviour(cowboy_handler).
-export([init/2]).

init(Req, Body) ->
    Headers = #{
        <<"content-type">> => <<"text/plain; charset=utf-8">>,
        <<"cache-control">> => <<"no-store">>
    },
    %% GET 或 HEAD 返回 200，其他方法返回 405
    Response = case cowboy_req:method(Req) of
        Method when Method =:= <<"GET">>; Method =:= <<"HEAD">> ->
            cowboy_req:reply(200, Headers, Body, Req);
        _ ->
            cowboy_req:reply(405, Headers#{<<"allow">> => <<"GET, HEAD">>}, Req)
    end,
    {ok, Response, Body}.
