# BMH 阈值实验记录

## 实验 1

- 日期：2026-04-26
- 环境：本地 `postgres`，Unix socket，`CC=gcc ./configure --without-icu --without-readline`
- `like_bmh_min_pattern_len` 扫描：`1, 2, 4, 6, 8, 12, 16`
- 结论：`12` 在这轮 microBench 里整体均值最好，`8` 次优，`16` 虽然能避免更短模式的额外开销，但整体不如 `12`

## 图表

- `tasks/bmh/out/bmh_thresholds.png`

## 最终建议

- 默认阈值：`12`
- 依据：在 hit / miss / escape 三类 case 上，`12` 的综合均值最低，而且保留了比 `1/2/4` 更好的短模式保护。


## 实验 2

- 数据目录：`tasks/bmh/out3/`
- 矩阵：`text_len` × `pattern_len` × `threshold` × `pos`
- 图：`tasks/bmh/out3/bmh_matrix.png`
- 观察：`bmh=on` 和 `bmh=off` 在长文本上差异显著，`tail` 与 `random` 的收益形态不同；不能只靠单一阈值的一维均值选值。
- 结论：这轮实验更适合用来画出收益边界，而不是直接宣布唯一最优阈值。`12` 仍然是保守的默认起点，但需要结合真实查询分布再定。

## 实验 3

- 日期：2026-04-26
- 数据目录：`tasks/bmh/out_paper/`
- 设计：
  - `text_len`：`1, 2, 4, 8, 16, ... , 16384`
  - `pattern_len`：`1, 2, 4, 8, 16, ... , 16384`
  - `pos`：`random` / `tail`
  - `bmh`：`on` / `off`
  - 每个点重复 10 轮取平均
- 图：
  - `tasks/bmh/out_paper/fixed_text_random.png`
  - `tasks/bmh/out_paper/fixed_text_tail.png`
  - `tasks/bmh/out_paper/fixed_pattern_random.png`
  - `tasks/bmh/out_paper/fixed_pattern_tail.png`
- 观察：
  - `tail` 场景下，`bmh on` 通常在 `pattern_len >= 16` 后开始明显优于 `off`。
  - `random` 场景下，短 pattern 波动更大，但在较长 `pattern_len` 上 `on` 仍然更稳定。
  - `text_len` 变长后，`off` 的代价增长更快，`on/off` 的差距会被放大。
- 结论：
  - 这轮实验更适合作为默认值选择的论文式证据。
  - 若只给一个保守默认值，`12` 仍然是合理的折中点，但更严格地看，`16` 以后 BMH 的收益已经更稳定。
