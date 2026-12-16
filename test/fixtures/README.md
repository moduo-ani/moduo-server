# 测试样本

- `mini-dump.zip`：从 Bangumi 2026-11-10 的数据导出（https://github.com/bangumi/Archive ）里摘的 50 部动画条目，连同它们的章节、两头都在样本里的关系、制作人员、角色和声优，以及这些用到的人物和角色；另有其中几部改编自的轻小说条目（只留名字、平台和前几个标签，判断轻小说改用）。人物和角色的简介截到前 80 个字。成员名和真实导出一样（`subject.jsonlines`、`episode.jsonlines`、`subject-relations.jsonlines`、`person.jsonlines`、`character.jsonlines`、`subject-persons.jsonlines`、`subject-characters.jsonlines`、`person-characters.jsonlines`）。资料来自 Bangumi 番组计划（https://bgm.tv/ ），CC BY-SA 3.0；我们只做了挑选、截短和重新打包。
- `bangumi-data-mini.json`：bangumi-data（https://github.com/bangumi-data/bangumi-data ）里对得上这 50 部的条目，CC BY 4.0。
- 用 `dart run tool/make_fixture.dart <导出 zip> <bangumi-data 的 data.json>` 重新生成。
