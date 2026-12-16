# 仅测试用的密钥

`test-only-ed25519.seed` 是**只给测试用**的 Ed25519 私钥（公开在仓库里，谁都能用它签名），`test-only-ed25519.pub` 是对应的公钥，key id 用 `test-only`。

- 只用来测「地址表的签名和验签」这条流程。
- 正式的密钥另外生成（`dart run tool/sign_endpoints.dart keygen <名字>`），私钥不进仓库、不放服务器；客户端里只放正式的公钥。
- 任何正式构建都不能信任这把测试公钥。
