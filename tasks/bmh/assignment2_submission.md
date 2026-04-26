# 作业2：在 PostgreSQL `LIKE` 中实现 Boyer-Moore-Horspool 搜索优化

## 1. 设计目标

`LIKE` 匹配并非单纯的定长字符串搜索问题。其模式串同时包含普通字面量、`%`、`_` 以及转义字符，因此不能直接以某一固定字符串匹配算法整体替换现有实现。较为合理的思路，是在保持原有递归匹配语义不变的前提下，仅对 `%` 分支中的候选位置定位过程进行优化。

PostgreSQL 现有 `LIKE` 匹配器在遇到 `%` 时，会顺序枚举后续文本中的潜在起点，并在每个起点处递归验证剩余模式。该策略能够保证语义正确，但当 `%` 后紧跟较长连续字面量时，逐字节试探会带来大量冗余比较。基于这一观察，本文的设计目标归纳如下：

1. 保留原有 `LIKE` 的语义与递归框架；
2. 在 `%` 后存在足够长普通字面量时，用 Boyer-Moore-Horspool（BMH）替代顺序试探；
3. 通过实验确定一个适合作为默认值的 `like_bmh_min_pattern_len`；
4. 当字面量过长时引入工程化上限，避免 BMH 预处理成本反向拖慢查询。

## 2. 原理分析

### 2.1 `LIKE` 中适合 BMH 的部分

若模式形如：

```sql
LIKE '%abcdef%'
LIKE '%abcdef%xyz'
```

则 `%` 之后的前缀 `abcdef` 可以视为一段连续字面量。原始算法需要从当前位置开始逐字节试探，而本文实现则先抽取该字面量，再利用 BMH 在文本中定位其下一个候选出现位置；一旦命中，仍回到 `MatchText()` 对剩余模式执行递归验证，从而保持与原实现完全一致的匹配语义。

因此，BMH 在本文中的作用并非替代整个 `LIKE` 匹配器，而是作为 `%` 分支中的候选位置加速机制。

### 2.2 触发条件

优化只在以下条件同时满足时触发：

1. 当前处于单字节、大小写敏感的 `LIKE` 路径；
2. 当前处理的是 `%` 分支；
3. `%` 后能够提取出连续字面量；
4. 字面量长度不小于 `like_bmh_min_pattern_len`；
5. 若采用工程实现，则字面量长度还必须小于 `like_bmh_max_pattern_len`。

最后一条来自实验现象：当字面量长度持续增大时，BMH 的 skip table 初始化成本以及长字面量比较成本会逐步上升，在部分负载下甚至出现性能退化。因此，工程实现中有必要引入额外上限，使其在超大模式区间自动回退到原始扫描策略。

## 3. 实现

### 3.1 参数控制

为便于控制优化行为并开展对比实验，系统中增加了四个与 BMH 相关的全局参数：

```c
PGDLLIMPORT int like_bmh_min_pattern_len = 4;
PGDLLIMPORT int like_bmh_force_mode = -1;
PGDLLIMPORT int like_bmh_max_pattern_len = 1024;
PGDLLIMPORT int like_bmh_bench_position = -1;
```

这四个参数的作用分别为：

1. `like_bmh_min_pattern_len` 控制 BMH 的最小触发长度；
2. `like_bmh_force_mode` 用于实验时强制开关 BMH；
3. `like_bmh_max_pattern_len` 表示工程实现的上限；
4. `like_bmh_bench_position` 用于 benchmark 选择 `mid`、`random`、`tail` 三类负载。

对应的 GUC 注册如下：

