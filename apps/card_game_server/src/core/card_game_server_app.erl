%%%-------------------------------------------------------------------
%% @doc 应用入口
%% @end
%%%-------------------------------------------------------------------

-module(card_game_server_app).

-behaviour(application).

-export([start/2, stop/1]).

%% 启动成功时把 {ok, 顶层监督进程的 Pid} 交给 OTP
start(_StartType, _StartArgs) ->
    %% 检查配置
    case card_game_server_config:load() of
        {ok, Config} ->
            %% 启动顶层监督进程
            card_game_server_sup:start_link(Config);
        {error, _Reason} = Error ->
            %% 配置错误会直接作为应用启动失败的原因交给 OTP
            Error
    end.

%% OTP 停止应用时会先关闭监督树，监听端口和连接随之释放
stop(_State) ->
    ok.
