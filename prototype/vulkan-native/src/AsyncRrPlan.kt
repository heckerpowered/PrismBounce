package prism.primary

class AsyncRrPlan {
    private var submitted: Long = 0L
    private var retired: Long = 0L

    /** Inspect the next sequence number. Only [enqueued] advances it. */
    fun next(): Long {
        if (submitted != retired)
            throw IllegalStateException("Previous RR frame still owns its guide images")
        return Math.incrementExact(submitted)
    }

    /** The previous use of this slot is two frames back. Zero means no wait. */
    fun reuseAfter(frame: Long): Long {
        if (frame != next()) throw IllegalArgumentException("Async RR frame out of order")
        return Math.max(0L, frame - 2)
    }

    fun enqueued(frame: Long) {
        reuseAfter(frame)
        submitted = frame
    }

    fun pending(): Long = if (submitted == retired) 0L else submitted

    fun retire(frame: Long) {
        if (frame == 0L || frame != pending())
            throw IllegalArgumentException("Async RR frame not pending")
        retired = frame
    }

    companion object {
        @JvmStatic
        fun accelerationConflict(requested: RayVariants, dispatch: PathDispatch): String? {
            if (requested.usesAlternateAcceleration())
                return "CLAS/PTLAS requested; async RR requires standard KHR"
            if (dispatch.isRayGen()) return "SER requested; async RR requires compute dispatch"
            return null
        }

        @JvmStatic fun slot(frame: Long): Int = ((frame - 1) and 1L).toInt()
    }
}
