-- 单机版首次部署时创建四个业务库（postgres 容器初始化时自动执行）
CREATE DATABASE yiyi_config  OWNER yiyi;
CREATE DATABASE yiyi_user    OWNER yiyi;
CREATE DATABASE yiyi_media   OWNER yiyi;
CREATE DATABASE yiyi_storage OWNER yiyi;
