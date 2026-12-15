package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestSafeName(t *testing.T) {
	cases := map[string]string{
		"../../etc/passwd": "passwd.csv",
		"我的 数据.csv":        "我的_数据.csv",
		".hidden.csv":      "hidden.csv",
		"":                 "data.csv",
		"sales-100k.csv":   "sales-100k.csv",
	}
	for in, want := range cases {
		if got := safeName(in); got != want {
			t.Errorf("safeName(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestExtractCode(t *testing.T) {
	if got := extractCode("说明\n```python\nprint(1)\n```\n"); got != "print(1)" {
		t.Errorf("got %q", got)
	}
}

func TestWriteSamplesAndPeek(t *testing.T) {
	dir := t.TempDir()
	fsMounts["efs"] = dir
	paths, err := writeSamples("efs")
	if err != nil || len(paths) != 3 {
		t.Fatalf("writeSamples: %v %v", paths, err)
	}
	want := map[string]int{"ecom-orders.csv": 3001, "ecom-inventory.csv": 201, "ecom-funnel.csv": 451}
	for name, lines := range want {
		p, err := peekCSV(filepath.Join(dir, "data", name))
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(p, "utf-8-sig") || !strings.Contains(p, "总行数（含表头）："+itoa(lines)) {
			t.Errorf("%s preview: %s", name, strings.SplitN(p, "\n", 2)[0])
		}
	}
	files := listFiles("efs")
	if len(files["data"]) != 3 {
		t.Errorf("listFiles: %+v", files)
	}
}

func TestPeekGBK(t *testing.T) {
	p := filepath.Join(t.TempDir(), "g.csv")
	// "订单,金额\n" 的 GBK 编码
	os.WriteFile(p, []byte{0xb6, 0xa9, 0xb5, 0xa5, ',', 0xbd, 0xf0, 0xb6, 0xee, '\n', '1', ',', '2', '\n'}, 0o644)
	got, err := peekCSV(p)
	if err != nil || !strings.Contains(got, "gbk") || !strings.Contains(got, "订单,金额") {
		t.Errorf("gbk preview: %q %v", got, err)
	}
}

func TestCommas(t *testing.T) {
	for in, want := range map[int64]string{5: "5", 1234: "1,234", 195667: "195,667", 1234567: "1,234,567"} {
		if got := commas(in); got != want {
			t.Errorf("commas(%d)=%s", in, got)
		}
	}
}

func itoa(n int) string { return fmt.Sprint(n) }
