#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <chrono>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <vector>
using Clock = std::chrono::steady_clock;
static double seconds(Clock::time_point t) { return std::chrono::duration<double>(Clock::now() - t).count(); }
static id<MTLBuffer> load(id<MTLDevice> gpu, NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length)
        throw std::runtime_error(path.UTF8String);
    return [gpu newBufferWithBytes:data.bytes length:data.length options:MTLResourceStorageModeShared];
}
static void checked(id<MTLCommandBuffer> cmd) {
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.status != MTLCommandBufferStatusCompleted)
        throw std::runtime_error(cmd.error.localizedDescription.UTF8String);
}
static void dispatch(id<MTLCommandBuffer> cmd, id<MTLComputePipelineState> pipeline, NSArray<id<MTLBuffer>> *buffers, NSUInteger x, NSUInteger y = 1) {
    auto enc = [cmd computeCommandEncoder];
    [enc setComputePipelineState:pipeline];
    for (NSUInteger j = 0; j < buffers.count; ++j)
        [enc setBuffer:buffers[j] offset:0 atIndex:j];
    [enc dispatchThreads:MTLSizeMake(x, y, 1) threadsPerThreadgroup:MTLSizeMake(MIN(x, pipeline.threadExecutionWidth), 1, 1)];
    [enc endEncoding];
}
