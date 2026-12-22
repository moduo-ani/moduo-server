# 摩多账号接口（`/v1/account`）

服务端开了 `--accounts` 才有这些接口。约定和番剧资料接口一样：JSON，错误是 `{"error":{"code","message"}}`，429、503 带 `Retry-After`（秒）。账号接口都回 `Cache-Control: no-store`。

## 登录凭证

- 注册确认、登录、重设密码成功时回 `token`（43 个字符），之后的请求带 `Authorization: Bearer <token>`。
- 凭证不过期、不轮换。服务器只存它的 SHA-256。两年没用的清掉。
- 只有 `/v1/account/...` 读这个头。番剧资料、找番、新集清单的请求**不要带**。
- **两种掉线**，客户端只认这两种：
  - `401 session_invalid`：这台的登录失效了（自己退出、别处改了密码、重设密码、被「退出其他电脑」，或两年没用）。留着 Bangumi 令牌，等重新登录。
  - `410 account_gone`：账号注销了。删掉 Bangumi 令牌。
  - 连不上、超时、5xx、429 都不算掉线。
- 输错密码回 `403`（`bad_credentials` 或 `wrong_password`），不回 401。

## 接口

| 接口 | 请求体 | 成功 | 说明 |
|---|---|---|---|
| `POST /v1/account/register` | `email`、`password`、`nickname`、`ticket`（重发时） | 202 `{ok, ticket}` | 邮箱注册过没有，回答都一样。没注册过的收到验证码，注册过的收到「直接登录就行」 |
| `POST /v1/account/register/confirm` | `email`、`ticket`、`code`、`platform` | 201 `{token, account}` | `ticket` 是注册请求回的那张；验证码 10 分钟有效，错 5 次作废 |
| `POST /v1/account/login` | `email`、`password`、`platform` | 200 `{token, account}` | 失败一律 `403 bad_credentials`；连错以后要等，见「限次」 |
| `POST /v1/account/password/forgot` | `email` | 202 | 注册过的才发验证码，回答都一样 |
| `POST /v1/account/password/reset` | `email`、`code`、`new_password`、`platform` | 200 `{token, account}` | 全部电脑登出，这台用新凭证 |
| `POST /v1/account/password` | `password`、`new_password` | 204 | 除这台外全部登出 |
| `POST /v1/account/email` | `password`、`new_email` | 202 | 新邮箱收验证码；新邮箱已被用时信里说，回答一样 |
| `POST /v1/account/email/confirm` | `code` | 204 | 旧邮箱收一封通知；不登出 |
| `GET /v1/account` | — | 200 `account` | |
| `PATCH /v1/account` | `nickname` | 204 | |
| `PUT /v1/account/bangumi` | `user_id` | 204 | 只收 Bangumi 用户编号，别的字段一律 400 |
| `DELETE /v1/account/bangumi` | — | 204 | |
| `POST /v1/account/logout` | — | 204 | 只作废这台 |
| `POST /v1/account/sessions/revoke-others` | — | 204 | |
| `GET /v1/account/changes?since=&limit=` | — | 200 | 见下 |
| `POST /v1/account/changes` | `items` | 200 | 见下 |
| `GET /v1/account/export` | — | 200 | 账号信息和全部记录，分段发，没有 `Content-Length`；每小时 5 次 |
| `POST /v1/account/delete` | `password` | 204 | 当场删光；各台之后回 410 |

**注册的票**（`ticket`，43 个字符）：建号用的是同一张票那次填的密码和昵称，验证码也只认同一张票的。同一个邮箱可以同时有几张，互相不影响：别人拿我的邮箱也点了注册，我填我收到的那个码，建出来的还是我的密码。重发是再请求一次注册，带上原来的票，回的还是那张：发出去了，旧码作废；超了限次没发，上一封信里的码照样能用。密码、昵称以最后一次请求的为准。换了邮箱就不带。票只放在内存里，不用存。

`account`：`{id, nickname, email, created_on, bangumi_user_id, sessions: [{id, platform, created_on, last_used_on, current}]}`。日期只到天，没有 IP 和电脑名。

- `id` 是账号编号：22 个字符（16 字节随机数，base64url）。注册时生成，之后不变；换邮箱、改密码、重设都不变，不从邮箱算。客户端用它认是不是同一个账号。注销后从账号库删掉，另见「注销后留下什么」；同一邮箱重新注册是新编号。
- `sessions[].id` 是登录记录的编号，和账号编号无关。

一个账号最多登录 50 台，再登录时最久没用的那台失效（401）。