```c
{
	{"like_bmh_force_mode", PGC_USERSET, DEVELOPER_OPTIONS,
		gettext_noop("Forces LIKE Boyer-Moore-Horspool optimization on or off."),
		gettext_noop("Use -1 for automatic threshold-based behavior, 0 to disable it, and 1 to force it on."),
		GUC_NOT_IN_SAMPLE
	},
	&like_bmh_force_mode,
	-1, -1, 1,
	NULL, NULL, NULL
},
{
	{"like_bmh_max_pattern_len", PGC_USERSET, DEVELOPER_OPTIONS,
		gettext_noop("Sets the upper literal length limit for the engineering BMH implementation."),
		gettext_noop("When the extracted literal length reaches this limit, the BMH shortcut is skipped."),
		GUC_NOT_IN_SAMPLE
	},
	&like_bmh_max_pattern_len,
	1024, 0, 1000000,
	NULL, NULL, NULL
},
{
	{"like_bmh_min_pattern_len", PGC_USERSET, DEVELOPER_OPTIONS,
		gettext_noop("Sets the minimum literal length needed to enable LIKE Boyer-Moore-Horspool optimization."),
		gettext_noop("Applies to the case-sensitive single-byte LIKE matcher."),
		GUC_NOT_IN_SAMPLE
	},
	&like_bmh_min_pattern_len,
	4, 1, 1024,
	NULL, NULL, NULL
},
```

### 3.2 字面量抽取与 BMH 搜索

实现过程中，首先需要从 `%` 之后提取连续字面量；若该字面量包含转义字符，则必须先构造一份完成去转义处理的缓冲区。随后，系统基于该字面量建立 BMH 的 skip table，并在待匹配文本中执行搜索。

```c
static bool
SB_LikeBuildLiteral(const char *p, int plen,
					const char **literal, int *literal_len, char **literal_buf)
{
	const char *scan = p;
	int			scanlen = plen;
	int			len = 0;
	bool		found_escape = false;

	while (scanlen > 0)
	{
		if (*scan == '\\')
		{
			found_escape = true;
			scan++;
			scanlen--;
			if (scanlen <= 0)
				ereport(ERROR,
						(errcode(ERRCODE_INVALID_ESCAPE_SEQUENCE),
						 errmsg("LIKE pattern must not end with escape character")));
			len++;
			scan++;
			scanlen--;
		}
		else if (*scan == '%' || *scan == '_')
			break;
		else
		{
			len++;
			scan++;
			scanlen--;
		}
	}

	if (len < like_bmh_min_pattern_len)
		return false;

	*literal_len = len;
	*literal_buf = NULL;

	if (!found_escape)
	{
		*literal = p;
		return true;
	}

	*literal_buf = palloc(len);
	*literal = *literal_buf;

	scan = p;
	scanlen = plen;
	len = 0;
	while (scanlen > 0)
	{
		if (*scan == '\\')
		{
			scan++;
			scanlen--;
			(*literal_buf)[len++] = *scan++;
			scanlen--;
		}
		else if (*scan == '%' || *scan == '_')
			break;
		else
			(*literal_buf)[len++] = *scan++;
		scanlen = plen - (scan - p);
	}

	return true;
}

static const char *
SB_BMHLiteralSearch(const char *text, int textlen,
					const char *literal, int literal_len)
{
	int			skip[256];
	int			offset;
	int			idx;

	if (literal_len <= 0 || textlen < literal_len)
		return NULL;

	for (idx = 0; idx < lengthof(skip); idx++)
		skip[idx] = literal_len;

	for (idx = 0; idx < literal_len - 1; idx++)
		skip[(unsigned char) literal[idx]] = literal_len - idx - 1;

	offset = 0;
	while (offset <= textlen - literal_len)
	{
		unsigned char last = (unsigned char) text[offset + literal_len - 1];

		if (last == (unsigned char) literal[literal_len - 1] &&
			memcmp(text + offset, literal, literal_len - 1) == 0)
			return text + offset;

		offset += skip[last];
	}

	return NULL;
}
```

这一部分体现出两个关键点。其一，`LIKE` 中引入的 BMH 并不直接作用于原始模式串，而只作用于 `%` 之后的连续字面量。其二，若字面量中包含转义字符，则必须先完成语义等价的解码，否则 skip table 将建立在错误的字节序列之上。

### 3.3 在 `%` 分支中接入 BMH

