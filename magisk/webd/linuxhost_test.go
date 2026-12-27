package main

import (
	"os"
	"strings"
	"testing"
)

func TestLinuxAssets(t *testing.T) {
	v3 := "processor\t: 0\nflags\t\t: fpu avx avx2 bmi1 bmi2 f16c fma abm movbe xsave sse4_2\n"
	for name, test := range map[string]struct{ arch, info, want string }{
		"v3":    {"amd64", v3, "linux-amd64-v3,linux-amd64-v1,linux-amd64-compatible"},
		"老 CPU": {"amd64", strings.Replace(v3, "avx2 ", "", 1), "linux-amd64-v1,linux-amd64-compatible"},
		"读不到":   {"amd64", "", "linux-amd64-v1,linux-amd64-compatible"},
		"arm64": {"arm64", "", "linux-arm64"},
		"不支持":   {"mips", "", ""},
	} {
		if got := strings.Join(linuxAssets(test.arch, test.info), ","); got != test.want {
			t.Errorf("%s：%s，应为 %s", name, got, test.want)
		}
	}
}

func TestEBPFBlocker(t *testing.T) {
	const cgroup2 = "proc /proc proc rw 0 0\ncgroup2 /sys/fs/cgroup cgroup2 rw 0 0"
	for _, test := range []struct {
		release, mounts string
		btf             bool
		want            string
	}{
		{"6.1.0-21-amd64", cgroup2, true, ""},
		{"5.10.0-28", cgroup2, true, ""},
		{"5.4.0-150-generic", cgroup2, true, "太旧"},
		{"6.1.0", cgroup2, false, "BTF"},
		{"6.1.0", "cgroup /sys/fs/cgroup/cpu cgroup rw 0 0", true, "cgroup v2"},
	} {
		if got := ebpfBlocker(test.release, test.mounts, test.btf); (got == "") != (test.want == "") || !strings.Contains(got, test.want) {
			t.Errorf("%s：%q，应含 %q", test.release, got, test.want)
		}
	}
}

func TestProxyModes(t *testing.T) {
	full := machine{kernel: "6.1.0", ebpf: true, tun: true}
	for _, test := range []struct {
		mode, last, want string
		host             machine
	}{
		{"auto", "", "ebpf tun", full},
		{"auto", "tun 6.1.0", "tun ebpf", full},
		{"auto", "tun 5.15.0", "ebpf tun", full},
		{"auto", "", "tun", machine{tun: true}},
		{"auto", "", "ebpf", machine{ebpf: true}},
		{"auto", "", "错误", machine{}},
		{"tun", "", "tun", full},
		{"off", "", "off", machine{}},
		{"bogus", "", "错误", full},
	} {
		got, err := proxyModes(test.mode, test.host, test.last)
		if text := strings.Join(got, " "); (err != nil) != (test.want == "错误") || (err == nil && text != test.want) {
			t.Errorf("%s（上次 %q）：%q %v，应为 %q", test.mode, test.last, text, err, test.want)
		}
	}
}

func TestRenderMachine(t *testing.T) {
	render := func(source string, options machineOptions) string {
		t.Helper()
		out, err := renderMachine(source, options)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := parseConfig(out); err != nil {
			t.Fatalf("运行配置不是有效的 YAML：%v\n%s", err, out)
		}
		return out
	}
	has := func(out string, want bool, texts ...string) {
		t.Helper()
		for _, text := range texts {
			if strings.Contains(out, text) != want {
				t.Errorf("%q 出现情况应为 %v：\n%s", text, want, out)
			}
		}
	}
	source := linuxBaseline() + "proxies: []\nrules: [\"MATCH,DIRECT\"]\n"

	out := render(source, machineOptions{mode: "ebpf"})
	has(out, true, "# mode=ebpf gateway=0 interfaces=\n", "type: ebpf", "MATCH,DIRECT")
	has(out, false, "allow-default-upstream")

	out = render(source, machineOptions{mode: "ebpf", gateway: true, interfaces: []string{"eth0", "eth1"}})
	has(out, true, "# mode=ebpf gateway=1 interfaces=eth0,eth1\n", "interface: [eth0, eth1]", "allow-default-upstream: true")

	out = render(source, machineOptions{mode: "tun", nft: true})
	has(out, true, "# mode=tun ", "auto-route: true", "auto-redirect: true", "any:53")
	has(out, false, "type: ebpf")

	// 没有 nftables 时强开 auto-redirect 会启动失败，用户写了也要关掉
	has(render(source+"tun:\n  auto-redirect: true\n  mtu: 1400\n", machineOptions{mode: "tun"}), true, "auto-redirect: false", "mtu: 1400")

	out = render(source, machineOptions{mode: "off", gateway: true})
	has(out, true, "# mode=off gateway=0 ", "mixed-port: 7890")
	has(out, false, "type: ebpf", "auto-route: true")

	// 手机配置里的应用规则、其他入站
	out = render("listeners:\n  - {name: s, type: socks, port: 1}\n  - name: e\n    type: ebpf\n    local: {enable: true, exclude-package: [a.b]}\n", machineOptions{mode: "ebpf"})
	has(out, true, "type: socks", "name: e")
	has(out, false, "exclude-package")

	if _, err := renderMachine(source, machineOptions{mode: "tun", gateway: true}); err == nil {
		t.Error("作网关却没有网卡时应当报错")
	}
	if _, err := renderMachine(source, machineOptions{mode: "auto"}); err == nil {
		t.Error("应当拒绝未确定的方式")
	}
}

func TestLinuxLocalConfig(t *testing.T) {
	env := toolEnv{data: t.TempDir()}
	if _, err := env.localConfig(); err != errSyncNoSetup {
		t.Fatalf("手机上没有配置时应当提示先设置：%v", err)
	}
	t.Setenv("MIHOMO_PLATFORM", "linux")
	text, err := env.localConfig()
	if err != nil || !strings.Contains(text, "type: ebpf") {
		t.Fatalf("Linux 版应当从初始设置开始：%v", err)
	}
	if other, _ := env.localConfig(); other == text {
		t.Error("每次的控制器密钥应当随机")
	}
	os.WriteFile(env.config(), []byte("mode: rule\n"), 0o600)
	if text, _ = env.localConfig(); text != "mode: rule\n" {
		t.Errorf("已有配置时应当原样使用：%q", text)
	}
}

func TestParseLinuxManifest(t *testing.T) {
	const sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	build := func(url, hash string) []byte {
		return []byte(`{"version":"V1","versionCode":7,"zipUrl":"x","linux":{"amd64":{"url":"` + url + `","sha256":"` + hash + `"}}}`)
	}
	good := downloadPrefix + "V1/mihomo-linux-amd64-V1.tar.gz"
	if got, err := parseLinuxManifest(build(good, sha), "amd64"); err != nil || got.zipURL != good || got.code != 7 || got.zipSha256 != sha {
		t.Fatalf("%+v %v", got, err)
	}
	for name, test := range map[string]struct {
		data []byte
		arch string
	}{
		"其他架构":  {build(good, sha), "arm64"},
		"其他网站":  {build("https://example.com/a.tar.gz", sha), "amd64"},
		"不是安装包": {build(downloadPrefix+"V1/a.zip", sha), "amd64"},
		"没有校验值": {build(good, ""), "amd64"},
		"旧格式":   {[]byte(`{"version":"V1","versionCode":7}`), "amd64"},
	} {
		if _, err := parseLinuxManifest(test.data, test.arch); err == nil {
			t.Errorf("应当拒绝：%s", name)
		}
	}
}
