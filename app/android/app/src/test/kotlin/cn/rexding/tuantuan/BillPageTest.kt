package cn.rexding.tuantuan

import cn.rexding.tuantuan.BillPage.Kind
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** 页面都是照着各家 App 的样子编的，不是真实截图里的字。一页写成一行，`/` 是换行。 */
class BillPageTest {
    private fun lines(page: String) = page.split('/')

    private fun check(kind: Kind, pages: Map<String, String>) {
        val wrong = pages.mapNotNull { (name, page) ->
            val v = BillPage.judge(lines(page))
            if (v.kind == kind) null else "$name：${v.kind}（${v.reason}）"
        }
        assertEquals(emptyList<String>(), wrong)
    }

    @Test
    fun `付完款和单笔账单要弹`() = check(
        Kind.DETAIL,
        mapOf(
            "微信账单详情" to "账单详情/团子咖啡/-23.50/当前状态/支付成功/支付时间/2026年12月26日 10:00:00/商品/拿铁/支付方式/零钱/交易单号/4200001234567890",
            "微信支付完成" to "支付成功/团子咖啡/￥23.50/完成",
            "支付宝付款完成" to "付款成功/¥23.50/付款方式/余额宝/完成",
            "支付宝账单详情" to "账单详情/团子咖啡/-23.50/交易成功/创建时间/2026-12-26 10:00/付款方式/花呗/商品说明/拿铁",
            "微信红包" to "团子的红包/恭喜发财，大吉大利/88.00元/已存入零钱，可直接提现",
            "微信转账收到" to "+50.00/当前状态/已存入零钱/转账说明/微信转账/转账时间/2026年12月17日/转账单号/1000",
            "支付宝退款" to "账单详情/88.00/退款成功/查看原账单/创建时间/2026-12-18/退款方式/花呗/订单号",
            "京东订单" to "订单详情/完成/实付款 ¥29.88/订单编号/支付方式/在线支付/支付时间/2026-12-01",
            "淘宝订单" to "♥ 已签收/实付款 ¥36.90/订单编号 1234/创建时间 2026-12-01 10:00:00/加入购物车/申请售后",
            "云闪付" to "交易成功/¥12.00/订单金额/12.00元/付款方式/工商银行",
            "银行扣款" to "交易详情/交易金额/-120.00/交易时间/2026-12-01 10:00/交易地点",
        ),
    )

    @Test
    fun `账单列表要弹`() = check(
        Kind.LIST,
        mapOf(
            "微信" to "账单/全部账单/查找交易/2026年12月/支出¥3,200.00 收入¥300.00/团子咖啡/12月26日 10:00/-23.50/地铁/12月25日/-4.00",
            "支付宝" to "账单/全部/支出/转账/退款/12月/支出¥1,200.00/收入¥0.00/团子咖啡/-23.50/水果店/-18.00",
        ),
    )

    @Test
    fun `带到关键词但不是账单的不弹`() = check(
        Kind.NONE,
        mapOf(
            "聊天提到账单" to "团子/账单你看一下/这个月信用卡账单 3200 元/[转账] ¥200.00/发送",
            "聊天里的转账" to "橙子/¥200.00/已收款/微信转账/晚上吃什么/收到",
            "微信服务页" to "服务/收付款/钱包/¥1024.00/生活缴费/信用卡还款/红包",
            "收付款码" to "收付款/付款码/向商家付款/点击可查看付款码数字/零钱/优先使用此支付方式付款/二维码收款",
            "公众号文章" to "如何看懂信用卡账单/上周末我交易了一笔 25.00 元/阅读 1万/在看",
            "支付宝首页" to "扫一扫/收付款/出行/卡包/余额宝/昨日收益 1.23/账单/查看物流",
            "支付宝我的" to "我的/账单/总资产/余额 ¥120.00/余额宝/花呗/银行卡",
            "淘宝商品页" to "¥69.9起/券后价¥49.9/已售5万+/先用后付·0元下单，确认收货后付款/支付方式/花呗分期/加入购物车/立即购买",
            "拼多多商品页" to "¥19.90/已拼10万件/先用后付/发起拼单 ¥15.90/单独购买 ¥19.90/待收货 3",
            "购物车" to "购物车(12)/管理/天猫超市/¥36.9/合计：¥73.80/全选/结算(2)",
            "淘宝订单列表" to "我的订单/全部/待付款/待发货/待收货/待评价/天猫超市/交易成功/实付款¥36.90/确认收货/实付款¥18.00",
            "美团订单列表" to "全部订单/待付款/待使用/待评价/蜜雪冰城/已完成/¥8.00/再来一单/实付¥12.5",
            "确认订单" to "确认订单/送至 家/商品总价/¥36.90/运费/¥0.00/合计：¥36.90/支付方式/提交订单",
            "收银台" to "收银台/订单金额 ¥36.90/剩余支付时间 14:59/选择支付方式/微信支付/支付宝/确认付款 ¥36.90",
            "物流页" to "查看物流/运输中/预计明天送达/顺丰速运/运单号 SF123/确认收货",
            "优惠券" to "我的红包/满30减5/5元/已领取/去使用/微信红包",
            "直播" to "小黄车/¥19.9/已售 2万/去抢购/下单返5元/支付方式",
            "笔记" to "理财/我的收支明细大公开/工资 8000.00 元/消费记录/点赞 200",
            "银行首页" to "账户总览/转账/信用卡账单/本期应还 ¥3,200.00/收支明细/理财",
        ),
    )

    @Test
    fun `没有金额不弹`() {
        val v = BillPage.judge(lines("订单详情/已签收/订单编号/支付方式"))
        assertFalse(v.isBill)
        assertFalse(v.hasAmount)
    }

