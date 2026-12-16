# 假上游用的录制返回

从摩多应用仓库测试里已有的真实 Bangumi 接口返回里摘的（`app/test/fixtures/bangumi/` 和 `moduo_bangumi_recorded.json`，2026-11 录的），没有另外发请求：

- `calendar.json`：`GET /calendar` 里留了 4 部（537738、568244 在小样本库里，511936、567896 不在）。
- `month-2026-10.json`：`GET /v0/subjects?type=2&year=2026&month=10` 里留了 3 部，简介截短、标签只留 5 个。
- `subjects.json`：`GET /v0/subjects/511936`（同样截短）。
- `episodes.json`：`GET /v0/episodes?subject_id=` 的 568244、511936。

资料来自 Bangumi 番组计划（https://bgm.tv/ ），CC BY-SA 3.0。海报图片不用真的：测试里现画纯色 JPEG。
