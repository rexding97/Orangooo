package cn.rexding.tuantuan

/**
 * 看一屏文字像不像能记账的页面。只在手机上算，不保存文字。
 *
 * 按整行认，不是「文字里带到就算」：商品页写着「先用后付，确认收货后付款」、聊天里提到「账单」都不算。
 * 单独一个词不够，要两类线索对得上，比如「支付成功」加上单号、时间或付款方式。
 */
object BillPage {
    enum class Kind { NONE, DETAIL, LIST }

    /** [reason] 只有下面这些固定的词，不带屏幕上的内容，可以显示在诊断里。 */
    class Verdict(val kind: Kind, val hasAmount: Boolean, val reason: String) {
        val isBill get() = kind != Kind.NONE
    }

    private const val ENOUGH = 3.0
    private const val AGAINST = 3.0

    /** 付完了、退完了。 */
    private val done = words(
        "支付成功 付款成功 交易成功 付款完成 支付完成 扣款成功 扣费成功 退款成功 收款成功 转账成功 缴费成功 充值成功 " +
            "已存入零钱 已收款 已收钱 已全额退款 对方已收钱 收款到账",
    )

    /** 订单走到哪一步，都是付过钱的。 */
    private val state = words(
        "待发货 未发货 已发货 待收货 已签收 待使用 已使用 已消费 执行中 已完成 订单已完成 完成 已付款 已支付 已退款 商家处理中",
    )
    private val title = words(
        "账单详情 交易详情 付款详情 支付详情 订单详情 退款详情 转账详情 红包详情 预订详情 支付凭证 付款凭证 微信支付凭证 销售凭证 订单信息 商品费用",
    )

    /** 单笔账单才会列出来的几类信息，一类只算一次。 */
    private val fields = mapOf(
        "单号" to words("交易单号 商户单号 商家订单号 订单编号 订单号 订单号码 转账单号 退款单号 流水号"),
        "时间" to words("支付时间 付款时间 下单时间 创建时间 成交时间 转账时间 收款时间 交易时间 退款时间 销售时间"),
        "方式" to words("支付方式 付款方式 退款方式 收单机构 当前状态 交易状态 商户全称 商品说明"),
        "实付" to words("实付款 实付金额 实付价 实付 实际支付 支付金额 付款金额 交易金额 订单金额 退款金额 合计 共减 商品总价 总计"),
    )

    private val buying = Regex(".{0,6}(立即购买|领券购买|发起拼单|单独购买|去拼单|立即抢购).{0,6}")
    private val cart = Regex("去结算.{0,6}|结算[(（]\\d+[)）]")

    /** 还没付款：确认订单、收银台。 */
    private val paying = Regex("(提交订单|立即支付|确认付款|立即付款|去支付|去付款|继续付款)([¥￥]?[\\d.]+)?")
    private val orderTabs = words("待付款 待发货 待收货 待评价 待使用")

    private val amount = Regex("[¥￥]\\s*\\d|\\d+\\.\\d{2}|\\d元")
    private val amountLine = Regex("[-+−]?[¥￥]?\\d[\\d,]*\\.\\d{2}元?")
    private val listTitle = words("账单 全部账单 我的账单 账单明细 交易记录 交易明细 收支明细 消费记录")
    private val month = Regex("(\\d{4}年)?\\d{1,2}月(\\d{1,2}日.{0,8})?")
    private val leading = Regex("^[^\\p{L}\\p{N}¥￥+−-]+")
    private val white = Regex("\\s+")

    fun words(s: String) = s.split(' ')

    /** 去掉空白和行首的小图标，空行不要。 */
    fun clean(lines: Iterable<String>): List<String> =
        lines.map { leading.replace(white.replace(it, ""), "") }.filter { it.isNotEmpty() }

    fun judge(text: String): Verdict = judge(text.split('\n'))

