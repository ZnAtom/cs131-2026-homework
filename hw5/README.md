# HW5：Oat v2

课程材料获取日期：2026-12-01。

## 已下载的材料

- [完整作业要求](doc/hw5-oatv2.md)：从课程官方页面转换的 Markdown，方便在仓库中阅读。
- [作业要求原始源文件](doc/hw5-oatv2.rst)：课程网站提供的 reStructuredText 原文。
- [Oat v2 语言规范](doc/oat.pdf)：包含语言语法、子类型和类型检查规则。
- [语言规范文本](doc/oat-spec.txt)：由 PDF 提取，方便搜索；公式和推导规则请以 PDF 为准。

官方来源：

- [HW5 作业页面](https://faculty.sist.shanghaitech.edu.cn/cs131/hw5/doc/hw5-oatv2.html)
- [作业要求源文件](https://faculty.sist.shanghaitech.edu.cn/cs131/_sources/hw5/doc/hw5-oatv2.rst.txt)
- [Oat v2 规范 PDF](https://faculty.sist.shanghaitech.edu.cn/cs131/_downloads/2d4da6e5ee94d1772b17c0efe2b26f0b/oat.pdf)

## 起始代码状态

官方页面的 Getting Started 写明：起始代码需要从 Blackboard 下载。公开作业页面没有提供代码压缩包链接，因此当前目录仅包含要求和规范，尚未导入起始代码。取得本课程的 HW5 起始代码后，应将其解压到本目录，并保留 `doc/` 下的课程材料。

## 主要要求

1. 在 `bin/typechecker.ml` 实现子类型判断、类型合法性检查、表达式与语句检查、上下文构建和函数检查。类型系统区分可空引用与非空引用，并支持结构体和函数指针。
2. 在提供的 `bin/frontend.ml` 中补全数组长度、数组初始化、结构体以及 `if?` 空指针检查等功能。框架已提供 HW4 的大部分实现；使用自己的 HW4 前端作为基础前需先咨询课程教师。
3. 提交三个原创测试：针对同一类型推导规则的一正一反两个单元测试，以及一个包含预期输入和输出的 `.oat` 综合测试。综合测试应覆盖结构体、函数指针、可空／非空引用等新特性的非平凡组合，不能过于接近提供的测试。

评分：自动测试 90 分、发布测试用例 5 分、其他小组测试 5 分。无法编译的项目不得分。

完整规则、示例和调试建议以官方要求及语言规范为准。
