-module(health_handler).

-behaviour(cowboy_handler).
-export([init/2]).

init(Req, Check) ->
    Headers = #{
        <<"content-type">> => <<"text/plain; charset=utf-8">>,
        <<"cache-control">> => <<"no-store">>
    },
    Response = case cowboy_req:method(Req) of
        Method when Method =:= <<"GET">>; Method =:= <<"HEAD">> ->
            {Status, Body} = health(Check),
            cowboy_req:reply(Status, Headers, Body, Req);
        _ ->
            cowboy_req:reply(405, Headers#{<<"allow">> => <<"GET, HEAD">>}, Req)
    end,
    {ok, Response, Check}.

health(live) ->
    {200, <<"live\n">>};
health({ready, CheckDb}) ->
    case session_mgr:ready() andalso role_mgr:ready() andalso role_sup:ready()
            andalso (not CheckDb orelse db:ready()) of
        true -> {200, <<"ready\n">>};
        false -> {503, <<"not ready\n">>}
    end.
