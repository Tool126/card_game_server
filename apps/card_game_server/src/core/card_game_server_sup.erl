%%%-------------------------------------------------------------------
%% @doc 顶层监督进程。先启动角色数据与会话管理，再启动网关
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

init(#{mysql := Mysql, session_lifetime_ms := Lifetime, session_resume_window_ms := Window} = Config) ->
    %% 可选的池放在 rest_for_one 末尾。池重启不影响内存角色与已有连接。
    {Storage, Database} = case Mysql of
        disabled -> {memory, []};
        _ -> {mysql, [#{id => db_pool, start => {db_pool, start_link, [Mysql]}}]}
    end,
    %% 会话登记丢失后必须一并重启网关，避免旧连接沿用缓存的身份
    Roles = #{id => role_mgr, start => {role_mgr, start_link, [Storage]}},
    Sessions = #{id => session_mgr, start => {session_mgr, start_link, [Lifetime, Window]}},
    RoleSup = #{id => role_sup, start => {role_sup, start_link, []},
        type => supervisor, shutdown => infinity},
    Listener = gateway:child_spec(Config),
    %% 允许短时间内恢复多次，持续崩溃则向上报告失败。
    Flags = #{strategy => rest_for_one, intensity => 3, period => 10},
    {ok, {Flags, [Roles, Sessions, RoleSup, Listener] ++ Database}}.
