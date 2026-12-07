SELECT 'electrical-layer-pqu-20261207.sql';
-- 上面这条 SELECT 必须留在第一行、不能挪到注释后面：文件若被另存成带 BOM 的 UTF-8，以注释或点命令开头时
-- sqlite3 会把开头一段连同 .bail on、BEGIN; 当成一条出错的语句吞掉，之后就不带事务、出错也不停（sqlite3 3.54.1 实测）。
--
-- 电气自洽层改向：每台机组的电流、功率因数改由有功 P、无功 Q、电压 U 推出（无功作驱动点）
-- 改向前的关系是 P、U、cosφ → Q、I（cosφ 作驱动点），见 electrical-layer-20261127.sql。
-- 只改 point_mapping / point_yc 两张表的数据，不改程序；需要补丁⑨（窄带宽点）、补丁⑩（sqrt/min/max、映射锁定），包 1.0.4 起都带。
--
-- 每台机组改 5 处（四台共：停用 4 条、改 16 条、新增 4 条）：
--   ① 无功映射停用（原 Q = P·tanφ）—— 无功改当驱动点
--   ② 机组有功映射：跟踪偏差的时间基准由 cosφ 换成无功（cosφ 改由有功算出之后，不改就是 P→cosφ→P 的环）
--   ③ 电流映射 3 条：I = √(P²+Q²) / (√3·U)
--   ④ 新增功率因数映射：cosφ = P / √(P²+Q²)
--   ⑤ 带宽：无功四点取 4.5 / 11.25 ±1%，功率因数四点恢复宽限值（派生点不带带宽）
-- 无功基准取一次图 D-01 的额定功率因数 0.8：Q = 0.75 × 铭牌有功（6 MW → 4.5 Mvar，15 MW → 11.25 Mvar）；
-- 带宽 ±1%（6 MW：4.455~4.545，15 MW：11.1375~11.3625），下限不低于 0。cosφ 随之在 0.796~0.803 内起伏（改向前 0.792~0.808）：
--   无功高于基准时有功同时略低，所以低侧比 ±0.003 多出 0.001。
-- 跟踪偏差 = 偏差上限 ×（无功低于基准的百分数），夹在 ±DEV 内（6 MW 机组 ±0.02 MW，15 MW 机组 ±0.045 MW），
-- 与改向前同号：cosφ 高于 0.8（即无功低于基准）时，实发略高于指令。
-- 改完驱动点仍是 7 个：频率 YC502、电压 YC504 / YC904、无功 YC503 / YC603 / YC903 / YC1003；映射 61 行，其中启用 57 条。
--
-- 执行顺序（在已经做过 11-27、11-28 配置的库上）：
--   band-20261127.sql → electrical-layer-20261127.sql → point-units-20261128.sql → 本文件
-- 仿真器停着的时候执行（先备份 data\ems.db）。在仓库根目录下：
--   "发布\对外统一交付物\tools\sqlite3.exe" "发布\对外统一交付物\ems-sim-win-1.0.6\data\ems.db" ".read sim_config/electrical-layer-pqu-20261207.sql"
-- 执行后会打印校验结果。第 6 段是提交前的守卫：整体状态与预期不符时报错退出，事务不提交（.bail on）。
-- 改完整进程重启仿真器才全部生效；之后按运维注记 1 重启 DUT。
-- 重放安全：UPDATE 幂等；INSERT OR REPLACE 按唯一索引 uix_device_target_point(device_name, target_point_code) 覆盖。回滚办法见文末。
-- 注意：gen_electrical_layer.py 生成的仍是改向前的 57 条（cosφ 作驱动点），重新生成之后要再执行本文件。
-- 已知变化：冷启动（DUT 尚未派发，P = 0）时无功已是带宽中心，cosφ = 0、I = Q / (√3·U)，不再是 P = Q = I = 0、cosφ = 0.8；
--          cosφ 映射不带符号，无功不要写成负值。
-- 配套必改：yc_electrical_audit.py 的两条机组判据要换成「cosφ = P/√(P²+Q²)」「I·√3·U = √(P²+Q²)」（与母线判据同形）。
--          原判据 Q = P·tanφ、I·√3·U·cosφ = P 是拿 cosφ 当精确输入写的；改向后 cosφ 由 P、Q 算出、读数舍入到三位小数，
--          再拿它反推无功，15 MW 机组的偏差可达 0.02 Mvar（静止态容差 0.01）。隔离实例实测（2026-12-07）：按「开始」再「停止」
--          之后原脚本 8 次里 7 次误报，2# 无功手写成 7.5 也误报，P = 0 时报"无法计算"；换成新判据后这三种情形全部通过。
.bail on
.timeout 5000
.print 'electrical-layer-pqu-20261207.sql: begin'
BEGIN;

