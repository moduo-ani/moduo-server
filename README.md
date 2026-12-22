# moduo-server

Moduo 的服务端，第一步提供番剧资料：从 Bangumi 每周公开的数据导出建一个只含动画的 SQLite 库，供摩多客户端搜索和取条目。现在有导入、命令行搜索、`/v1` HTTP 接口、补封面和海报、每日增量、每周重建，已经部署在 `api.moduo.tv`（部署文件见 `deploy/`）。

- 导入：`dart run bin/catalog.dart import --archive <dump.zip> --bangumi-data <data.json> --out build/`
- 搜索：`dart run bin/catalog.dart search --db build/catalog-<日期>.db 芙莉莲`
- 接口：`dart run bin/server.dart --db build/catalog-<日期>.db --port 8080`，或 `--home <服务数据目录>`（用在用的库，每周切换后几秒内自动换上；`--serve-posters` 自己发海报文件，本机用）。默认只听 `127.0.0.1`。接口约定见 `api/openapi.yaml`。
  - NSFW 条目库里照收，每个条目带 `nsfw` 字段。列表接口（搜索、批量、每日放送、季度）由请求的 `nsfw` 参数决定，0（默认）不含、1 含；按 id 取条目和章节直接返回。`--no-allow-nsfw` 整体关掉。
  - `--trust-proxy`：从 `X-Forwarded-For` 取客户端 IP，只在反向代理后面开。
  - `--search-per-minute 60`、`--other-per-minute 300`：每个 IP 的限流；User-Agent 不是 `Moduo/版本` 的只有四分之一。`--max-concurrent 64`：同时处理的请求上限，超过回 503；请求体收齐以后才占名额，10 秒没收齐回 408。一个 IP 同时最多开 8 个（海报不算），超过回 429。认番一次只认一组，每次搜索之前先让别的请求过去；一组超过 60 毫秒的，每多 25 毫秒多扣一次。
  - 分类和每日放送从内存里的几列挑条目（`lib/catalog/list_index.dart`，约 0.3 秒读好），只读要返回的那几十行。任务改了库，30 秒内在后台重读。
  - 访问日志只记时间、方法、路径模板、状态码、耗时、字节数、客户端版本；不记 IP、搜索词、请求体和具体 id。
  - `--endpoints <文件>`：签好名的地址表，放进 `/v1/meta`。用 `dart run tool/sign_endpoints.dart keygen <名字>` 生成密钥（私钥不进仓库、不放服务器），`sign` 签名；`test/fixtures/keys/` 里是**仅测试**的一对。
  - 客户端接入用到的：`/v1/browse`（分类浏览）、搜索的 `year_from` / `year_to`、章节 `type=all`、关联的 `relation`、条目的 `rank` 和 `rating_total`。
  - 人物和角色：`/v1/subjects/{id}/characters`（角色和这部番里的声优，主角在前）、`/v1/persons/{id}`（个人、公司、组合；参与的动画带职位，配音的角色）、`/v1/characters/{id}`（出场的动画带身份和声优）。只收和动画条目有关联的人物、出现在动画里的角色；图片暂不提供。
  - 条目另带导演（`directors`）、制作公司（`studios`，动画制作）、原作类型（`source_type`：原创、漫画改、小说改、轻小说改、游戏改、其他；依次看官方标签、至少 3 人用过的用户标签、资料表「原作」的写法、列为「原作」的人物的职业，推不出时是 null）、季度（`season`，首播日期所在的季，季度最后一个月 15 号以后开播的算下一季；`/v1/seasons` 也按它分）、评分分布（`rating_count`）和各状态收藏人数（`collection`）。`/v1/browse` 能按 `studio`（人物 id 或名字）、`source_type`、`season` 筛。`/v1/studios` 给分类浏览用的常见制作公司（导出前五年当动画制作最多的十家，导入时算好）。
  - 番剧页「关联」：`/v1/subjects/{id}` 的 `relations` 每项另带对方的 `platform`、`date`、`eps`、`poster`；另有 `series`，沿前传 / 续集走到头的整条线（含这部本身，按开播日期排，广度优先最多 30 部）。归类规则在共用包的 `moRelatedGroups`（客户端用同一份）。认番不看 `series`；批量接口不带这些。整条线上任何一部改了，线上每一部都算变了（变更查询照这个记）。
  - 变更查询 `POST /v1/changes`：`{since, subjects}` → 这批条目里从 `since` 之后变了的（`changed` 是 id 列表，或 `"all"`）。每次任务（每周切换、每日增量、补封面）结束后，把每个条目的详情和全部章节算一次指纹，变了的记成下一个版本（`auxiliary.db` 的 `subject_versions`，重建不丢）；`/v1/meta` 的 `change_version` 是现在的版本号。第一次带着它启动 `--home` 服务时先给在用的库记一版。只在 `--home` 下有，`--db` 时返回 404 `unsupported`。
  - 健康检查 `GET /v1/health`：每日增量、站点编号、资料导出各自的上次成功时间和是否过旧。都正常回 200，有一项过旧回 503，外面的定时检查只看状态码（`.github/workflows/health.yml`）。界限用 `--health-job-hours 50`、`--health-catalog-days 10` 改。只在 `--home` 下有。
  - 新集清单 `GET /v1/updates/mikan`（7 天）、`/v1/updates/mikan/all`（1 年）：蜜柑上哪些订阅源有新发布，所有人一样，只有编号，没有标题和链接。清单由另外的程序写进 `--updates <目录>`，这里只读、校验、照原样给，5 秒内跟上；40 分钟没更新回 503。`GET /v1/health/updates` 给外面的定时检查用。不给 `--updates` 就没有这几个接口。