`platform` 只收 `windows`、`android`、`macos`、`linux`、`ios`，别的记成 `other`。

**格式检查**（400）：

- `bad_email`：邮箱格式不对。
- `bad_password`：密码要 8～128 个字。
- `bad_nickname`：昵称要 1～16 个字，只能有中文、字母、数字、空格、`_`、`-`；全角先转成半角。「摩多」「官方」「管理员」「admin」这类不能用。
- `code_invalid`：验证码不对或已过期。
- `same_email`：新邮箱和现在的一样。

**限次**：

超了回 429，除了发信都带 `Retry-After`。IPv6 按前 64 位算一个 IP。

- 按 IP：登录、注册、找回、填验证码、填密码确认（改密码、换邮箱、注销）合起来每分钟 10 次，每小时最多错 30 次。
- 输错密码按「邮箱加 IP」算：连错 5 次后等 1 分钟，再错一次翻倍，最长 1 小时；等着的时候对的密码也不认。别的 IP 不受影响，对一次清零。
- 同一个邮箱所有 IP 合起来，一天错满 100 次就不能用密码登录：`429 too_many_tries`，要重设密码。没有注册过的邮箱回答一样。已经登录的电脑不受影响，也还能改密码；重设以后重新算。
- 改密码、换邮箱、注销时填密码：每个账号每分钟 5 次、每小时 30 次，填对的也算。
- 发信，超了照样回 202，只是不发：
  - 注册和换邮箱：同一邮箱 1 分钟 1 封、1 小时 5 封、一天 10 封，其中同一 IP 一天最多 5 封。
  - 重设密码另算：同一邮箱 1 分钟 1 封、1 小时 5 封、一天 20 封，其中同一 IP 一天最多 3 封；重设成功以后重新算。
  - 同一 IP 每天 10 封，两种合起来。
  - 全站每天 200 封，重设密码另有 100 封。

## 注销后留下什么

邮箱、昵称、密码散列、记录和登录记录当场从账号库里删掉。备份最多留 30 天，到期跟着没有。另外留两样，都不含邮箱和昵称，也不含它们的散列：

- **账号编号和注销时间**，留 31 天，到期删掉。只用来防止服务端从备份恢复时把账号带回来。
- **各台电脑登录凭证的 SHA-256**，留 2 年。只用来回答 `410 account_gone`，不连着账号编号。

## 同步记录

只有四种，番和集只用 Bangumi 编号：

| `field` | `value` |
|---|---|
| `status` | 1～5（想看、看过、在看、搁置、抛弃），null 是没有 |
| `rating` | 1～10，null 是没评 |
| `ep:<集编号>` | 0 没看、2 看过、3 抛弃 |
| `progress` | `{episode_id, position_sec, duration_sec?}`，null 是清掉 |

- 每条带 `changed_at`，单位是毫秒。比服务器时间晚一天以上的，按服务器时间算。
- **上传** `{"items": [{subject_id, field, value, changed_at}, ...]}`：最多 500 条，请求体不超过 256 KB，多余的字段一律 400。
  - 同一条比 `changed_at`，新的写进去；相等时留先到的。
  - 回 `{epoch, version, rejected}`：`rejected` 是服务器上更新的那些，客户端拿它覆盖本机。
- **拉取** `?since=<上次的 version>&limit=500`：回 `{epoch, version, more, items}`。`more` 为真时用回来的 `version` 接着拉。
- **`epoch`** 是账号库的标记，不透明字符串，只比相等。平时不变，服务端重启也不变；服务端从备份恢复过就会变，这时 `version` 会退回去，以前存的都作废。
  - 客户端把它和 `version` 存在一起。回答里的和存的不一样（上传、拉取都看），就把记录整个比一遍：`since=0` 拉完全部，再把本机有、服务器上没有或更旧的传上去，`changed_at` 用原来的。
  - 整个比完再存新的 `epoch` 和 `version`；没比完就断了，下次从头来。比的中途又变了也从头来。
  - 本机存着 `version`、没存过 `epoch`，也当作不一样。
  - 回答里没有这个字段时，照旧按 `version` 走。
- 只发在摩多里标的。从 Bangumi 读来的不要上传：服务端分不出来源，只收客户端发来的。
- 一个账号最多 20 万条，清掉的也算。会超过的那一批整个不收，回 `409 records_full`；只改已经有的照收。客户端碰到就停下、告诉用户，改动留在本机，不要拆开重试。
- 每个账号每分钟上传 120 次、拉取 240 次。
