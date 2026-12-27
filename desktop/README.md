# 桌面端：与手机、路由器共用一份配置

电脑上用 [liuran001/clash-party](https://github.com/liuran001/clash-party)，它是 Clash Party 的修改版（Windows / macOS / Linux），默认使用我们的 Smart 内核，并预置了下面的覆写脚本。

## 用法

1. 从 [Releases](https://github.com/liuran001/clash-party/releases) 下载安装。
2. 「订阅管理」里添加私有仓库的地址，例如 `https://github.com/<用户>/<仓库>`（默认取 `config.yaml`）；在「授权令牌」里填只能读这个仓库的 Fine-grained token。
3. 打开自动更新，之后与手机、路由器同步同一份配置。

不要在地址前加公共镜像，否则令牌会泄露。国内连不上 GitHub 时，先用别的配置连上代理，再打开「使用代理更新」。

## 覆写脚本

`override.js` 去掉配置里只对手机、路由器有意义的部分（eBPF、TProxy、Redir、TUN 入站，绑定的网卡等），订阅、节点、策略组、规则和 DNS 上游原样保留。TUN 与端口由客户端自己设置。

配置里有 Tailscale 出站时，脚本默认去掉它，让 Tailnet 地址直连并绕过 TUN，交给电脑上的官方 Tailscale 客户端；想让 mihomo 自己登录，把脚本开头的 `KEEP_TAILSCALE` 改成 `true`。规则集里失效的 ghfast.top 镜像会换成 gh-proxy.com。

用原版 Clash Party 时需要自己做三件事：启用 Smart 内核（是 vernesong 的版本，不是我们的）；关掉「使用自动 Smart 规则覆写」；在「覆写」里导入 `https://testingcf.jsdelivr.net/gh/liuran001/mihomo-frontends@master/desktop/override.js` 并应用到订阅。令牌要写成 `token <令牌>`，地址要写成 `https://raw.githubusercontent.com/<用户>/<仓库>/main/config.yaml`。

改 `override.js` 时，同步修改 clash-party 仓库的 `src/main/config/sharedConfigOverride.ts`。

## 测试

```sh
node --test desktop/tests/override.test.js
```
