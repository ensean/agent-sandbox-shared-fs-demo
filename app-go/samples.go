package main

import (
	"crypto/rand"
	"encoding/csv"
	"encoding/hex"
	"fmt"
	"math"
	mrand "math/rand/v2"
	"os"
	"path/filepath"
	"time"
)

// 3 份电商示例 CSV，与 Python 版生成规则一致（随机数据，规律相同）。

func randomHex(n int) string {
	b := make([]byte, n)
	rand.Read(b)
	return hex.EncodeToString(b)
}

func uniform(lo, hi float64) float64 { return lo + mrand.Float64()*(hi-lo) }
func randint(lo, hi int) int         { return lo + mrand.IntN(hi-lo+1) }

func choice[T any](xs []T) T { return xs[mrand.IntN(len(xs))] }

func weighted[T any](xs []T, w []float64) T {
	total := 0.0
	for _, v := range w {
		total += v
	}
	r := mrand.Float64() * total
	for i, v := range w {
		if r < v {
			return xs[i]
		}
		r -= v
	}
	return xs[len(xs)-1]
}

func f2(v float64) string { return fmt.Sprintf("%.2f", v) }

func round2(v float64) float64 { return math.Round(v*100) / 100 }

func genOrders(w *csv.Writer) {
	type rng struct{ lo, hi float64 }
	catNames := []string{"服饰", "美妆", "数码", "家居", "食品"}
	cats := map[string]rng{"服饰": {59, 399}, "美妆": {39, 599}, "数码": {199, 3999}, "家居": {29, 899}, "食品": {9, 199}}
	refund := map[string]float64{"服饰": 0.12, "美妆": 0.05, "数码": 0.04, "家居": 0.07, "食品": 0.02}
	channels := []string{"App", "小程序", "H5", "直播", "第三方平台"}
	provinces := []string{"广东", "浙江", "江苏", "上海", "北京", "四川", "湖北", "山东", "福建", "河南"}
	start := time.Date(2026, 7, 1, 0, 0, 0, 0, time.Local)
	w.Write([]string{"订单号", "下单时间", "用户ID", "省份", "渠道", "品类", "商品数", "订单金额", "优惠金额", "实付金额", "订单状态"})
	for i := 0; i < 3000; i++ {
		ts := start.Add(time.Duration(randint(0, 91))*24*time.Hour + time.Duration(randint(0, 86399))*time.Second)
		cat := weighted(catNames, []float64{30, 20, 15, 20, 15})
		n := weighted([]int{1, 2, 3, 4}, []float64{60, 25, 10, 5})
		amt := 0.0
		for k := 0; k < n; k++ {
			amt += uniform(cats[cat].lo, cats[cat].hi)
		}
		amt = round2(amt)
		disc := round2(amt * choice([]float64{0, 0, 0.05, 0.1, 0.15}))
		p := refund[cat]
		st := weighted([]string{"已完成", "已退款", "已取消"}, []float64{1 - p - 0.03, p, 0.03})
		w.Write([]string{fmt.Sprintf("SO%d", 20260700000+i), ts.Format("2006-01-02 15:04"), fmt.Sprintf("U%d", randint(10000, 19999)),
			choice(provinces), weighted(channels, []float64{35, 25, 10, 20, 10}), cat, fmt.Sprint(n), f2(amt), f2(disc), f2(amt - disc), st})
	}
}

