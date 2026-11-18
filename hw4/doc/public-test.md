# 公开测试案例：CRC 单比特纠错

源文件：[crc_repair.oat](../hw4programs/crc_repair.oat)。命令行参数为空。

程序用生成多项式 `0x107` 为 `Oat-v1!` 的每个字节产生 16 位码字，在确定的位置翻转一个 bit，再通过 syndrome 为零的候选恢复原始字节。它随后验证恢复结果，并计算校验和。算法和输入均为本次新增，区别于提供的排序、搜索、生命游戏等案例。

标准输出为以下文本，末尾没有换行，进程退出码为 `0`：

```text
CRC repair: Oat-v1!|74|47|734718073
```

数字依次是 `0x1234` 除以 `0x107` 的多项式余数、七次注入错误的 bit 位置之和，以及恢复字节序列的递归校验和。独立参考程序见 [crc_repair_oracle.py](../test/crc_repair_oracle.py)，可用 `python3 test/crc_repair_oracle.py` 运行；该参考程序打印结果后会额外输出一个换行，Oat 程序本身不输出这个换行。

测试覆盖全局字符串和嵌套数组、空数组、默认初始化的布尔数组、位运算、动态移位、多初始化声明的 `for`、提前返回、递归、数组作为函数返回值，以及函数调用结果作为赋值左侧。使用的数组索引合法，没有依赖越界行为或 HW5 功能。

在 `hw4` 下复现：

```sh
bash tools/run-in-docker.sh make
bash tools/run-in-docker.sh ./oatc --clang -o output/crc-clang hw4programs/crc_repair.oat bin/runtime.c
bash tools/run-in-docker.sh ./output/crc-clang
bash tools/run-in-docker.sh ./oatc -o output/crc-hw3 hw4programs/crc_repair.oat bin/runtime.c
bash tools/run-in-docker.sh ./output/crc-hw3
```

如果接入课程的 `executed_oat_file`，使用：

```ocaml
("hw4programs/crc_repair.oat", "", "CRC repair: Oat-v1!|74|47|7347180730")
```

这里最后一个 `0` 是测试框架拼接的退出码，不属于标准输出。机器可读的输入输出记录见 [public-test.json](public-test.json)。自定义测试套件已使用 clang 和提供的 HW3 后端分别运行这个案例。

作业要求公开发布该测试并人工评分。当前已备齐本地文件及期望结果，尚未向课程平台或远程仓库发布；应按课程指定渠道发布，代码提交 ZIP 本身不能替代这一环节。