- 认番 `POST /v1/match`、`POST /v1/match/batch`（最多 20 组）：客户端只发一个作品组解析出的作品名、季、年份、类型、正片集号，不发文件名和路径；服务端按共用包 `moduo_match`（`packages/moduo_match`，和摩多应用仓库里的是同一份，客户端也用它）搜索、打分、判定，回结论、原因、最多 5 个候选，自动认出时带对集要用的条目、章节和关联。回复和 `/v1/meta` 里的 `matcher_version` 是规则版本加改正表的哈希。
  - 认番改正表 `data/match-overrides.tsv`（`--match-overrides` 换路径）：作品名（和搜索同一个归一化）加可选的季、年份、类型，结论是条目 id、`not_anime` 或 `pending`；一分钟内自动重读，查错的行在日志里报出来、不用。`--no-match` 关掉认番。
  - 认番单独限流：`--match-per-minute 600`（每个 IP 每分钟多少组，批量的按组数扣）。
  - 认番金标：`dart run tool/match_eval.dart --db build/catalog-<日期>.db`（`test/fixtures/match_golden.json`，81 个作品组，只有解析出的字段）；`dart test` 在有完整库时检查认错 0、自动认对不少于 75。
- 任务（都要 `--home`；连 Bangumi 的要 `--developer <Bangumi 用户名>` 和 `--homepage <项目主页>`，不给不启动；同一时间只跑一个）：
  - `catalog weekly`：读 bangumi/Archive 的 `aux/latest.json`，下载导出并核对大小和 sha256，bangumi-data 从它的 GitHub 仓库取 `dist/data.json`（`--bangumi-data-url` 可换成 jsDelivr 上的同一份），`--archive` 用本机已有的这一期导出（大小和 sha256 对得上才用，不下载），导入、自检（含金标），原子切换，保留前两版；失败时旧库照常服务，退出码非 0。
  - `catalog daily`：每日放送和当季、下季的新条目补进在用的库（记在 `auxiliary.db`，重建后新导出还没有的会补回）；在播条目刷新章节；顺手更新这些条目的海报。
  - `catalog covers [--max-items N] [--max-minutes M]`：逐个调 `/v0/subjects/{id}` 补封面，可中断续跑；近半年的 7 天重查一次，其余 30 天，封面换了才重取。
  - 站点编号（蜜柑等）：`catalog daily` 每天取一次 bangumi-data，只把变了的几条写进在用的库，不重建；单独记成 `sites` 任务，和增量互不拖累。来历记在 `auxiliary.db` 的账本里（`site_batches`、`site_links`、`site_changes`：来源、哪一批、什么时候进来的、核对结果），每周重建和 `catalog rollback` 之后按账本对齐。一版里部数少于 1000、编号删掉超过 3%、或者蜜柑编号删掉超过 1%，就不收（存成 `bangumi-data.refused.json`），旧的照用。
  - `catalog sites show <条目号>`：编号哪来的、什么时候进来的、对过没有、以前的变化。`catalog sites batches`：各批一览。`catalog sites rollback`：退回最近一批（可以连着退，起点不能退），之后自动更新停住；`catalog sites resume` 恢复。`catalog sites apply --file <data.json> [--force]`：手动收一份，比如人看过的没收那份。后三个只显示会改哪几条，加 `--yes` 才执行；执行时要先停 daemon（它占着任务锁）。
  - `catalog rollback`：退回上一版库。`catalog status`：在用的库、封面状态、最近的任务。
  - `catalog daemon`：常驻，北京时间每天 05:30 增量加补封面（最多 6 小时），每周三 12:00 重建。
  - 速率：补封面时 `api.bgm.tv` 和 `lain.bgm.tv` 合起来每秒不超过 1 次（全量约 17 小时）；每日增量里两边各自每秒不超过 1 次（`--api-interval-ms`、`--image-interval-ms`）。429 照 `Retry-After` 等，5xx 指数退避。
- 海报：只取 800 宽的一张，本机缩出 400、200，存为 `posters/<id 末三位>/<id>_<哈希>_<s|m|l>.jpg`，对外地址 `/p/<id>/<哈希>/<s|m|l>.jpg`，内容不变、缓存一年；没有封面的用 `/p/placeholder/<s|m|l>.jpg`。
- 别名：Bangumi 导出的名字和 infobox，加 bangumi-data 的 `title` / `titleTranslate`，加仓库里的 `data/aliases-manual.tsv`；库里 `aliases.source` 分别记 bangumi、bangumi-data、manual。
- 搜索质量：`dart run tool/golden_eval.dart --db build/catalog-<日期>.db` 跑金标（`test/fixtures/golden.json`）；`dart test` 在有完整库时也会检查验收线，没有就跳过。
- 和 Bangumi 官方接口的离线对比：`dart run tool/compare_bangumi.dart --db … --fixtures <录下的响应目录>`，不发请求。
- 代码：AGPL-3.0（`LICENSE`）。数据：Bangumi 番组计划的资料，CC BY-SA 3.0；站点 id 对照来自 bangumi-data（https://github.com/bangumi-data/bangumi-data ），CC BY 4.0。详见 `DATA-LICENSE`。
- Windows 上需要 sqlite3.dll（3.34 以上、编进 FTS5），用 `--sqlite <路径>` 指定；不指定时依次找 `SQLITE3_LIB` 环境变量、可执行文件旁边、pub 缓存里 sqflite_common_ffi 带的那份。
