# LIKE BMH MicroBench

## 目标

用后端内的 microBench 选择 `like_bmh_min_pattern_len` 的默认值。

这个实验只看单字节 `LIKE` 路径的执行成本，不把 `pgbench` 或完整 SQL 执行层的额外开销混进结论里。

## 运行思路

1. 构建并安装 `test_like_bmh` 模块。
2. 启动数据库后，反复设置 `like_bmh_force_mode`。
3. 调用 `test_like_bmh_bench(loops)`，收集 `NOTICE` 输出。
4. 用 `plot_bmh.py` 画图，并从曲线拐点判断默认阈值。

## 输出格式

每个点都会输出一行结构化日志，格式类似：

```text
bmh_bench|round=1|threshold=4|force_mode=1|bmh=on|pos=mid|text_len=512|pattern_len=64|loops=1000|matched=1000|elapsed_ns=123456|ns_per_call=123.45
```

`plot_bmh.py` 依赖这个格式直接解析 CSV。

## 建议实验矩阵

- `text_len`: `1, 2, 4, 8, 16, ... , 16384`
- `pattern_len`: `1, 2, 4, 8, 16, 32, 64, 512, 1024, 2048, 4096, 8192, 16384`
- `pos`: `mid`
- `pos`: `tail`
- `bmh`: `on`
- `bmh`: `off`
- 每个点重复 10 轮
- `loops`: 默认 `1000`

### 画图布局

- `fixed_text_mid.png` / `fixed_text_tail.png`
- `fixed_pattern_mid.png` / `fixed_pattern_tail.png`
- 每张图里可以有多个子图
- 每个子图只画两条折线：`bmh on` 和 `bmh off`
- `fixed_pattern` 采用多行布局，避免所有子图横向排成一排
- `fixed_pattern` 的代表点保留 `512` 和 `1024`，不再使用 `pattern_len=128` 或 `256`
- 主实验序列里也去掉了 `pattern_len=128` 和 `256`，避免图和数据口径不一致
- 横轴使用 `2^n` 风格的对数刻度，子图只从各自的第一个有效点开始

## 怎么跑

先确认扩展已经安装到本地前缀，然后执行：

```bash
bash tasks/bmh/run_bench.sh 'host=/home/antio2/projects/postgresql/.local/run port=55432 dbname=postgres user=postgres' tasks/bmh/out_paper 1000
python3 tasks/bmh/plot_bmh.py tasks/bmh/out_paper/raw.log --outdir tasks/bmh/out_paper
```

## 结论记录

把最终图、原始结果和默认值判断都写回 `results.md`，同时把结论同步到课程笔记里。
