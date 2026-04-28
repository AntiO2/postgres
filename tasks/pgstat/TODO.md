# pgstat 专用测试套件 TODO

## 目标

为 `pgstat` 构建一套专用测试套件，优先覆盖 **cumulative stats**，降低当前统计测试对 `pg_sleep()`、脆弱时序和难解释副作用的依赖，使 relation/function/database/SLRU 统计的断言更稳定、更易调试。

当前工作分支：

```text
feat/pgstat-tests
```

当前基线：

```text
REL_18_3
```

## 背景与讨论结论

任务来源于邮件讨论：

- <https://www.postgresql.org/message-id/20141216142937.GX1768@alvh.no-ip.org>

该讨论的关键结论有三点：

1. `pg_regress` 并不适合严谨地验证统计计数器更新。
2. 现有测试之所以还能工作，主要是因为目前没有对统计路径施加足够强的压力。
3. 如果要补 `TRUNCATE` 等统计相关行为，更合理的方向不是继续堆叠零散 case，而是建立专门的 pgstat 测试框架。

因此，这个任务的目标不是“再补几条 `stats.spec`”，而是抽出一套可复用的 stats 测试方法，并将最脆弱、最依赖时序运气的统计 case 迁入新框架。

## 现有测试现状

当前与 pgstat 直接相关的测试主要分布在以下位置：

1. `src/test/isolation/specs/stats.spec`
   - 体量很大，覆盖 function stats、relation stats、SLRU stats、snapshot consistency、2PC 等。
   - 当前是最主要的 cumulative stats 验证入口。
   - 问题在于 case 耦合重、调试成本高、断言来源不总是足够单一。
2. `src/test/recovery/t/029_stats_restart.pl`
   - 覆盖 stats 文件持久化、crash 后丢弃、重启后的恢复与 reset 行为。
3. `src/test/recovery/t/030_stats_cleanup_replica.pl`
   - 覆盖复制与清理相关 stats 行为。
4. `src/test/subscription/t/026_stats.pl`
   - 覆盖 subscription 场景下的统计。

这些测试说明 PostgreSQL 已经有不少 stats 相关覆盖，但并没有一个专门面向“稳定验证 stats counter”的统一测试入口。

## 第一阶段范围

第一阶段只做 **cumulative stats** 专用测试套件，不尝试一次性统一所有 `pg_stat_*` 家族。

优先覆盖：

1. relation stats
   - `SELECT`
   - `INSERT`
   - `UPDATE`
   - `DELETE`
   - `TRUNCATE`
   - `DROP`
   - `RESET`
2. function stats
   - 调用次数
   - 总时间 / 自身时间
   - `pg_stat_reset_single_function_counters()`
   - drop/recreate 与 pending stats 不复活
3. database stats
   - connect/disconnect
   - commit/rollback
   - tempfile
   - deadlock
4. SLRU stats
   - 保留 `LISTEN/NOTIFY` 触发 `notify` SLRU 统计增量的思路

暂不纳入第一阶段：

1. `pg_stat_activity`
2. `pg_stat_io`
3. recovery/subscription 全量统一迁移
4. 非 cumulative stats 视图的全家桶测试

## 套件设计约束

新套件需要满足以下约束：

1. 不以固定 `pg_sleep()` 作为主要同步手段。
2. 允许显式 flush stats，并轮询等待目标统计值到位。
3. 每个断言都要能解释为“该结果只能由本 case 导致”，避免多个 side effect 叠加后才恰好得到预期值。
4. 测试失败时输出前后统计快照、对象 OID、等待超时点，便于定位。
5. 支持至少单连接与双连接场景，因为很多 stats 问题与并发、drop、2PC、snapshot consistency 直接相关。

## 实施 TODO

### Phase 1: 盘点并抽象现有测试行为

- [ ] 逐段整理 `src/test/isolation/specs/stats.spec` 中已有场景，按以下类别分组：
  - function stats
  - relation stats
  - snapshot consistency
  - 2PC
  - SLRU stats
- [ ] 标记哪些 case 最依赖 `flush + sleep + side effects`，作为首批迁移对象。
- [ ] 梳理 recovery/subscription 中哪些测试与新的 cumulative stats harness 重叠，哪些应继续保留在原位置。

### Phase 2: 设计专用 harness

- [x] 选择测试形态，采用新的 Perl harness，而不是继续扩张 isolation spec。
- [ ] 定义最小辅助能力：
  - 启动 cluster
  - 建立多连接
  - 强制 flush stats
  - 读取某类 stats 的当前快照
  - 轮询等待某个计数达到预期
  - 比较前后增量
- [ ] 明确断言接口：
  - 断言某计数等于预期值
  - 断言某计数大于先前值
  - 断言 drop 后统计项不存在
  - 断言 reset 后计数清零或重置时间变化

### Phase 3: 首批迁移 case

- [ ] relation stats:
  - [x] `TRUNCATE` 导致统计变化的稳定验证
  - [ ] drop 后 pending stats 不复活
  - [ ] `track_counts` 开关生效
- [ ] function stats:
  - [x] 调用计数和耗时累积
  - [x] `pg_stat_reset_single_function_counters()`
  - [x] drop/recreate 的基础清理场景
- [ ] SLRU stats:
  - [x] `notify` 的统计增量验证

### Phase 4: 清理与收敛

- [ ] 迁出后，删除或降级 `stats.spec` 中重复且更脆弱的 case。
- [ ] 保留 `stats.spec` 中 isolation tester 更擅长表达的并发语义测试，仅移走明显适合专用 harness 的计数器验证。
- [ ] 形成一份“哪类 stats 用哪套测试工具验证”的约定，避免后续继续把新计数器 case 堆进旧 spec。

## 第一批验收标准

第一阶段完成时，应满足以下标准：

1. 仓库中出现新的 pgstat 专用测试入口。
2. 新入口能够稳定验证至少一个 `TRUNCATE` 统计场景。
3. 新入口能够稳定验证至少一个 function stats reset/drop 场景。
4. 新入口能够稳定验证至少一个 SLRU 统计增量场景。
5. `src/test/isolation/specs/stats.spec` 中至少有一部分最脆弱 case 被迁出或不再承担唯一覆盖责任。

## 当前实现倾向

当前更倾向于以下实现策略：

1. 用新的 Perl 测试 harness 作为第一版专用框架。
2. 先聚焦 cumulative stats，不把 `pg_stat_activity` / `pg_stat_io` 一次性卷入。
3. 先把 `TRUNCATE` 作为最小可交付切入点，因为它正是邮件讨论中直接涉及的 case。
4. 保留 recovery/subscription 各自已有的测试文件，不在第一阶段进行大规模合并。

## 当前进展

已经完成的内容：

1. 新增 `src/test/modules/test_pgstat/`，以 TAP harness 作为新的专用测试入口。
2. 新增 `t/001_cumulative.pl`，首批覆盖：
   - relation stats 的 `TRUNCATE + 2PC` 场景
   - function stats 的调用计数、耗时、reset 和 drop 清理场景
   - `pg_stat_slru` 中 `notify` 的统计增量场景
3. 已将模块接入 `src/test/modules/Makefile` 和 `src/test/modules/meson.build`。

当前验证阻塞：

1. 这棵树未启用 `--enable-tap-tests`，因此 `make check` 不会执行 TAP。
2. 当前环境缺少 Perl 模块 `IPC::Run`，无法直接在本机解释执行 `PostgreSQL::Test::Cluster` 相关脚本。
3. 本地 `.local/pgsql` 运行时环境不完整，无法稳定拉起一个独立实例做手工验证。
