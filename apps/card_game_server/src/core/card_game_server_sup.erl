%%%-------------------------------------------------------------------
%% @doc 顶层监督进程。它管理 Ranch 的监听器，具体连接由 Ranch 和 Cowboy 管理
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
    %% 返回启动说明，OTP 按说明启动监听器
    Listener = gateway:child_spec(Config),
    {ok, {#{strategy => one_for_one}, [Listener]}}.