-- 1) 无功映射停用：无功不再由 cosφ 推出（行保留，便于对照和回滚）
UPDATE point_mapping SET enable=0 WHERE device_name='NCS-仿真' AND target_point_code='YC503';
UPDATE point_mapping SET enable=0 WHERE device_name='NCS-仿真' AND target_point_code='YC603';
UPDATE point_mapping SET enable=0 WHERE device_name='NCS-仿真' AND target_point_code='YC903';
UPDATE point_mapping SET enable=0 WHERE device_name='NCS-仿真' AND target_point_code='YC1003';

-- 2) 机组有功映射（既有 4 条）：源点里的 cosφ 换成本机组的无功，跟踪偏差改借无功
UPDATE point_mapping SET source_point_codes='[{"device_name": "PLC-仿真", "point_code": "YS1", "alias": "YS1"}, {"device_name": "NCS-仿真", "point_code": "YC503", "alias": "Q"}]', formula='min(max(min(max(YS1, 0), 6) + min(max(2 * (4.5 - Q) / 4.5, -0.02), 0.02), 0), 6)' WHERE device_name='NCS-仿真' AND target_point_code='YC501';
UPDATE point_mapping SET source_point_codes='[{"device_name": "PLC-仿真", "point_code": "YS4", "alias": "YS4"}, {"device_name": "NCS-仿真", "point_code": "YC603", "alias": "Q"}]', formula='min(max(min(max(YS4, 0), 15) + min(max(4.5 * (11.25 - Q) / 11.25, -0.045), 0.045), 0), 15)' WHERE device_name='NCS-仿真' AND target_point_code='YC601';
UPDATE point_mapping SET source_point_codes='[{"device_name": "PLC-仿真", "point_code": "YS6", "alias": "YS6"}, {"device_name": "NCS-仿真", "point_code": "YC903", "alias": "Q"}]', formula='min(max(min(max(YS6, 0), 15) + min(max(4.5 * (11.25 - Q) / 11.25, -0.045), 0.045), 0), 15)' WHERE device_name='NCS-仿真' AND target_point_code='YC901';
UPDATE point_mapping SET source_point_codes='[{"device_name": "PLC-仿真", "point_code": "YS7", "alias": "YS7"}, {"device_name": "NCS-仿真", "point_code": "YC1003", "alias": "Q"}]', formula='min(max(min(max(YS7, 0), 6) + min(max(2 * (4.5 - Q) / 4.5, -0.02), 0.02), 0), 6)' WHERE device_name='NCS-仿真' AND target_point_code='YC1001';

