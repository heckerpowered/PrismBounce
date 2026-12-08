package prism.primary;

final class AsyncRrPlan {
    static String accelerationConflict(RayVariants requested,PathDispatch dispatch){
        if(requested.usesAlternateAcceleration())return "CLAS/PTLAS requested; async RR requires standard KHR";
        if(dispatch.isRayGen())return "SER requested; async RR requires compute dispatch";
        return null;
    }

    private long submitted, retired;
    long next(){
        if(submitted!=retired)throw new IllegalStateException("Previous RR frame still owns its guide images");
        return Math.incrementExact(submitted);
    }
    static int slot(long frame){return (int)((frame-1)&1);}
    long reuseAfter(long frame){
        if(frame!=next())throw new IllegalArgumentException("Async RR frame out of order");
        return Math.max(0,frame-2);
    }
    void enqueued(long frame){reuseAfter(frame);submitted=frame;}
    long pending(){return submitted==retired?0:submitted;}
    void retire(long frame){
        if(frame==0||frame!=pending())throw new IllegalArgumentException("Async RR frame not pending");
        retired=frame;
    }
}