优化逻辑的接入点位于 `like_match.c` 的 `%` 分支。当当前场景满足 BMH 的触发条件时，系统首先尝试抽取连续字面量；若工程实现进一步判定该字面量已经超过上限，则显式回退到原始顺序扫描逻辑；否则进入 BMH 搜索，并在找到候选位置后继续调用 `MatchText()` 完成后续模式验证。

```c
#if LIKE_BMH_ENABLED
if ((like_bmh_force_mode > 0 ||
	 (like_bmh_force_mode < 0 &&
	  like_bmh_min_pattern_len > 0)) &&
	!(locale && !locale->deterministic))
{
	const char *literal = NULL;
	char	   *literal_buf = NULL;
	int			literal_len = 0;

	if (SB_LikeBuildLiteral(p, plen, &literal, &literal_len,
							&literal_buf))
	{
		if (like_bmh_force_mode < 0 &&
			like_bmh_max_pattern_len > 0 &&
			literal_len >= like_bmh_max_pattern_len)
		{
			if (literal_buf)
				pfree(literal_buf);
			goto bmh_disabled;
		}

		const char *search_start = t;
		int			search_len = tlen;

		while (search_len >= literal_len)
		{
			const char *match = SB_BMHLiteralSearch(search_start,
												   search_len,
												   literal,
												   literal_len);

			if (match == NULL)
			{
				if (literal_buf)
					pfree(literal_buf);
				return LIKE_ABORT;
			}

			if (match > search_start)
			{
				search_len -= match - search_start;
				search_start = match;
			}

			{
				int matched = MatchText(search_start, search_len,
										p, plen, locale);

				if (matched != LIKE_FALSE)
				{
					if (literal_buf)
						pfree(literal_buf);
					return matched;
				}
			}

			search_start++;
			search_len--;
		}

		if (literal_buf)
			pfree(literal_buf);
		return LIKE_ABORT;
	}
}
#endif
bmh_disabled:
```

该段代码保证了优化路径的可退化性：当模式过短、无法抽取稳定字面量、排序规则不适用，或者字面量过长时，系统都会回到 PostgreSQL 原有的 `%` 分支处理逻辑。

### 3.4 基准程序实现

为了尽量剥离 SQL 执行器、解析器以及客户端通讯带来的额外噪声，本文采用后端内部 micro-benchmark，直接循环调用 `bytealike()`。其中，`make_haystack()` 负责构造三类典型文本分布：模式位于中部、随机位置和尾部。

```c
typedef enum
{
	LIKE_BMH_POS_MID,
	LIKE_BMH_POS_RANDOM,
	LIKE_BMH_POS_TAIL,
} like_bmh_position;

static char *
make_haystack(int text_len, int pattern_len, like_bmh_position pos, uint64 seed)
{
	char   *text = make_repeated_string('x', text_len);
	int     prefix_len;
	int     slot;
	pg_prng_state prng;

	pg_prng_seed(&prng, seed);
	prefix_len = Max(0, text_len - pattern_len - 2);
	if (pos == LIKE_BMH_POS_TAIL)
		slot = prefix_len;
	else if (pos == LIKE_BMH_POS_RANDOM)
		slot = (int) (pg_prng_uint32(&prng) % (prefix_len + 1));
	else
		slot = prefix_len / 2;

	memcpy(text + slot, "ab", 2);
	memset(text + slot + 2, 'c', pattern_len);
	memset(text + slot + 2 + pattern_len, 'y', text_len - slot - 2 - pattern_len);
	return text;
}
```

计时逻辑如下。实验分别比较三条曲线：`bmh on`、`bmh off` 以及带上限回退的工程实现 `engineer`。每个配置重复 10 轮，并记录平均单次调用耗时。

