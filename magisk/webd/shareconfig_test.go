package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const testHome = "/data/adb/mihomo"

// 与 LuCI 的 test_share.uc 共用同一套用例
func shareCase(t *testing.T, name, file string) string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", "..", "luci", "tests", "fixtures", "share", name, file))
	if err != nil {
		t.Fatal(err)
	}
	return strings.ReplaceAll(string(data), "@HOME@", testHome)
}

func wantSame(t *testing.T, got, want string) {
	t.Helper()
	left, err := parseConfig(got)
	if err != nil {
		t.Fatalf("结果无法解析：%v\n%s", err, got)
	}
	right, err := parseConfig(want)
	if err != nil {
		t.Fatal(err)
	}
	if !sameData(left, right) {
		t.Fatalf("结果与预期不同：\n%s", got)
	}
}

func TestMergeShared(t *testing.T) {
	for _, name := range []string{"merge-phone", "merge-desktop", "merge-anchors"} {
		t.Run(name, func(t *testing.T) {
			local := shareCase(t, name, "local.yaml")
			got, err := mergeShared(shareCase(t, name, "shared.yaml"), local, testHome)
			if err != nil {
				t.Fatal(err)
			}
			wantSame(t, got, shareCase(t, name, "want.yaml"))
			// 用合并结果当本机配置再合并一次，内容不变
			again, err := mergeShared(shareCase(t, name, "shared.yaml"), got, testHome)
			if err != nil || again != got {
				t.Fatalf("重复合并后内容变了：%v\n%s", err, again)
			}
		})
	}
}

func TestMergeKeepsText(t *testing.T) {
	got, err := mergeShared(shareCase(t, "merge-phone", "shared.yaml"), shareCase(t, "merge-phone", "local.yaml"), testHome)
	if err != nil {
		t.Fatal(err)
	}
	for _, line := range []string{"  interval: 3600 # 每小时更新", "    <<: *p", "  # 手动选择", "  - name: 🚀 节点选择", strings.TrimSpace(localHeader)} {
		if !strings.Contains(got, line+"\n") {
			t.Errorf("缺少原文 %q", line)
		}
	}
	for _, line := range []string{"别人的端口", "other-device", "ghfast.top", strings.TrimSpace(shareHeader)} {
		if strings.Contains(got, line) {
			t.Errorf("不该保留 %q", line)
		}
	}
}

func TestExportShared(t *testing.T) {
	got, err := exportShared(shareCase(t, "export-phone", "device.yaml"), testHome)
	if err != nil {
		t.Fatal(err)
	}
	wantSame(t, got, shareCase(t, "export-phone", "want.yaml"))
	if !strings.HasPrefix(got, shareHeader) || !strings.Contains(got, "# 订阅\n") || !strings.Contains(got, "🇭🇰 香港") {
		t.Errorf("导出内容缺少说明或注释：\n%s", got)
	}
	for _, secret := range []string{"secret", "tskey", "my-phone", "7890", testHome, "# 端口", "# 面板"} {
		if strings.Contains(got, secret) {
			t.Errorf("导出内容带出了本机设置 %q：\n%s", secret, got)
		}
	}
	// 导出的内容可以直接合并回来
	back, err := mergeShared(got, shareCase(t, "export-phone", "device.yaml"), testHome)
	if err != nil || !strings.Contains(back, "my-secret") || !strings.Contains(back, "my-phone") {
		t.Fatalf("合并回本机失败：%v\n%s", err, back)
	}
}

func TestMergeRejects(t *testing.T) {
	local := "rules: [\"MATCH,DIRECT\"]\n"
	for _, text := range []string{"", "404: Not Found", "<html></html>", "- a\n- b\n", "a: [", "mixed-port: 1\n", "a: 1\na: 2\nrules: [x]\n"} {
		if got, err := mergeShared(text, local, testHome); err == nil {
			t.Errorf("应当拒绝 %q，却得到：\n%s", text, got)
		}
	}
}
