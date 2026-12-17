%%%-------------------------------------------------------------------
%% @doc 顶层监督进程。先启动会话管理器，再启动网关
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
    %% 会话登记丢失后必须一并重启网关，避免旧连接沿用缓存的身份
    Sessions = #{id => session_mgr, start => {session_mgr, start_link, []}},
    Listener = gateway:child_spec(Config),
    %% 允许短时间内恢复多次，持续崩溃则向上报告失败。
    Flags = #{strategy => rest_for_one, intensity => 3, period => 10},
    {ok, {Flags, [Sessions, Listener]}}.