```c
static void
run_case(int text_len, int pattern_len, const char *posname,
         int threshold, int force_mode, int loops, int round_no)
{
	bytea *haystack;
	bytea *pattern;
	instr_time start, end, elapsed;
	int64 matches = 0;

	/* ... 构造 bytea 形式的 haystack 与 pattern ... */

	INSTR_TIME_SET_CURRENT(start);
	for (int i = 0; i < loops; i++)
	{
		Datum result = DirectFunctionCall2(bytealike,
									   PointerGetDatum(haystack),
									   PointerGetDatum(pattern));
		matches += DatumGetBool(result) ? 1 : 0;
	}
	INSTR_TIME_SET_CURRENT(end);
	elapsed = end;
	INSTR_TIME_SUBTRACT(elapsed, start);

	elog(NOTICE,
		 "bmh_bench|round=%d|threshold=%d|force_mode=%d|bmh=%s|pos=%s|text_len=%d|pattern_len=%d|loops=%d|matched=%ld|elapsed_ns=%.0f|ns_per_call=%.2f",
		 round_no,
		 threshold,
		 force_mode,
		 force_mode > 0 ? "on" : (force_mode == 0 ? "off" : "engineer"),
		 posname,
		 text_len,
		 pattern_len,
		 loops,
		 (long) matches,
		 INSTR_TIME_GET_DOUBLE(elapsed) * 1000000000.0,
		 INSTR_TIME_GET_DOUBLE(elapsed) * 1000000000.0 / loops);
}
```

## 4. 实验设计

### 4.1 实验目的

实验的目标并非仅仅证明 BMH 在若干场景下能够获得加速，而是希望回答以下两个更具判别性的问题：

1. 在不同文本长度、模式长度和命中位置下，`bmh on` 相对 `bmh off` 的收益边界在哪里；
2. 结合这些收益边界，`like_bmh_min_pattern_len` 应该设置为多少才能兼顾收益与稳健性。

### 4.2 实验设置

实验采用后端内部 micro-benchmark，直接调用 `bytealike()`。全部测试围绕以下四个因子展开：

1. **文本长度 `text_len`**：采用指数递增尺度，覆盖短文本到长文本；
2. **字面量长度 `pattern_len`**：采用指数递增尺度，并额外保留 `512` 与 `1024` 这两个大模式点，用于观察超长字面量区间；
3. **BMH 模式**：分别测试 `bmh on`、`bmh off` 和带上限回退的工程实现 `engineer`；
4. **模式位置**：分别测试 `mid`、`random` 和 `tail` 三类负载。

为降低测量抖动，每个实验点均重复 10 轮并取平均值。考虑到 `random` 位置本身具有更强波动性，其循环次数提高到 `100000`；`mid` 与 `tail` 则使用 `1000` 次循环即可获得相对稳定的数据。

从结果展示方式看，实验分为两组：

1. **固定 `text_len`**：横轴为 `pattern_len`，考察字面量增长时 BMH 的收益变化；
2. **固定 `pattern_len`**：横轴为 `text_len`，考察文本增长时 BMH 的收益变化。

每个子图仅包含三条折线，分别对应 `bmh on`、`bmh off` 和 `engineer`。

## 5. 实验结果与分析

### 5.1 固定 `text_len` 的结果

![固定 `text_len` 的 3×3 对比结果](fixed_text_all.png)

图中以三行分别表示 `mid`、`random` 和 `tail` 三类负载，以三列分别表示 `text_len = 512`、`4096` 与 `16384`。每个子图均比较 `bmh on`、`bmh off` 以及带上限回退的工程实现 `engineer` 三条曲线。整体来看，在较短字面量区间内，三条曲线通常较为接近，说明此时 BMH 的预处理开销尚未被跳跃式搜索收益完全抵消；而随着 `pattern_len` 增长，`bmh on` 与 `engineer` 普遍低于 `bmh off`，表明 BMH 的优势主要集中在中长字面量区间。

进一步比较三行负载可以发现，`tail` 场景中的收益最为稳定，原因在于模式接近文本尾部时，顺序试探需要在大量前缀位置上执行无效比较，而 BMH 可以通过 skip table 快速越过不可能命中的位置。`mid` 场景次之，`random` 场景则具有更高波动，但在长字面量区间仍保留总体优势。与此同时，随着字面量继续增大，部分子图中的纯 `bmh on` 曲线会再次抬升，而 `engineer` 曲线则整体更为平滑，这说明为工程实现设置上限是必要的，它能够在保留主要收益区间的同时，规避极长字面量带来的性能退化。

