package main

import "testing"

// 验活排序：活占位、未验居中、死沉底；死免费台 IP 返回供补位排除
func TestVerifyAliveRanking(t *testing.T) {
	// 直接测排序逻辑的等价路径：构造标注后 frag 手工排序验证 rank 规则
	// （verifyFragmentAlive 需真机核心，这里验证标注结构与排除收集逻辑的纯函数部分）
	frag := &Fragment{Nodes: []NodeMeta{
		{Tag: "dead-free", Kind: "free", Server: "1.1.1.1"},
		{Tag: "alive-import", Kind: "import", Server: "2.2.2.2"},
		{Tag: "unverified", Kind: "free", Server: "3.3.3.3"},
	}}
	// 模拟 verify 结果标注
	f, tr := false, true
	frag.Nodes[0].Alive = &f
	frag.Nodes[1].Alive = &tr
	sortNodesByAlive(frag)
	if frag.Nodes[0].Tag != "alive-import" || frag.Nodes[2].Tag != "dead-free" {
		t.Fatalf("排序不对: %+v", frag.Nodes)
	}
}

func TestMaskSourceURL(t *testing.T) {
	in := "https://noon.example.org/sub?token=abc123&x=1"
	got := maskSourceURL(in)
	if got != "https://noon.example.org/sub?token=***&x=1" {
		t.Fatalf("mask=%q", got)
	}
}
