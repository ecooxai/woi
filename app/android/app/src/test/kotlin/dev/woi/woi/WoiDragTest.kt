package dev.woi.woi

import org.junit.Assert.*
import org.junit.Test

class WoiDragTest {
    @Test fun keepsEveryPointInOrder() {
        val drag = WoiDragRequest.parse(listOf(10, 20, 10, 320, 410, 320), true)
        assertEquals(listOf(10f to 20f, 10f to 320f, 410f to 320f), drag.points)
        assertTrue(drag.hold)
        assertEquals(700f, drag.length, 0.01f)
        assertEquals(583L, drag.durationMs)
    }

    @Test fun durationStaysBounded() {
        assertEquals(300L, WoiDragRequest.parse(listOf(0, 0, 5, 0), false).durationMs)
        assertEquals(6000L, WoiDragRequest.parse(listOf(0, 0, 90000, 0), false).durationMs)
    }

    @Test fun rejectsWhatIsNotADrag() {
        for (bad in listOf(null, listOf(1, 2), listOf(1, 2, 3), listOf(1, 2, 1, 2), listOf(1, 2, -3, 4), listOf(1, 2, "a", 4),
            List(202) { it })) {
            assertThrows(IllegalArgumentException::class.java) { WoiDragRequest.parse(bad, false) }
        }
    }
}