func genInventory(w *csv.Writer) {
	cats := []string{"服饰", "美妆", "数码", "家居", "食品"}
	names := map[string][]string{"服饰": {"纯棉T恤", "牛仔裤", "羽绒服", "卫衣", "连衣裙"}, "美妆": {"精华液", "面霜", "口红", "防晒霜", "卸妆水"},
		"数码": {"蓝牙耳机", "充电宝", "智能手表", "机械键盘", "移动硬盘"}, "家居": {"四件套", "收纳箱", "香薰", "台灯", "保温杯"},
		"食品": {"坚果礼盒", "挂耳咖啡", "牛肉干", "燕麦片", "气泡水"}}
	w.Write([]string{"SKU", "商品名称", "品类", "成本价", "售价", "当前库存", "近30天销量", "在途数量", "仓库", "上架日期"})
	for i := 0; i < 200; i++ {
		c := choice(cats)
		hi := 150.0
		if c == "数码" {
			hi = 600
		}
		cost := round2(uniform(10, hi))
		sales30 := int(mrand.ExpFloat64() * 300)
		stock := int(choice([]float64{0.1, 0.3, 1, 2, 6}) * float64(max(sales30, 10)))
		w.Write([]string{fmt.Sprintf("SKU%d", 10000+i), fmt.Sprintf("%s-%c%d", choice(names[c]), 'A'+rune(mrand.IntN(7)), randint(1, 9)), c,
			f2(cost), f2(cost * uniform(1.4, 2.8)), fmt.Sprint(stock), fmt.Sprint(sales30), fmt.Sprint(choice([]int{0, 0, 50, 200, 500})),
			choice([]string{"华东仓", "华南仓", "华北仓"}), fmt.Sprintf("2026-%02d-%02d", randint(1, 9), randint(1, 28))})
	}
}

func genFunnel(w *csv.Writer) {
	type ch struct {
		name     string
		cpc, cvr float64
	}
	chs := []ch{{"搜索广告", 1.6, 0.031}, {"信息流", 2.4, 0.018}, {"直播间", 0.9, 0.052}, {"私域社群", 0.2, 0.074}, {"自然流量", 0, 0.026}}
	start := time.Date(2026, 9, 1, 0, 0, 0, 0, time.Local)
	w.Write([]string{"日期", "渠道", "访问UV", "商品浏览", "加购人数", "下单人数", "支付人数", "支付金额", "推广花费"})
	for d := 0; d < 90; d++ {
		day := start.AddDate(0, 0, d)
		boost := 1.0
		if day.Month() == 11 && (day.Day() == 11 || day.Day() == 12) {
			boost = 1.8
		}
		for _, c := range chs {
			scale := 1.0
			if c.name == "私域社群" {
				scale = 0.4
			}
			uv := int((8000 + mrand.NormFloat64()*1500) * boost * scale)
			view := int(float64(uv) * uniform(0.55, 0.75))
			cart := int(float64(view) * uniform(0.12, 0.2))
			order := int(float64(uv) * c.cvr * uniform(0.85, 1.15) * 1.3)
			pay := int(float64(order) * uniform(0.8, 0.93))
			w.Write([]string{day.Format("2006-01-02"), c.name, fmt.Sprint(uv), fmt.Sprint(view), fmt.Sprint(cart), fmt.Sprint(order),
				fmt.Sprint(pay), f2(float64(pay) * uniform(120, 220)), f2(float64(uv) * c.cpc * uniform(0.9, 1.1))})
		}
	}
}

func writeSamples(fs string) ([]string, error) {
	dir := filepath.Join(fsMounts[fs], "data")
	if err := os.MkdirAll(dir, 0o775); err != nil {
		return nil, err
	}
	gens := []struct {
		name string
		gen  func(*csv.Writer)
	}{{"ecom-orders.csv", genOrders}, {"ecom-inventory.csv", genInventory}, {"ecom-funnel.csv", genFunnel}}
	var out []string
	for _, g := range gens {
		path := filepath.Join(dir, g.name)
		f, err := os.Create(path)
		if err != nil {
			return nil, err
		}
		cw := csv.NewWriter(f)
		g.gen(cw)
		cw.Flush()
		if err := cw.Error(); err != nil {
			f.Close()
			return nil, err
		}
		if err := f.Close(); err != nil {
			return nil, err
		}
		out = append(out, path)
	}
	return out, nil
}
