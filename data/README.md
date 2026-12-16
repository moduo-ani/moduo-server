# data/

导入时用到的、随代码分发的数据。

## TSCharacters.txt（繁→简单字表）

- 来源：OpenCC（Open Chinese Convert，https://github.com/BYVoid/OpenCC ）的 `data/dictionary/TSCharacters.txt`。
- 版本：提交 `5c764a5a886f46eb365656ed91a0410d7162fac6`（2026-09-16，「Update TSCharacters.txt with corrected character mapping (#1492)」）。地址 https://raw.githubusercontent.com/BYVoid/OpenCC/5c764a5a886f46eb365656ed91a0410d7162fac6/data/dictionary/TSCharacters.txt ，2026-11-15 取。
- 文件：104,520 字节，sha256 `9ff46a7d30e5765375eb13d33f2b03a34d298913caf2b120380679f33ae1642d`。4,148 行数据、913 行注释，原样保存，没有改动。
- 许可：Apache License 2.0，全文见 `LICENSE-Apache-2.0.txt`，署名见仓库根目录的 `NOTICE`。
- 怎么用（`lib/catalog/t2s.dart`）：只当数据读。每行是「繁字<TAB>简字 [简字2 …]」：
  - 一个繁体字对多个简体字时，取第一个候选，这也是 OpenCC 自己的默认；
  - 第一个候选就是原字的行等于不转（927 行，多是生僻字，避免显示成方块）；
  - 实际用上 3,221 字，其中 70 个本来有多个候选，只用了第一个。
- 建索引和查询用同一张表，两边总是一致；换表要重新导入。没有这个文件时，归一化跳过繁简这一步，导入照常。

## aliases-manual.tsv（手工别名表）

- 我们自己维护：每行「条目 id<TAB>别名<TAB>说明」，`#` 开头是注释。导入时并进别名表，来源记作 `manual`（另两种来源是 `bangumi` 和 `bangumi-data`）。
- 只补 Bangumi 导出和 bangumi-data 都没有、但发布名或文件夹名里常见的写法；同一条目已有的写法不会重复加。格式不对的行让导入失败，不悄悄跳过。
- 最初收的是金标里没命中的发布名。改完重跑 `dart run tool/golden_eval.dart`。
