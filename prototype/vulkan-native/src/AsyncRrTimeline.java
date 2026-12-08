package prism.primary;

import com.mojang.renderpearl.backend.vulkan.VulkanCommandEncoder;
import com.mojang.renderpearl.backend.vulkan.VulkanDevice;
import com.mojang.renderpearl.backend.vulkan.VulkanQueue;
import java.util.ArrayDeque;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.vulkan.*;
import static org.lwjgl.vulkan.VK10.*;
import static org.lwjgl.vulkan.VK12.*;
import static org.lwjgl.vulkan.VK13.*;
import static org.lwjgl.vulkan.KHRSynchronization2.vkQueueSubmit2KHR;

final class AsyncRrTimeline implements AutoCloseable {
    private final VkDevice device;
    private final VulkanQueue compute;
    private final int graphicsFamily;
    private final long pool,ready,consumed;
    private final AsyncRrPlan order = new AsyncRrPlan();
    private final ArrayDeque<Submission> inFlight = new ArrayDeque<>();
    private record Submission(long frame,VkCommandBuffer command){}

    static String unavailable(VulkanDevice renderDevice){
        var gfx=renderDevice.graphicsQueue();
        var compute=renderDevice.computeQueue();
        if(compute==null || compute.vkQueue().address()==gfx.vkQueue().address())return "no independent compute queue";
        var device=renderDevice.vkDevice();
        if(device.getCapabilities().vkQueueSubmit2KHR==0 || device.getCapabilities().vkGetSemaphoreCounterValue==0)
            return "timeline semaphores or synchronization2 unavailable";
        try(var s=MemoryStack.stackPush()){
            var n=s.ints(0);
            vkGetPhysicalDeviceQueueFamilyProperties(device.getPhysicalDevice(),n,null);
            var families=VkQueueFamilyProperties.calloc(n.get(0),s);
            vkGetPhysicalDeviceQueueFamilyProperties(device.getPhysicalDevice(),n,families);
            if((families.get(compute.queueFamilyIndex()).queueFlags() & VK_QUEUE_COMPUTE_BIT)==0)
                return "independent queue does not support compute";
        }
        return null;
    }

    AsyncRrTimeline(VulkanDevice renderDevice){
        device=renderDevice.vkDevice();
        compute=renderDevice.computeQueue();
        graphicsFamily=renderDevice.graphicsQueue().queueFamilyIndex();
        long madePool=0, madeReady=0, madeConsumed=0;
        try(var s=MemoryStack.stackPush()){
            var ptr=s.mallocLong(1);
            var info=VkCommandPoolCreateInfo.calloc(s).sType$Default().flags(VK_COMMAND_POOL_CREATE_TRANSIENT_BIT)
                .queueFamilyIndex(compute.queueFamilyIndex());
            PrimaryCompute.check(vkCreateCommandPool(device,info,null,ptr),"async RR command pool");
            madePool=ptr.get(0);
            madeReady=semaphore(s);
            madeConsumed=semaphore(s);
        }catch(RuntimeException | Error e){
            dispose(madePool,madeReady,madeConsumed);
            throw e;
        }
        pool=madePool;ready=madeReady;consumed=madeConsumed;
    }
    private long semaphore(MemoryStack s){
        var out=s.mallocLong(1);
        var type=VkSemaphoreTypeCreateInfo.calloc(s).sType$Default().semaphoreType(VK_SEMAPHORE_TYPE_TIMELINE).initialValue(0);
        var info=VkSemaphoreCreateInfo.calloc(s).sType$Default().pNext(type.address());
        PrimaryCompute.check(vkCreateSemaphore(device,info,null,out),"async RR timeline");
        return out.get(0);
    }
    int[] imageFamilies(){
        var c=compute.queueFamilyIndex();
        return c==graphicsFamily?new int[0]:new int[]{graphicsFamily,c};
    }
    long nextFrame(){return order.next();}
    VkCommandBuffer begin(){
        try(var s=MemoryStack.stackPush()){
            var completed=s.mallocLong(1);
            PrimaryCompute.check(vkGetSemaphoreCounterValue(device,ready,completed),"poll async RR timeline");
            while(!inFlight.isEmpty() && inFlight.peekFirst().frame<=completed.get(0)){
                vkFreeCommandBuffers(device,pool,inFlight.removeFirst().command);
            }
            var pointer=s.mallocPointer(1);
            var allocate=VkCommandBufferAllocateInfo.calloc(s).sType$Default().commandPool(pool)
                .commandBufferCount(1).level(VK_COMMAND_BUFFER_LEVEL_PRIMARY);
            PrimaryCompute.check(vkAllocateCommandBuffers(device,allocate,pointer),"allocate async RR prefix");
            var command=new VkCommandBuffer(pointer.get(0),device);
            var begin=VkCommandBufferBeginInfo.calloc(s).sType$Default().flags(VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT);
            PrimaryCompute.check(vkBeginCommandBuffer(command,begin),"begin async RR prefix");
            return command;
        }
    }
    void enqueue(VulkanCommandEncoder graphics,VkCommandBuffer prefix,long frame){
        var previous=order.reuseAfter(frame);
        PrimaryCompute.check(vkEndCommandBuffer(prefix),"end async RR prefix");
        try(var s=MemoryStack.stackPush()){
            var commands=VkCommandBufferSubmitInfo.calloc(1,s);
            commands.get(0).sType$Default().commandBuffer(prefix);
            var signal=VkSemaphoreSubmitInfo.calloc(1,s);
            signal.get(0).sType$Default().semaphore(ready).value(frame).stageMask(VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT);
            var submit=VkSubmitInfo2.calloc(1,s);
            submit.get(0).sType$Default().pCommandBufferInfos(commands).pSignalSemaphoreInfos(signal);
            if(previous!=0){
                var wait=VkSemaphoreSubmitInfo.calloc(1,s);
                wait.get(0).sType$Default().semaphore(consumed).value(previous).stageMask(VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT);
                submit.get(0).pWaitSemaphoreInfos(wait);
            }
            PrimaryCompute.check(vkQueueSubmit2KHR(compute.vkQueue(),submit,VK_NULL_HANDLE),"submit async RR prefix");
        }
        inFlight.addLast(new Submission(frame,prefix));
        order.enqueued(frame);
        graphics.waitSemaphore(ready,frame,VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT);
    }
    boolean retire(VulkanCommandEncoder graphics){
        long frame=order.pending();
        if(frame==0)return false;
        graphics.signalSemaphore(consumed,frame,VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT);
        order.retire(frame);
        return true;
    }
    private void dispose(long p,long r,long c){
        if(c!=0)vkDestroySemaphore(device,c,null);
        if(r!=0)vkDestroySemaphore(device,r,null);
        if(p!=0)vkDestroyCommandPool(device,p,null);
    }
    // Owner has flushed the graphics encoder and drained the VkDevice before close.
    @Override public void close(){dispose(pool,ready,consumed);}
}
