%%%-------------------------------------------------------------------
%% @doc card_game_server public API
%% @end
%%%-------------------------------------------------------------------

-module(card_game_server_app).

-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    card_game_server_sup:start_link().

stop(_State) ->
    ok.

%% internal functions