    fun judge(lines: List<String>): Verdict {
        val rows = clean(lines)
        if (!amount.containsMatchIn(rows.joinToString("\n"))) return Verdict(Kind.NONE, false, "")
        fun find(list: List<String>, extra: Int) =
            list.firstOrNull { w -> rows.any { it.startsWith(w) && it.length <= w.length + extra } }

        val hits = mutableListOf<String>()
        var score = 0.0
        fun add(what: String?, points: Double) {
            if (what == null) return
            hits.add(what)
            score += points
        }
        add(find(done, 10), 2.0)
        add(find(state, 12), 1.5)
        add(find(title, 4) ?: "红包".takeIf { rows.any { it.length <= 16 && it.endsWith("的红包") } }, 1.5)
        for (list in fields.values) add(find(list, 26), 1.5)
        if (rows.any(buying::matches)) add("商品页", -AGAINST)
        if (rows.any(cart::matches)) add("购物车", -AGAINST)
        if (rows.any(paying::matches)) add("还没付款", -AGAINST)
        if (orderTabs.count { w -> rows.any { it.startsWith(w) && it.length <= w.length + 3 } } >= 2) add("订单列表", -AGAINST)

        val kind = when {
            score >= ENOUGH -> Kind.DETAIL
            isList(rows) -> Kind.LIST
            else -> Kind.NONE
        }
        return Verdict(kind, true, if (kind == Kind.LIST) "账单列表" else hits.joinToString("、"))
    }

    /** 微信、支付宝、银行里一屏列着好几笔的那种。首页上的「账单」入口旁边没有一串金额。 */
    private fun isList(rows: List<String>): Boolean =
        rows.any { it in listTitle } &&
            rows.count(amountLine::matches) >= 2 &&
            rows.any { month.matches(it) || (it.startsWith("支出") && amount.containsMatchIn(it)) }

    private val digits = Regex("[0-9¥￥%]")

    /** 各个 App 到处都有的词，认不出是哪一页。 */
    val generic = words(
        "确定 取消 返回 完成 更多 查看 复制 分享 保存 关闭 删除 编辑 下一步 上一步 首页 我的 设置 搜索 客服 消息 发现 " +
            "刷新 提交 确认 好的 帮助 详情 账单 订单 商品 服务 支付 付款 收款 转账 备注 标签 分类 记录 全部 筛选 " +
            "管理 添加 选择 请输入 加载中 已发货 待付款 加入购物车",
    ).toSet()

    /** 一页里的固定文字：没有数字、不长。学「这页弹不弹」用。 */
    fun labels(lines: Iterable<String>): Set<String> =
        clean(lines).filterTo(LinkedHashSet()) { it.length in 2..8 && it !in generic && !digits.containsMatchIn(it) }

    /** 这一页叫什么，给人看的：「账单详情」「支付成功」这种；没有就用第一段固定文字。 */
    fun heading(lines: Iterable<String>): String {
        val rows = clean(lines)
        val known = title + done + listTitle
        return known.firstOrNull { w -> rows.any { it.startsWith(w) && it.length <= w.length + 4 } } ?: labels(rows).firstOrNull().orEmpty()
    }

    /** 两页是不是同一类：较短的那页有六成固定文字，另一页也有。返回共有的文字，不像时为空。 */
    fun shared(a: Set<String>, b: Set<String>): Set<String> {
        val both = a intersect b
        return if (both.size >= 2 && both.size >= 0.6 * minOf(a.size, b.size)) both else emptySet()
    }
}

/** 认出「还是刚才那一页」：收起、记过以后不再自己弹。同一页滚动、弹出对话框、倒计时变化都不算换页。 */
class PageId private constructor(
    private val pkg: String,
    private val activity: String,
    private val list: Boolean,
    private val ids: Set<String>,
    private val amounts: Set<String>,
) {
    /** 有单号或到分钟的时间，认得准。 */
    val exact get() = ids.isNotEmpty() && !list

    fun same(o: PageId): Boolean = when {
        pkg != o.pkg || list != o.list -> false
        list -> true
        ids.isNotEmpty() && o.ids.isNotEmpty() -> ids.any { it in o.ids }
        amounts.isNotEmpty() && o.amounts.isNotEmpty() ->
            (amounts intersect o.amounts).size * 2 >= minOf(amounts.size, o.amounts.size)
        else -> amounts.isEmpty() && o.amounts.isEmpty() && activity == o.activity
    }

    companion object {
        // 14 位以上才当单号：客服电话、手机号在好多页上都一样。
        private val number = Regex("(?<!\\d)\\d{14,}(?!\\d)")
        private val time = Regex("(\\d{4})[-/.年](\\d{1,2})[-/.月](\\d{1,2})日?\\s*(\\d{1,2}):(\\d{2})")
        private val money = Regex("\\d[\\d,]*\\.\\d{2}(?!\\d)")

        fun of(pkg: String, activity: String, lines: List<String>, kind: BillPage.Kind): PageId {
            val text = lines.joinToString("\n")
            return PageId(
                pkg,
                activity,
                kind == BillPage.Kind.LIST,
                number.findAll(text).map { it.value }.toSet() +
                    // 23:59 多半是到期时间，不是这一笔的。
                    time.findAll(text).filterNot { it.groupValues[4] == "23" && it.groupValues[5] == "59" }
                        .map { it.groupValues.drop(1).joinToString("-") { n -> n.trimStart('0') } },
                money.findAll(text).map { it.value }.toSet(),
            )
        }
    }
}

