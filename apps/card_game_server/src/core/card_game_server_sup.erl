%%%-------------------------------------------------------------------
%% @doc card_game_server top level supervisor.
%% @end
%%%-------------------------------------------------------------------

-module(card_game_server_sup).

-behaviour(supervisor).

-export([start_link/1, init/1]).

start_link(Config) ->
    supervisor:start_link(
        %% 给监督进程注册本地名称
        {local, ?MODULE},
        %% 指定监督进程使用的回调模块
        ?MODULE,
        %% 传递给初始化函数的数据
        Config
    ).

init(Config) ->
    %% 初始化网关
    Listener = card_game_server_gateway:child_spec(Config),
    %% one_for_one：让同级子进程可以独立重启
    {ok, {#{strategy => one_for_one}, [Listener]}}.