-- 3) 电流映射（既有 12 条）：源点里的 cosφ 换成本机组的无功
UPDATE point_mapping SET source_point_codes='[{"device_name": "NCS-仿真", "point_code": "YC501", "alias": "P"}, {"device_name": "NCS-仿真", "point_code": "YC503", "alias": "Q"}, {"device_name": "NCS-仿真", "point_code": "YC504", "alias": "Uab"}]', formula='1000 * sqrt(P * P + Q * Q) / (1.7320508075688772 * max(Uab, 0.001))' WHERE device_name='NCS-仿真' AND target_point_code IN ('YC507', 'YC508', 'YC509');
UPDATE point_mapping SET source_point_codes='[{"device_name": "NCS-仿真", "point_code": "YC601", "alias": "P"}, {"device_name": "NCS-仿真", "point_code": "YC603", "alias": "Q"}, {"device_name": "NCS-仿真", "point_code": "YC604", "alias": "Uab"}]', formula='1000 * sqrt(P * P + Q * Q) / (1.7320508075688772 * max(Uab, 0.001))' WHERE device_name='NCS-仿真' AND target_point_code IN ('YC607', 'YC608', 'YC609');
UPDATE point_mapping SET source_point_codes='[{"device_name": "NCS-仿真", "point_code": "YC901", "alias": "P"}, {"device_name": "NCS-仿真", "point_code": "YC903", "alias": "Q"}, {"device_name": "NCS-仿真", "point_code": "YC904", "alias": "Uab"}]', formula='1000 * sqrt(P * P + Q * Q) / (1.7320508075688772 * max(Uab, 0.001))' WHERE device_name='NCS-仿真' AND target_point_code IN ('YC907', 'YC908', 'YC909');
UPDATE point_mapping SET source_point_codes='[{"device_name": "NCS-仿真", "point_code": "YC1001", "alias": "P"}, {"device_name": "NCS-仿真", "point_code": "YC1003", "alias": "Q"}, {"device_name": "NCS-仿真", "point_code": "YC1004", "alias": "Uab"}]', formula='1000 * sqrt(P * P + Q * Q) / (1.7320508075688772 * max(Uab, 0.001))' WHERE device_name='NCS-仿真' AND target_point_code IN ('YC1007', 'YC1008', 'YC1009');

-- 4) 新增功率因数映射 4 条。目标点被映射锁定：不再参与模拟，也不接受人工写值（补丁⑩）
INSERT OR REPLACE INTO point_mapping(device_name, target_point_code, source_point_codes, formula, enable) VALUES ('NCS-仿真', 'YC515', '[{"device_name": "NCS-仿真", "point_code": "YC501", "alias": "P"}, {"device_name": "NCS-仿真", "point_code": "YC503", "alias": "Q"}]', 'P / max(sqrt(P * P + Q * Q), 0.000001)', 1);
INSERT OR REPLACE INTO point_mapping(device_name, target_point_code, source_point_codes, formula, enable) VALUES ('NCS-仿真', 'YC615', '[{"device_name": "NCS-仿真", "point_code": "YC601", "alias": "P"}, {"device_name": "NCS-仿真", "point_code": "YC603", "alias": "Q"}]', 'P / max(sqrt(P * P + Q * Q), 0.000001)', 1);
INSERT OR REPLACE INTO point_mapping(device_name, target_point_code, source_point_codes, formula, enable) VALUES ('NCS-仿真', 'YC915', '[{"device_name": "NCS-仿真", "point_code": "YC901", "alias": "P"}, {"device_name": "NCS-仿真", "point_code": "YC903", "alias": "Q"}]', 'P / max(sqrt(P * P + Q * Q), 0.000001)', 1);
INSERT OR REPLACE INTO point_mapping(device_name, target_point_code, source_point_codes, formula, enable) VALUES ('NCS-仿真', 'YC1015', '[{"device_name": "NCS-仿真", "point_code": "YC1001", "alias": "P"}, {"device_name": "NCS-仿真", "point_code": "YC1003", "alias": "Q"}]', 'P / max(sqrt(P * P + Q * Q), 0.000001)', 1);

-- 5) 带宽：无功四点 ±1%（下限不低于 0），功率因数四点恢复宽限值
UPDATE point_yc SET min_limit=4.455,   max_limit=4.545   WHERE channel_id=2 AND code IN ('YC503', 'YC1003');
UPDATE point_yc SET min_limit=11.1375, max_limit=11.3625 WHERE channel_id=2 AND code IN ('YC603', 'YC903');
UPDATE point_yc SET min_limit=-2147480000, max_limit=2147480000 WHERE channel_id=2 AND code IN ('YC515', 'YC615', 'YC915', 'YC1015');

