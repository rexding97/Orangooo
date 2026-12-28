package cn.rexding.tuantuan

import android.animation.ObjectAnimator
import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.view.View
import android.view.animation.LinearInterpolator

/**
 * 点了对勾、已经交给 App 在后台识别的这一次截图。
 *
 * [ticket] 由 Flutter 给，点开时原样还回去，用来找到是哪一笔；空的是还没开始识别，要先打开 App 处理。
 * [expanded] 刚有结果时是一条带字的（有 [brief] 时是一张卡片），过一会儿收成小图标，不一直挡着别的应用。
 */
class CaptureJob(
    val state: State,
    val title: String = "",
    val ticket: String = "",
    val expanded: Boolean = state != State.WORKING,
    val brief: Brief? = null,
) {
    /**
     * 认出来的内容，给用户在悬浮卡片上核对。
     *
     * [hint] 是要用户留意的；[confirm] 为 true 才能直接点「记下」，其余的要点开 App 处理。
     */
    class Brief(val lines: List<String>, val hint: String, val confirm: Boolean)


    enum class State(val id: String) {
        WORKING("working"),
        READY("ready"),

        /** 没认出来，或者要用户先登录、同意才能继续。 */
        ATTENTION("attention"),
        ;

        companion object {
            fun of(id: String?): State? = entries.firstOrNull { it.id == id }
        }
    }

    /** 不用一直占着团子：记好了的随时能让位，要处理的等收成小图标以后。 */
    val settled: Boolean
        get() = state == State.READY || (state == State.ATTENTION && !expanded)

    fun collapsed() = CaptureJob(state, title, ticket, expanded = false, brief)

    fun reopened() = CaptureJob(state, title, ticket, expanded = true, brief)
}

/** 团子外面转着的一圈，表示正在记。系统关了动画时停在原地。 */
class WorkingRing(context: Context, private val stroke: Float, track: Int, arc: Int) : View(context) {
    private val trackPaint = paint(track)
    private val arcPaint = paint(arc).apply { strokeCap = Paint.Cap.ROUND }
    private var spin: ObjectAnimator? = null

    private fun paint(c: Int) = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = c
        style = Paint.Style.STROKE
        strokeWidth = stroke
    }

    override fun onDraw(canvas: Canvas) {
        val inset = stroke / 2
        val w = width - inset
        val h = height - inset
        canvas.drawOval(inset, inset, w, h, trackPaint)
        canvas.drawArc(inset, inset, w, h, -90f, 100f, false, arcPaint)
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        spin = ObjectAnimator.ofFloat(this, ROTATION, 0f, 360f).apply {
            duration = 1100
            interpolator = LinearInterpolator()
            repeatCount = ValueAnimator.INFINITE
            start()
        }
    }

    override fun onDetachedFromWindow() {
        spin?.cancel()
        spin = null
        super.onDetachedFromWindow()
    }
}

/** 团子右下角的小圆标：记好了是对勾，要处理是感叹号。 */
class JobBadge(context: Context, private val ok: Boolean, private val fill: Int, private val mark: Int) : View(context) {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)

    override fun onDraw(canvas: Canvas) {
        val s = width.toFloat()
        val c = s / 2
        paint.style = Paint.Style.FILL
        paint.color = Color.WHITE
        canvas.drawCircle(c, c, c, paint)
        paint.color = fill
        canvas.drawCircle(c, c, c - s * 0.08f, paint)
        paint.color = mark
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = s * 0.12f
        paint.strokeCap = Paint.Cap.ROUND
        paint.strokeJoin = Paint.Join.ROUND
        if (ok) {
            val check = Path().apply {
                moveTo(s * 0.30f, s * 0.52f)
                lineTo(s * 0.45f, s * 0.66f)
                lineTo(s * 0.71f, s * 0.37f)
            }
            canvas.drawPath(check, paint)
        } else {
            canvas.drawLine(c, s * 0.28f, c, s * 0.54f, paint)
            canvas.drawPoint(c, s * 0.72f, paint)
        }
    }
}