    @Test
    fun `诊断里只有固定的词`() {
        val v = BillPage.judge(lines("支付成功/团子的秘密小店/¥23.50/订单编号 998877/完成"))
        assertTrue(v.isBill)
        assertFalse(v.reason, v.reason.contains("团子") || v.reason.contains("9988"))
    }

    private fun page(text: String, pkg: String = "a", activity: String = "x", kind: Kind = Kind.DETAIL) =
        PageId.of(pkg, activity, lines(text), kind)

    @Test
    fun `同一笔滚动或弹出对话框还是同一页`() {
        val top = page("账单详情/-23.50/交易单号/4200001234567890")
        assertTrue(top.same(page("交易单号/4200001234567890/对订单有疑惑/-23.50", activity = "dialog")))
        assertFalse(top.same(page("账单详情/-23.50/交易单号/4200001234567891")))
        assertFalse(top.same(page("账单详情/-23.50/交易单号/4200001234567890", pkg = "b")))
    }

    @Test
    fun `时间写法不同也认得出`() {
        assertTrue(page("支付时间 2026年2月6日 10:05:00").same(page("支付时间/2026-02-06 10:05")))
        assertFalse("到期时间不算", page("2026-12-31 23:59 到期/8.00").exact)
    }

    @Test
    fun `没有单号就看金额`() {
        val done = page("支付成功/￥23.50/完成")
        assertFalse(done.exact)
        assertTrue(done.same(page("支付成功/￥23.50/立减 0.50")))
        assertFalse(done.same(page("支付成功/￥8.00/完成")))
    }

    @Test
    fun `账单列表滚动后还是那个列表，点进一笔就不是了`() {
        val list = page("账单/12月/-23.50/-4.00", kind = Kind.LIST)
        assertTrue(list.same(page("账单/11月/-9.00/-1.00", kind = Kind.LIST)))
        assertFalse(list.same(page("账单详情/-23.50")))
        assertFalse("列表里的时间不是某一笔的", page("账单/2026-12-26 10:00/-23.50", kind = Kind.LIST).exact)
    }

    @Test
    fun `收起过的一页，一直停在那里就不再弹，离开再来按时间算`() {
        val min = 60_000L
        val a = page("账单详情/-23.50/交易单号/4200001234567890")
        val other = page("首页/收付款")
        val r = RestingPages()
        r.add(a, 2 * min, 0)
        assertTrue("一直没走", r.covers(a, 4 * min))
        assertTrue(r.covers(a, 8 * min))
        assertFalse(r.covers(other, 9 * min))
        assertFalse("走开过，也过了时间", r.covers(a, 9 * min))
        r.add(a, 2 * min, 0)
        assertFalse("很久没动静，当成离开过", r.covers(a, 60 * min))
        r.add(a, 30 * min, 0)
        r.left()
        assertTrue(r.covers(a, 29 * min))
        assertFalse(r.covers(a, 31 * min))
    }

    @Test
    fun `认不出账单就越来越少认字，换页后重新来`() {
        val pace = OcrPace()
        assertTrue(pace.fresh)
        assertEquals(0, pace.wait(1_000))
        val waits = List(5) {
            pace.missed(1_000)
            pace.wait(1_000)
        }
        assertEquals(listOf(2_500L, 5_000L, 10_000L, 10_000L, 10_000L), waits)
        assertEquals(4_000, pace.wait(7_000))
        assertFalse(pace.fresh)
        pace.reset()
        assertEquals(0, pace.wait(1_000))
    }

    @Test
    fun `旧的触发页还是原来的认法`() {
        val rule = TriggerRule(1, 1, "a", "x", "加油卡", listOf("加油卡余额", "本次加油", "油枪"))
        fun hit(page: String) = rule.matches("a", "", BillPage.clean(lines(page)).toSet(), page.replace("/", ""))
        assertTrue(hit("您的加油卡余额 200/本次加油 3 升"))
        assertFalse(hit("您的加油卡余额 200"))
        assertTrue("没有文字的按界面认", TriggerRule(1, 1, "a", "x", "", emptyList()).matches("a", "x", emptySet(), ""))
    }

    private fun hit(rule: TriggerRule, page: String) =
        rule.matches("a", "", BillPage.clean(lines(page)).toSet(), page.replace("/", ""))

    @Test
    fun `学会这页要弹，下一笔不同也认得`() {
        val labels = BillPage.labels(lines("停车缴费/橙团停车场/入场时间/离场时间/停车时长/12.00 元/缴费记录/开发票"))
        val rule = TriggerRule.show(1, "a", "", labels)
        assertTrue(hit(rule, "停车缴费/另一个停车场/入场时间/离场时间/停车时长/8.00 元/开发票"))
        assertFalse(hit(rule, "首页/停车缴费/附近停车场/开发票"))
    }

    @Test
    fun `学会这页别弹，只管两次都有的字`() {
        val first = BillPage.labels(lines("领奖中心/每日签到/支付成功/我的奖励/橙子味汽水/去使用/规则说明"))
        val second = BillPage.labels(lines("领奖中心/每日签到/支付成功/我的奖励/团子抱枕/去使用/规则说明"))
        val shared = BillPage.shared(first, second)
        assertFalse(shared.contains("橙子味汽水"))
        val rule = TriggerRule.mute(1, "a", "", shared)
        assertTrue(hit(rule, "领奖中心/每日签到/支付成功/我的奖励/雨伞/去使用/规则说明"))
        assertFalse("别的付款页照常弹", hit(rule, "支付成功/¥23.50/付款方式/完成"))
        assertTrue(BillPage.shared(first, BillPage.labels(lines("账单详情/支付方式/交易单号/对方账户"))).isEmpty())
    }
}
