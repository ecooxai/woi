package dev.woi.woi

import kotlin.math.hypot

/** A press that moves through [points] before it lifts. [hold] first keeps the
 * finger still for a long press, which is how phone apps pick up an item. */
internal data class WoiDragRequest(val points: List<Pair<Float, Float>>, val hold: Boolean = false) {
    init {
        require(points.size in 2..MAX_POINTS) { "A drag needs 2 to $MAX_POINTS points" }
        require(points.all { (x, y) -> x.isFinite() && y.isFinite() && x >= 0 && y >= 0 }) { "Drag points must be on the screen" }
        require(length > 0) { "The drag points are all the same" }
    }

    val length get() = points.zipWithNext { a, b -> hypot(b.first - a.first, b.second - a.second) }.sum()

    /** Slow enough for apps to follow, well below Android's one-minute gesture limit. */
    val durationMs get() = (length / 1.2f).toLong().coerceIn(300, 6000)

    companion object {
        const val MAX_POINTS = 100

        /** [flat] is x1, y1, x2, y2, ... in screen pixels. */
        fun parse(flat: List<*>?, hold: Boolean): WoiDragRequest {
            require(flat != null && flat.size % 2 == 0 && flat.all { it is Number }) { "Drag points must be x, y pairs" }
            return WoiDragRequest(flat.map { (it as Number).toFloat() }.chunked(2) { it[0] to it[1] }, hold)
        }
    }
}