/**
 * 读不到文字的页面多久截图认一次字。认字最费电：刚进来时认得勤，一直不是账单就越来越疏，换页后重新来。
 */
class OcrPace {
    private var misses = 0
    private var next = 0L

    /** 刚换页，多半还没加载完，可以很快再试几次。 */
    val fresh get() = misses == 0

    fun reset() {
        misses = 0
        next = 0L
    }

    fun missed(now: Long) {
        next = now + WAITS[minOf(misses, WAITS.size - 1)]
        misses++
    }

    /** 还要等多久才认下一次。 */
    fun wait(now: Long) = (next - now).coerceAtLeast(0L)

    companion object {
        val WAITS = longArrayOf(2_500, 5_000, 10_000)
    }
}

/** 刚收起、刚记过的那几页，先不自己弹出来。 */
class RestingPages {
    private class Entry(val page: PageId, val until: Long, var seen: Long, var staying: Boolean = true)

    private val entries = ArrayDeque<Entry>()

    fun add(page: PageId, ms: Long, now: Long) {
        entries.removeAll { it.page.same(page) && it.until <= now + ms }
        entries.addFirst(Entry(page, now + ms, now))
        while (entries.size > 20) entries.removeLast()
    }

    /** 一直停在那一页的，过了时间也不弹；离开以后才按时间算。五分钟没动静也当成离开过。 */
    fun covers(page: PageId, now: Long): Boolean {
        entries.removeAll { it.until <= now && (!it.staying || now - it.seen > AWAY_MS) }
        var covered = false
        for (e in entries) {
            if (e.page.same(page)) {
                covered = true
                e.seen = now
            } else {
                e.staying = false
            }
        }
        return covered
    }

    fun left() = entries.forEach { it.staying = false }

    companion object {
        const val AWAY_MS = 5 * 60_000L
    }
}

/**
 * 用户定下的「这类页面要弹」或「不弹」。
 *
 * [need] 大于 0 是学来的：[anchors] 里至少这么多个要整行出现；0 是从采样记录里手动选的，沿用原来的认法。
 */
class TriggerRule(
    val id: Long,
    val at: Long,
    val pkg: String,
    val activity: String,
    val title: String,
    val anchors: List<String>,
    val mute: Boolean = false,
    val need: Int = 0,
) {
    fun matches(pkg: String, activity: String, rows: Set<String>, compact: String): Boolean {
        if (pkg != this.pkg) return false
        if (need > 0) return anchors.count { it in rows } >= need
        val words = anchors.map { it.replace(white, "") }.filter { it.isNotEmpty() }
        if (words.isEmpty()) return this.activity.isNotEmpty() && this.activity == activity
        return words.count { compact.contains(it) } >= minOf(2, words.size)
    }

    companion object {
        private val white = Regex("\\s+")

        /** 只见过一页，里面会有这一笔才有的字，所以一半对上就算。 */
        fun show(id: Long, pkg: String, activity: String, labels: Set<String>, title: String = ""): TriggerRule {
            val anchors = labels.take(12)
            return TriggerRule(id, id, pkg, activity, title.ifEmpty { anchors.first() }, anchors, need = maxOf(2, (anchors.size + 1) / 2))
        }

        /** 两次都有的字才留下，要对上七成。 */
        fun mute(id: Long, pkg: String, activity: String, shared: Set<String>): TriggerRule {
            val anchors = shared.take(20)
            return TriggerRule(id, id, pkg, activity, anchors.first(), anchors, mute = true, need = maxOf(2, (anchors.size * 7 + 9) / 10))
        }
    }
}
