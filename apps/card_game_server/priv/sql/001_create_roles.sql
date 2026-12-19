-- 在目标游戏库中执行。MySQL DDL 会隐式提交，建表完成后才记录版本。
CREATE TABLE IF NOT EXISTS schema_migrations (
    version INT UNSIGNED NOT NULL PRIMARY KEY,
    applied_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CHECK (version > 0)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS roles (
    role_id BIGINT UNSIGNED NOT NULL PRIMARY KEY,
    name VARCHAR(64) NOT NULL,
    level INT UNSIGNED NOT NULL DEFAULT 1,
    exp BIGINT UNSIGNED NOT NULL DEFAULT 0,
    created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL,
    version BIGINT UNSIGNED NOT NULL DEFAULT 1,
    CHECK (role_id > 0),
    CHECK (level > 0),
    CHECK (version > 0)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- IF NOT EXISTS 不会校验旧表。遇到不兼容的字段或主键时让版本写入失败。
INSERT INTO schema_migrations (version)
SELECT IF(COUNT(*) = 7
    AND (SELECT COUNT(*) FROM information_schema.statistics
         WHERE table_schema = DATABASE() AND table_name = 'roles' AND index_name = 'PRIMARY') = 1
    AND (SELECT engine FROM information_schema.tables
         WHERE table_schema = DATABASE() AND table_name = 'roles') = 'InnoDB', 1, 0)
FROM information_schema.columns
WHERE table_schema = DATABASE() AND table_name = 'roles'
  AND is_nullable = 'NO'
  AND (
    (column_name = 'role_id' AND column_type = 'bigint unsigned' AND column_key = 'PRI')
    OR (column_name = 'name' AND column_type = 'varchar(64)' AND character_set_name = 'utf8mb4')
    OR (column_name = 'level' AND column_type = 'int unsigned')
    OR (column_name IN ('exp', 'version') AND column_type = 'bigint unsigned')
    OR (column_name IN ('created_at', 'updated_at') AND column_type = 'bigint')
  )
ON DUPLICATE KEY UPDATE version = schema_migrations.version;
