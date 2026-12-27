# mihomo eBPF

把 [mihomo](https://github.com/liuran001/mihomo)（smart + eBPF 版）装到手机、路由器和 Linux 服务器上，用网页就能管理。手机和路由器上的透明代理走 eBPF，不用 TUN，也不用 iptables。

- **Android**：Magisk / KernelSU / APatch 模块
- **OpenWrt**：LuCI 插件 `luci-app-mihomo-ebpf`
- **Linux**：无界面版，适合服务器、软路由和小主机

安装包在 [Releases](https://github.com/liuran001/mihomo-frontends/releases/latest) 里下载。

## 一键安装 / 更新

OpenWrt（SSH 登录后）：

```sh
wget -qO- https://github.com/liuran001/mihomo-frontends/releases/latest/download/install.sh | sh
```

Android（Termux 里，需要 root）：

```sh
curl -fsSL https://github.com/liuran001/mihomo-frontends/releases/latest/download/install.sh | su -c sh
```

Linux（Debian、Ubuntu、Arch 等使用 systemd 的发行版，x86_64 或 arm64）：

```sh
curl -fsSL https://github.com/liuran001/mihomo-frontends/releases/latest/download/install.sh | sudo sh
```

脚本会自动判断设备，装好或更新到最新版；已是最新时什么也不做。国内网络连不上 GitHub 时，换成走镜像（OpenWrt 上）：

```sh
wget -qO- https://gh-proxy.com/https://github.com/liuran001/mihomo-frontends/releases/latest/download/install.sh | MIRROR=https://gh-proxy.com/ sh
```

## Android 模块

1. 在 Magisk / KernelSU / APatch 里刷入 `mihomo-ebpf-magisk-*.zip`。
2. 在模块列表里打开模块的 WebUI，按向导下载内核、填订阅，就能用了。

能做的事：

- 切换节点、测速、看连接和日志
- 改订阅、DNS、分流等常用设置，保存前会先检查，出错会自动还原
- 指定某些应用不走代理，按 Wi-Fi 自动开关代理
- 让热点、USB 共享出去的设备也走代理
- 在电脑浏览器里管理手机（可设密码，也支持 Tailscale）
- 模块和内核都能在网页里一键更新，模块更新完立即生效，不用重启手机

要求：arm64、armv7 或 x86_64 设备，Android 11 以上，内核支持 eBPF（大多数 GKI 设备都可以）；需要较新的 Android System WebView。

## OpenWrt 插件

支持 OpenWrt 24.10 及以后（23.05 及更早不支持）。推荐用上面的一键脚本，也可以手动安装：

```sh
apk add --allow-untrusted luci-app-mihomo-ebpf-*.apk    # 25.12 及以后
opkg update && opkg install luci-app-mihomo-ebpf_*_all.ipk    # 24.10
```

装好后在 LuCI 的「服务 › Mihomo」里按向导完成设置。内核和插件都能在「内核」页一键更新。

## Linux 无界面版

装好后会显示网页地址和随机生成的密码，用浏览器打开按向导设置；没有浏览器也可以全程用命令行：

```sh
sudo mihomoctl import 订阅链接或配置文件    # 或 sudo mihomoctl sync set 共用配置地址
sudo mihomoctl start
sudo mihomoctl enable                     # 开机自启
sudo mihomoctl help                       # 其余命令
```

- **代理方式**：默认自动，支持 eBPF 时用 eBPF（需要 5.10 以上内核、BTF 与 cgroup v2），用不了时改用 TUN；也可以只开代理端口。用 `mihomoctl mode` 或在网页的「设置」里切换。
- **作网关**：`mihomoctl gateway on`，再把其他设备的网关和 DNS 改成这台机器的地址。只有一张网卡的机器也能当旁路网关。
- **网页**：默认只接受来自局域网和本机的访问，端口 9099。服务器在公网上时，用 SSH 转发打开：`ssh -L 9099:127.0.0.1:9099 服务器`。
- **更新**：网页里或 `mihomoctl update`（本程序）、`mihomoctl core update`（内核），更新本程序不会中断代理。
- **卸载**：`mihomoctl uninstall`，加 `--purge` 同时删除配置。

程序在 `/opt/mihomo-linux`，配置和内核在 `/var/lib/mihomo`。

## 多台设备共用一份配置

订阅、节点、策略组、规则和 DNS 上游放在一个 GitHub **私有**仓库的 `config.yaml` 里，手机、路由器、服务器、电脑都从那里取，改一处就够。

1. 手机和 Linux 版在「设置 › 配置同步」，路由器在「服务 › Mihomo › 配置同步」，用「导出」得到去掉了本机设置的共用配置，存进私有仓库。
2. 建一个只能读这个仓库的 Fine-grained token（Contents: Read-only）。
3. 在每台设备的同一页填仓库里文件的地址和令牌，打开定时同步。

端口、eBPF、网卡、IPv6、面板密码、Tailscale 登录这些各台设备不同的内容始终用本机的，不会被覆盖，也不会上传。新配置要先通过内核检查才会生效，失败时恢复原来的配置。同步只有下载这一个方向：在设备上改了策略组或规则，下次共用配置有更新时会被换掉，要长期保留就改仓库里的那份。

导出的配置里有订阅地址，等同于密码，仓库务必设为私有。

## 电脑

Windows、macOS、Linux 上用我们改过的 [Clash Party](https://github.com/liuran001/clash-party)，可以和手机、路由器共用上面这份配置，见 [`desktop/README.md`](desktop/README.md)。

## 常见问题

- **下载很慢或失败**：在「内核」页设置下载镜像（默认 `https://gh-proxy.com/`，不通时会自动换备用镜像，最后直连），也可以先开代理再更新。
- **改坏了配置**：在「配置文件」页里有自动备份，可以一键恢复。

## 开发

LuCI 插件的构建与测试见 [`luci/README.md`](luci/README.md)。Magisk 模块用 `sh magisk/build.sh` 打包，测试在 `magisk/tests/`，Linux 无界面版与 Magisk 模块共用后台脚本、网页和 `mihomo-webd`，只有 `linux/` 里的部分不同：先构建 WebUI，再用 `sh linux/build.sh` 打包。CI 里跑的命令见 `.github/workflows/build.yml`。

## 许可

本仓库代码使用 [MIT](LICENSE) 许可。随包分发的第三方组件各自的许可见模块里的 `THIRD-PARTY-LICENSES.txt`。
