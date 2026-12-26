package cn.rexding.tuantuan

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

/**
 * 团子没自己弹、用户手动截下来记的页面：哪个应用、哪种页面、怎么截的、截过几次。
 * 在设置里能直接定成「以后自动弹」。只存这台手机，只留页面上的固定文字，不留金额和单号。
 */
object ManualPages {
    private const val FILE = "manual_pages.json"
    private const val MAX = 20
    private const val MIN_LABELS = 3

    /** [bill] 这种页面本来就认得出是账单，会自己弹。[how] 是 shot（系统截图）或 tile（下拉开关）。 */
    class Entry(
        val id: Long,
        val at: Long,
        val pkg: String,
        val activity: String,
        val title: String,
        val labels: Set<String>,
        val how: String,
        val bill: Boolean,
        val count: Int = 1,
    )

    /** 同一类页面并成一条，记到最近一次上。 */
    fun merge(old: List<Entry>, new: Entry): List<Entry> {
        val same = old.firstOrNull { it.pkg == new.pkg && (it.title == new.title || BillPage.shared(it.labels, new.labels).isNotEmpty()) }
        val entry = if (same == null) new else Entry(new.id, new.at, new.pkg, new.activity, new.title, new.labels, new.how, new.bill, same.count + 1)
        return (listOf(entry) + (old - setOfNotNull(same))).take(MAX)
    }

    fun record(context: Context, entry: Entry) = save(context, merge(all(context), entry))

    fun clear(context: Context) = save(context, emptyList())

    /** 定成以后自动弹；文字太少认不出来的返回 false。 */
    fun autoShow(context: Context, id: Long): Boolean {
        val e = all(context).firstOrNull { it.id == id } ?: return false
        if (e.labels.size < MIN_LABELS) return false
        PageRules.add(context, TriggerRule.show(System.currentTimeMillis(), e.pkg, e.activity, e.labels, e.title), e.labels.toList())
        return true
    }

    /** state：auto 会自己弹，never 用户说过不弹，ask 可以定成自动弹，thin 文字太少认不出。listed 是已经在弹或不弹的名单里，不用再列一遍。 */
    fun forUi(context: Context): List<Map<String, Any>> = all(context).map { e ->
        val rule = PageRules.find(context, e.pkg, e.activity, e.labels.toList())
        val state = when {
            rule != null -> if (rule.mute) "never" else "auto"
            e.bill -> "auto"
            e.labels.size >= MIN_LABELS -> "ask"
            else -> "thin"
        }
        mapOf(
            "id" to e.id, "at" to e.at, "pkg" to e.pkg, "app" to PageRules.appName(context, e.pkg),
            "title" to e.title, "how" to e.how, "count" to e.count, "state" to state,
            "listed" to (rule != null),
        )
    }

    private fun all(context: Context) = readJsonArray(context, FILE).objects().map { o ->
        Entry(
            o.optLong("id"), o.optLong("at"), o.optString("pkg"), o.optString("activity"), o.optString("title"),
            o.strings("labels").toSet(), o.optString("how"), o.optBoolean("bill"), o.optInt("count", 1),
        )
    }

    private fun save(context: Context, entries: List<Entry>) = writeJsonArray(
        context,
        FILE,
        JSONArray(entries.map { e ->
            JSONObject().put("id", e.id).put("at", e.at).put("pkg", e.pkg).put("activity", e.activity).put("title", e.title)
                .put("labels", JSONArray(e.labels.take(40))).put("how", e.how).put("bill", e.bill).put("count", e.count)
        }),
    )
}