### 5.2 固定 `pattern_len` 的结果

#### `mid` 负载

![固定 `pattern_len`，`mid` 负载](fixed_pattern_mid.png)

在固定字面量长度的前提下，随着文本长度增长，`bmh off` 的开销近似线性上升，而 `bmh on` 的增长斜率相对更缓。这表明，当 `text_len` 进一步增大时，BMH 相比顺序扫描更能体现跳跃式搜索的优势。该现象在较大的 `pattern_len` 子图中尤为清晰，说明文本越长、字面量越长，BMH 的收益越容易稳定显现。

#### `random` 负载

![固定 `pattern_len`，`random` 负载](fixed_pattern_random.png)

在 `random` 场景中，短模式区间的三条曲线较为接近，说明此时是否启用 BMH 的影响有限；而当 `pattern_len` 增大后，`bmh on` 相对 `bmh off` 逐渐表现出优势。需要注意的是，部分大模式子图中 `bmh on` 在超长字面量处再次抬升，这与固定 `text_len` 的观察结果一致，表明“过长字面量导致 BMH 退化”并非单一图像中的偶然现象，而是多类负载共同反映出的工程性问题。

#### `tail` 负载

![固定 `pattern_len`，`tail` 负载](fixed_pattern_tail.png)

在 `tail` 场景中，随着文本长度增加，`bmh on` 几乎始终优于 `bmh off`，这说明 BMH 对长文本尾部匹配尤其有效。与此同时，工程实现与纯 `bmh on` 在中等字面量区间内基本保持一致，而在极长字面量区间则更接近或优于纯 `bmh on`。这表明上限机制并不会破坏 BMH 的主要收益区间，反而能够规避其在极端大模式下的退化。

### 5.3 默认值选择

综合上述结果，可以得到两个结论。

第一，`like_bmh_min_pattern_len` 不宜设置过小。对于较短字面量，skip table 初始化以及额外控制流所带来的开销会抵消甚至超过 BMH 的收益，并可能在短文本场景下造成退化。第二，BMH 的优势主要集中在中长字面量区间，且在较长文本与 `tail` 负载中表现得最为稳定。

因此，本次实验给出的推荐默认值为：

```text
like_bmh_min_pattern_len = 16
```

这一取值相较更激进的设置更为保守，能够避免短模式区间的不必要开销，同时在大多数中长模式场景下保留 BMH 的主要收益。

对于提交版本中的工程实现，还应进一步引入上限：

```text
like_bmh_max_pattern_len = 512
```

其原因在于，当字面量长度继续增长到 `512` 以上后，多组实验均观察到了纯 BMH 的退化趋势。将 `512` 设为工程上限后，`engineer` 曲线在多数图中都比无上限的 `bmh on` 更为稳健，因此更适合作为最终提交版本中的实际策略。

## 6. 结论

本文未尝试重写 PostgreSQL 的整个 `LIKE` 匹配器，而是在保持原有语义不变的前提下，将 Boyer-Moore-Horspool 搜索引入 `%` 分支中的连续字面量定位过程。实验结果表明，这种局部替换策略能够在较长字面量和较长文本场景下有效降低匹配开销，同时保持与原始递归匹配逻辑一致的行为。

实验同时说明，BMH 并非对所有模式长度都无条件有利。对于短字面量，其收益有限；对于超长字面量，又可能因预处理和比较成本上升而出现退化。因此，提交版本不宜采用“始终启用 BMH”的策略，而应使用带上下界约束的实现方式：以 `like_bmh_min_pattern_len = 16` 作为默认触发阈值，并以 `like_bmh_max_pattern_len = 512` 作为工程回退上限。该策略既能够保留 BMH 在主要收益区间内的性能优势，也能规避其在极端大模式下的性能风险。
