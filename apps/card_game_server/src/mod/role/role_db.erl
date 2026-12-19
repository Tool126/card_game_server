%% MySQL 角色记录。只存角色资料，连接、会话和恢复凭据不入库。
-module(role_db).

-export([load/2, load_or_create/2, update_progress/5]).

-spec load(role_mgr:role_id(), pos_integer()) ->
    {ok, role_mgr:data()} | {error, not_found | 'ROLE_UNAVAILABLE'}.
load(RoleId, Timeout) ->
    case db:with_connection(fun(Query) -> select(Query, RoleId) end, Timeout) of
        {ok, Data} -> {ok, Data};
        {error, not_found} -> {error, not_found};
        {error, _} -> {error, 'ROLE_UNAVAILABLE'}
    end.

-spec load_or_create(role_mgr:data(), pos_integer()) ->
    {ok, role_mgr:data()} | {error, 'ROLE_UNAVAILABLE'}.
load_or_create(#{role_id := RoleId} = Defaults, Timeout) ->
    Read = fun(Query) ->
        case select(Query, RoleId) of
            {error, not_found} -> insert(Query, Defaults);
            Result -> Result
        end
    end,
    case db:with_connection(Read, Timeout) of
        {ok, Data} -> {ok, Data};
        {error, _} -> {error, 'ROLE_UNAVAILABLE'}
    end.

%% 版本条件保证同一份进度最多写入一次。即使更新了零行也要核对上次提交的结果。
-spec update_progress(role_mgr:role_id(), pos_integer(), pos_integer(), non_neg_integer(), pos_integer()) ->
    role_mgr:update_result().
update_progress(Id, Version, Level, Exp, Timeout) ->
    Sql = <<"UPDATE roles SET level = ?, exp = ?, updated_at = ?, version = version + 1 "
            "WHERE role_id = ? AND version = ? AND (SELECT MAX(version) FROM schema_migrations) = 1">>,
    Write = fun(Query) ->
        maybe
            ok ?= Query(Sql, [Level, Exp, erlang:system_time(second), Id, Version]),
            {ok, Data} ?= select(Query, Id),
            case Data of
                #{version := Next, level := Level, exp := Exp} when Next =:= Version + 1 ->
                    {ok, Data};
                _ -> {error, {version_conflict, Data}}
            end
        end
    end,
    case db:transaction(Write, Timeout) of
        {ok, Data} -> {ok, Data};
        {error, {version_conflict, _}} = Conflict -> Conflict;
        {error, commit_unknown} = Unknown -> Unknown;
        {error, _} -> {error, 'ROLE_UNAVAILABLE'}
    end.

%% 当前读会等待在途事务结束，避免断线后用旧快照核对提交结果。
select(Query, RoleId) ->
    Sql = <<"SELECT s.v, r.role_id, r.name, r.level, r.exp, r.created_at, r.version "
            "FROM (SELECT MAX(version) AS v FROM schema_migrations) s "
            "LEFT JOIN roles r ON r.role_id = ? FOR SHARE OF r">>,
    case Query(Sql, [RoleId]) of
        {ok, _, [[1, null, null, null, null, null, null]]} ->
            {error, not_found};
        {ok, _, [[1, RoleId, Name, Level, Exp, Created, Version]]}
                when is_binary(Name), is_integer(Level), Level > 0, Level =< 16#FFFFFFFF,
                     is_integer(Exp), Exp >= 0, Exp =< 16#FFFFFFFFFFFFFFFF,
                     is_integer(Version), Version > 0, Version =< 16#FFFFFFFFFFFFFFFF,
                     is_integer(Created), Created >= 0 ->
            {ok, #{role_id => RoleId, name => Name, level => Level, exp => Exp,
                   created_at => Created, version => Version}};
        _ -> {error, 'ROLE_UNAVAILABLE'}
    end.

%% 其他连接可能已经完成首次登录。只处理重复主键，不覆盖对方的记录。
%% 插入结果不确定时交给下一次登录重新查库，不自动重放写入。
insert(Query, #{role_id := Id, name := Name, level := Level, exp := Exp, created_at := Created}) ->
    Sql = <<"INSERT INTO roles (role_id, name, level, exp, created_at, updated_at) "
            "SELECT ?, ?, ?, ?, ?, ? WHERE (SELECT MAX(version) FROM schema_migrations) = 1">>,
    case Query(Sql, [Id, Name, Level, Exp, Created, Created]) of
        ok -> select(Query, Id);
        {error, {mysql, 1062, _}} -> select(Query, Id);
        {error, _} = Error -> Error
    end.