.print 'guard follows: a UNIQUE constraint error there means unexpected state, nothing is committed'
-- 6) 守卫：整体状态与预期不符时，下面这句会撞主键（id=1 已存在）报错退出，事务不提交
INSERT INTO point_mapping(id, device_name, target_point_code, source_point_codes, formula, enable)
SELECT 1, 'guard', 'guard', '[]', '0', 1
 WHERE NOT (
       (SELECT count(*) FROM point_mapping WHERE enable=0 AND device_name='NCS-仿真'
          AND target_point_code IN ('YC503', 'YC603', 'YC903', 'YC1003')) = 4
   AND (SELECT count(*) FROM point_mapping WHERE enable=1 AND device_name='NCS-仿真'
          AND target_point_code IN ('YC501', 'YC601', 'YC901', 'YC1001') AND formula LIKE '% - Q) / %') = 4
   AND (SELECT count(*) FROM point_mapping WHERE enable=1 AND device_name='NCS-仿真'
          AND target_point_code IN ('YC507', 'YC508', 'YC509', 'YC607', 'YC608', 'YC609',
                                    'YC907', 'YC908', 'YC909', 'YC1007', 'YC1008', 'YC1009')
          AND formula='1000 * sqrt(P * P + Q * Q) / (1.7320508075688772 * max(Uab, 0.001))') = 12
   AND (SELECT count(*) FROM point_mapping WHERE enable=1 AND device_name='NCS-仿真'
          AND target_point_code IN ('YC515', 'YC615', 'YC915', 'YC1015')
          AND formula='P / max(sqrt(P * P + Q * Q), 0.000001)') = 4
   AND (SELECT count(*) FROM point_mapping WHERE enable=1
          AND (source_point_codes LIKE '%YC515%' OR source_point_codes LIKE '%YC615%'
            OR source_point_codes LIKE '%YC915%' OR source_point_codes LIKE '%YC1015%')) = 0
   AND (SELECT count(*) FROM point_yc WHERE channel_id=2 AND min_limit<max_limit AND max_limit-min_limit<=1000) = 7
   AND (SELECT count(*) FROM point_yc WHERE channel_id=2 AND min_limit>=0 AND min_limit<max_limit
          AND code IN ('YC503', 'YC603', 'YC903', 'YC1003')) = 4
 );
COMMIT;
.print 'electrical-layer-pqu-20261207.sql: committed'

-- 校验结果
SELECT 'point_mapping rows (expect 61)=' || count(*) FROM point_mapping;
SELECT 'point_mapping enabled (expect 57)=' || count(*) FROM point_mapping WHERE enable=1;
SELECT 'NCS band points (expect 7)=' || count(*) FROM point_yc WHERE channel_id=2 AND min_limit<max_limit AND max_limit-min_limit<=1000;
SELECT 'unit cosφ still used as a source (expect 0)=' || count(*) FROM point_mapping
 WHERE enable=1 AND (source_point_codes LIKE '%YC515%' OR source_point_codes LIKE '%YC615%'
                  OR source_point_codes LIKE '%YC915%' OR source_point_codes LIKE '%YC1015%');
SELECT code, min_limit, max_limit FROM point_yc WHERE channel_id=2 AND min_limit<max_limit AND max_limit-min_limit<=1000 ORDER BY code;

-- 回滚（恢复到改向前的 57 条，cosφ 作驱动点）：
--   DELETE FROM point_mapping WHERE device_name='NCS-仿真' AND target_point_code IN ('YC515', 'YC615', 'YC915', 'YC1015');
--   UPDATE point_yc SET min_limit=-2147480000, max_limit=2147480000 WHERE channel_id=2 AND code IN ('YC503', 'YC603', 'YC903', 'YC1003');
--   UPDATE point_yc SET min_limit=0.792, max_limit=0.808 WHERE channel_id=2 AND code IN ('YC515', 'YC615', 'YC915', 'YC1015');
--   .read sim_config/electrical-layer-20261127.sql
--   最后一步把 4 条机组有功映射和 49 条派生映射（含 4 条无功映射）改回去，但不会恢复功率因数四点的带宽，所以带宽要在上面单独写回。
--   也可以直接用执行前的备份覆盖 ems.db。
