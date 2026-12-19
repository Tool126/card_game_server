#!/usr/bin/env bash
# 管理命令只访问临时 Unix socket，游戏服通过随机回环端口连接同一实例。
set -euo pipefail
cd "$(dirname "$0")/.."
base=${MYSQL_BASEDIR:-"$PWD/_local/mysql84"}
base=$(cd "$base" && pwd -P)
bin="$base/bin"
version=$("$bin/mysqld" --no-defaults --version)
[[ "$version" == *"Ver 8.4."* ]] || { echo "MySQL 8.4 required" >&2; exit 1; }
echo "$version"
rebar3 as test compile
umask 077
work=$(mktemp -d /tmp/card-game-mysql.XXXXXXXX)
socket="$work/mysql.sock"
config="$work/my.cnf"
export MYSQL_TEST_LOGIN_FILE="$work/no-login-file"
port=$(node -e 'const s = require("node:net").createServer()
    s.listen(0, "127.0.0.1", () => { console.log(s.address().port); s.close() })')
cleanup() {
    if [[ -S "$socket" ]]; then
        "$bin/mysqladmin" --defaults-file="$config" shutdown || {
            echo "Check temporary server in $work" >&2
            return 1
        }
    fi
    if [[ -f "$work/mysql.pid" ]]; then
        echo "Server PID file still exists in $work" >&2
        return 1
    fi
    rm -r -- "$work"
}
trap cleanup EXIT
cat > "$config" <<CFG
[mysqld]
basedir="$base"
datadir=$work/data
socket=$socket
pid-file=$work/mysql.pid
log-error=$work/mysql.log
secure-file-priv=NULL
bind-address=127.0.0.1
port=$port
skip-name-resolve
mysqlx=OFF
skip-log-bin
innodb-buffer-pool-size=32M

[client]
protocol=SOCKET
socket=$socket
user=root
CFG
"$bin/mysqld" --defaults-file="$config" --initialize-insecure
"$bin/mysqld" --defaults-file="$config" --skip-networking --daemonize
mysql_cmd=("$bin/mysql" --defaults-file="$config" --batch --skip-column-names)
export CARD_GAME_DB_PASSWORD
CARD_GAME_DB_PASSWORD=$(openssl rand -hex 24)
"${mysql_cmd[@]}" <<SQL
CREATE DATABASE card_game CHARACTER SET utf8mb4;
CREATE USER 'game'@'127.0.0.1' IDENTIFIED BY '$CARD_GAME_DB_PASSWORD';
SQL
migration=apps/card_game_server/priv/sql/001_create_roles.sql
"${mysql_cmd[@]}" -e "CREATE DATABASE incompatible; CREATE TABLE incompatible.roles (role_id INT PRIMARY KEY)"
if "${mysql_cmd[@]}" incompatible < "$migration" 2>"$work/incompatible.log"; then
    echo "Incompatible roles table accepted" >&2
    exit 1
fi
grep -q 'ERROR 3819' "$work/incompatible.log"
[[ $("${mysql_cmd[@]}" incompatible -e 'SELECT COUNT(*) FROM schema_migrations') == 0 ]]
"${mysql_cmd[@]}" card_game < "$migration"
"${mysql_cmd[@]}" card_game -e "INSERT INTO roles (role_id, name, created_at, updated_at) VALUES (101, 'existing', 123, 124)"
"${mysql_cmd[@]}" card_game < "$migration"
echo "Schema applied twice"
admin_password=$(openssl rand -hex 24)
"${mysql_cmd[@]}" <<SQL
GRANT SELECT, INSERT, UPDATE ON card_game.roles TO 'game'@'127.0.0.1';
GRANT SELECT ON card_game.schema_migrations TO 'game'@'127.0.0.1';
ALTER USER 'root'@'localhost' IDENTIFIED BY '$admin_password';
SQL
printf 'password=%s\n' "$admin_password" >> "$config"
"$bin/mysqladmin" --defaults-file="$config" shutdown
"$bin/mysqld" --defaults-file="$config" --daemonize
export TEST_MYSQL_DIR="$work" TEST_MYSQL_BIN="$bin" TEST_MYSQL_PORT="$port"
export ERL_CRASH_DUMP="$work/erl_crash.dump"
scripts/generate_dev_certs.sh "$work/certs" >"$work/certs.log" 2>&1
result=0
for test in run wss; do
    erl -noshell -pa _build/test/lib/*/ebin _build/test/lib/card_game_server/test \
        -s db_integration "$test" -s init stop >>"$work/test.log" 2>&1 || { result=$?; break; }
done
if grep -Fq -f <(printf '%s\n' "$CARD_GAME_DB_PASSWORD" "$admin_password") "$work/test.log"; then
    echo "Unexpected database password in test log" >&2
    exit 1
fi
if (( result != 0 )); then
    cat "$work/test.log" >&2
    exit "$result"
fi
grep 'passed$' "$work/test.log"
echo "Database log check passed"
