package cn.rexding.tuantuan

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

internal fun readJsonArray(context: Context, name: String): JSONArray {
    val file = File(context.filesDir, name)
    if (!file.exists()) return JSONArray()
    return try {
        JSONArray(file.readText())
    } catch (_: Exception) {
        JSONArray()
    }
}

internal fun writeJsonArray(context: Context, name: String, arr: JSONArray) {
    try {
        File(context.filesDir, name).writeText(arr.toString())
    } catch (_: Exception) {
    }
}

internal fun JSONObject.strings(key: String): List<String> {
    val arr = optJSONArray(key) ?: return emptyList()
    return (0 until arr.length()).map { arr.optString(it, "") }.filter { it.isNotEmpty() }
}

internal fun JSONArray.objects(): List<JSONObject> = (0 until length()).mapNotNull { optJSONObject(it) }

/** 用户定下的弹和不弹的页面，还有拖走过、问过的页面。都只存在这台手机上。 */
object PageRules {
    private const val RULES_FILE = "trigger_rules.json"
    private const val SEEN_FILE = "dismissed_pages.json"
    private const val MAX_RULES = 50
    private const val MAX_SEEN = 20

    /** 每次看页面都要比一遍，不能每次都读文件。 */
    private var cached: List<TriggerRule>? = null

    @Synchronized
    private fun all(context: Context): List<TriggerRule> = cached ?: readJsonArray(context, RULES_FILE).objects().map { o ->
        TriggerRule(
            id = o.optLong("id"),
            at = o.optLong("at", o.optLong("id")),
            pkg = o.optString("pkg"),
            activity = o.optString("activity"),
            title = o.optString("title", "触发页"),
            anchors = o.strings("anchors"),
            mute = o.optBoolean("mute"),
            need = o.optInt("need"),
        )
    }.also { cached = it }

    @Synchronized
    private fun save(context: Context, rules: List<TriggerRule>) {
        val kept = rules.take(MAX_RULES)
        cached = kept
        val arr = JSONArray()
        for (r in kept) {
            arr.put(
                JSONObject()
                    .put("id", r.id)
                    .put("at", r.at)
                    .put("pkg", r.pkg)
                    .put("activity", r.activity)
                    .put("title", r.title)
                    .put("anchors", JSONArray(r.anchors))
                    .put("mute", r.mute)
                    .put("need", r.need),
            )
        }
        writeJsonArray(context, RULES_FILE, arr)
    }

    fun forUi(context: Context): List<Map<String, Any>> = all(context).map {
        mapOf(
            "id" to it.id, "at" to it.at, "pkg" to it.pkg, "app" to appName(context, it.pkg),
            "title" to it.title, "anchors" to it.anchors, "mute" to it.mute,
        )
    }

    /** 用户自己教的应用不一定在支持名单里；系统不给看名字时为空。 */
    private fun appName(context: Context, pkg: String): String = try {
        context.packageManager.run { getApplicationLabel(getApplicationInfo(pkg, 0)).toString() }
    } catch (_: Exception) {
        ""
    }

    /** 这一页已经手动设过要弹。 */
    fun has(context: Context, pkg: String, activity: String, anchors: List<String>) =
        all(context).any { !it.mute && it.pkg == pkg && it.activity == activity && it.anchors == anchors }

    /** [page] 是定这条时看着的那一页；原来说反话的那几条不再算数，以最后一次说的为准。 */
    fun add(context: Context, rule: TriggerRule, page: List<String>) {
        val rows = BillPage.clean(page)
        val compact = rows.joinToString("")
        val others = all(context).filterNot {
            it.mute != rule.mute && it.matches(rule.pkg, rule.activity, rows.toSet(), compact)
        }
        save(context, listOf(rule) + others)
    }

    fun remove(context: Context, id: Long) = save(context, all(context).filter { it.id != id })

    /** 说过不弹的优先。 */
    fun find(context: Context, pkg: String, activity: String, rows: List<String>): TriggerRule? {
        val mine = all(context).filter { it.pkg == pkg }
        if (mine.isEmpty()) return null
        val set = rows.toSet()
        val compact = rows.joinToString("")
        return mine.sortedByDescending { it.mute }.firstOrNull { it.matches(pkg, activity, set, compact) }
    }

    /** 不在支持名单里、但用户教过的应用也要看。 */
    fun watches(context: Context, pkg: String) = all(context).any { !it.mute && it.pkg == pkg }

    fun packages(context: Context) = all(context).filterNot { it.mute }.map { it.pkg }.toSet()

    /**
     * 又拖走了一页。和以前拖走过的是同一类时，返回两次都有的字，可以问用户以后还弹不弹；
     * 第一次拖走、或者用户说过照常弹的，返回空。
     */
    fun dismissed(context: Context, pkg: String, labels: Set<String>): Set<String> {
        if (labels.size < 2) return emptySet()
        for (o in seen(context)) {
            if (o.optBoolean("declined")) continue
            val shared = o.sharedWith(pkg, labels)
            if (shared.isNotEmpty()) return if (o.optBoolean("keep")) emptySet() else shared
        }
        remember(context, pkg, labels, declined = false)
        return emptySet()
    }

    /** 问过了。[keep] 是用户说照常弹，以后不再问；说不弹的已经记成规则，这里不用再留。 */
    fun answered(context: Context, pkg: String, labels: Set<String>, keep: Boolean) {
        val seen = seen(context).mapNotNull { o ->
            when {
                o.optBoolean("declined") || o.sharedWith(pkg, labels).isEmpty() -> o
                keep -> o.put("keep", true)
                else -> null
            }
        }
        writeJsonArray(context, SEEN_FILE, JSONArray(seen))
    }

    /** 用户说过这类页面不用自动弹，下次手动截了也不再问。 */
    fun decline(context: Context, pkg: String, labels: Set<String>) = remember(context, pkg, labels, declined = true)

    fun declined(context: Context, pkg: String, labels: Set<String>) =
        seen(context).any { it.optBoolean("declined") && it.sharedWith(pkg, labels).isNotEmpty() }

    private fun seen(context: Context) = readJsonArray(context, SEEN_FILE).objects()

    private fun JSONObject.sharedWith(pkg: String, labels: Set<String>) =
        if (optString("pkg") == pkg) BillPage.shared(strings("labels").toSet(), labels) else emptySet()

    private fun remember(context: Context, pkg: String, labels: Set<String>, declined: Boolean) {
        val entry = JSONObject().put("pkg", pkg).put("labels", JSONArray(labels.take(40))).put("declined", declined)
        writeJsonArray(context, SEEN_FILE, JSONArray((listOf(entry) + seen(context)).take(MAX_SEEN)))
    }
}
