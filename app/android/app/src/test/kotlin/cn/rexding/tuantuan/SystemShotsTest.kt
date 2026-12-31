package cn.rexding.tuantuan

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.random.Random

class SystemShotsTest {
    @Test
    fun knowsWhereEachBrandKeepsScreenshots() {
        for (path in listOf("DCIM/Screenshots/", "Pictures/Screenshots/", "Pictures/截屏/", "截图/", "DCIM/ScreenCapture/")) {
            assertTrue(path, SystemShots.isShot(path, "x.jpg"))
        }
        assertTrue(SystemShots.isShot("DCIM/Camera/", "Screenshot_2026-12-26-10-00-00.jpg"))
    }

    @Test
    fun leavesOtherPicturesAlone() {
        assertFalse(SystemShots.isShot("DCIM/Camera/", "IMG_20261226.jpg"))
        assertFalse(SystemShots.isShot("Pictures/WeiXin/", "mmexport1.jpg"))
        assertFalse(SystemShots.isShot("Download/", "Screenshot_1.png"))
        assertFalse(SystemShots.isShot("Pictures/橙团记账/", "报表.jpg"))
        assertFalse(SystemShots.isShot("Pictures/我的截图收藏/", "a.jpg"))
    }

    @Test
    fun knowsTheScreenshotToolsOfEachBrand() {
        for (pkg in listOf("com.android.systemui", "com.miui.screenshot", "com.oplus.screenshot", "com.vivo.smartshot", "com.samsung.android.app.smartcapture")) {
            assertTrue(pkg, SystemShots.isShotUi(pkg))
        }
        assertFalse(SystemShots.isShotUi("com.tencent.mm"))
    }

    /** 一页假的字：每 8 行一条，长短和深浅各不相同，中间是空白。 */
    private fun page(seed: Int, height: Int): Array<IntArray> {
        val r = Random(seed)
        val page = Array(height) { IntArray(ShotPrint.WIDTH) { 250 } }
        for (top in 0 until height - 8 step 8) {
            val from = r.nextInt(30)
            val to = from + 10 + r.nextInt(50)
            for (y in top until top + 4) for (x in from until to) page[y][x] = 60 + r.nextInt(120)
        }
        return page
    }

    private fun noisy(rows: List<IntArray>, seed: Int = 1): ShotPrint {
        val r = Random(seed)
        return ShotPrint(rows.map { row -> IntArray(row.size) { (row[it] + r.nextInt(-6, 7)).coerceIn(0, 255) } }.toTypedArray())
    }

    @Test
    fun findsTheShortOneInsideTheLongOne() {
        val long = page(1, 700)
        assertTrue(noisy(long.toList()).covers(noisy(long.toList().subList(0, 213), 2)))
        assertTrue(noisy(long.toList()).covers(noisy(long.toList().subList(300, 513), 3)))
    }

    @Test
    fun keepsBothWhenTheyAreDifferentPages() {
        val long = ShotPrint(page(1, 700))
        assertFalse(long.covers(ShotPrint(page(2, 213))))
        assertFalse("短的不能包含长的", ShotPrint(page(1, 213)).covers(long))
        val blank = ShotPrint(Array(213) { IntArray(ShotPrint.WIDTH) { 255 } })
        assertFalse("空白的到处都一样，不能算", ShotPrint(Array(700) { IntArray(ShotPrint.WIDTH) { 255 } }).covers(blank))
    }

    /** 手快的时候系统截图和点团子前后脚，同一屏来了两张：认得出是同一张，换了一页的不能认错。 */
    @Test
    fun knowsTwoShotsOfTheSameScreen() {
        val screen = page(1, 213)
        val own = noisy(screen.toList(), 2)
        // 系统截的那张压缩不一样，团子那一小块还被涂成了底色。
        val painted = screen.map { it.copyOf() }
        for (y in 90 until 104) for (x in 80 until 94) painted[y][x] = 250
        assertTrue(own.same(noisy(painted, 3)))
        assertFalse("换了一页", own.same(ShotPrint(page(2, 213))))
        assertFalse("长截图不是同一张", own.same(noisy(page(1, 700).toList(), 3)))
        assertFalse(ShotPrint(emptyArray()).same(ShotPrint(emptyArray())))
    }

    /** 屏幕按 1080×2400 算，缩小后的一整屏是 213 行。 */
    private fun settle(new: ShotPrint, vararg old: Pair<Long, ShotPrint>) = ShotPrint.settle(new, old.toMap(), 1080, 2400)

    @Test
    fun `同一屏的以用户最后存下的那张为准`() {
        val long = page(1, 700).toList()
        val screen = long.subList(100, 313)

        // 先截了一屏，接着截成长图：长的替掉短的。
        settle(noisy(long, 2), 7L to noisy(screen)).let {
            assertEquals(setOf(7L), it.drop)
            assertEquals(null, it.into)
        }
        // 截完裁掉上下只留中间一段：用户要的是裁过的这张。
        settle(noisy(screen.subList(60, 160), 2), 7L to noisy(screen)).let {
            assertEquals(setOf(7L), it.drop)
            assertEquals(null, it.into)
        }
        // 长图存好后又裁短了，还是比一屏长：也换成裁过的。
        settle(noisy(long.subList(50, 450), 2), 7L to noisy(long)).let {
            assertEquals(setOf(7L), it.drop)
            assertEquals(null, it.into)
        }
        // 长图里已经有的地方又截了一整屏：新的不要，算进长图里。
        settle(noisy(screen, 2), 7L to noisy(long)).let {
            assertEquals(emptySet<Long>(), it.drop)
            assertEquals(7L, it.into)
        }
        // 换了一页：都留着。
        settle(ShotPrint(page(2, 213)), 7L to noisy(screen)).let {
            assertEquals(emptySet<Long>(), it.drop)
            assertEquals(null, it.into)
        }
    }

    @Test
    fun `裁过的只替掉它出自的那一张`() {
        // 两笔版式一样的账单：标题、栏目都相同，只有右边的金额和单号不一样。
        fun bill(seed: Int): List<IntArray> {
            val rows = page(1, 213).map { it.copyOf() }
            val r = Random(seed)
            for (top in 0 until 205 step 8) for (y in top until top + 4) for (x in 70 until 92) rows[y][x] = 60 + r.nextInt(120)
            return rows
        }
        val first = bill(10)
        val second = bill(20)
        val cropped = noisy(second.subList(40, 150), 3)
        val verdict = settle(cropped, 1L to noisy(first), 2L to noisy(second, 2))
        assertEquals("前一笔不能跟着丢", setOf(2L), verdict.drop)
        // 两张一样像的时候算后截的那张：刚截完就裁的是它。
        assertEquals(setOf(2L), settle(cropped, 1L to noisy(second), 2L to noisy(second)).drop)
    }

    @Test
    fun `认得出没动过的一整屏`() {
        assertTrue(ShotPrint(page(1, 213)).fills(1080, 2400))
        assertTrue("缩小过的比例不变", ShotPrint(page(1, 213)).fills(720, 1600))
        assertFalse("裁短了", ShotPrint(page(1, 150)).fills(1080, 2400))
        assertFalse("长截图", ShotPrint(page(1, 700)).fills(1080, 2400))
        assertFalse(ShotPrint(page(1, 213)).fills(0, 0))
    }

    private fun entry(id: Long, pkg: String, title: String, vararg labels: String, how: String = "shot") =
        ManualPages.Entry(id, id, pkg, "", title, labels.toSet(), how, bill = false)

    @Test
    fun theSameKindOfPageIsOneEntry() {
        var all = ManualPages.merge(emptyList(), entry(1, "a", "订单详情", "实付款", "下单时间", "配送信息"))
        all = ManualPages.merge(all, entry(2, "b", "订单详情", "实付款", "下单时间", "配送信息"))
        all = ManualPages.merge(all, entry(3, "a", "橙子小店", "实付款", "下单时间", "配送信息", how = "tile"))
        assertEquals(listOf(3L, 2L), all.map { it.id })
        assertEquals(listOf(2, 1), all.map { it.count })
        assertEquals("tile", all.first().how)
        for (i in 10L..60L) all = ManualPages.merge(all, entry(i, "app$i", "页面$i", "甲$i", "乙$i", "丙$i"))
        assertEquals(20, all.size)
    }

    @Test
    fun namesThePageTheWayPeopleSayIt() {
        assertEquals("订单详情", BillPage.heading(listOf("9:41", "返回", "橙子小店", "订单详情 >", "¥12.00")))
        assertEquals("橙子小店", BillPage.heading(listOf("9:41", "橙子小店", "¥12.00")))
        assertEquals("", BillPage.heading(listOf("12.00")))
    }

    @Test
    fun `替掉的截图编号写进文件名`() {
        assertEquals("share_1_0_s43-42.png", GalleryImages.nameWith("share_1_0_s43.png", listOf(42L)))
        assertEquals("share_1_0_s43.png", GalleryImages.nameWith("share_1_0_s43.png", emptyList()))
        assertEquals("cap_1.png", GalleryImages.nameWith("cap_1.png", listOf(42L)))
    }

    @Test
    fun `认得出截图界面的窗口，状态栏不算`() {
        assertTrue(SystemShots.isShotWindow("com.miui.screenshot", ""))
        assertTrue(SystemShots.isShotWindow("com.android.systemui", "ScreenshotUI"))
        assertFalse(SystemShots.isShotWindow("com.android.systemui", "StatusBar"))
        assertFalse(SystemShots.isShotWindow("com.example.parking", "停车"))
    }
}
