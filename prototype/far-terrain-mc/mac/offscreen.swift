import Foundation
import Metal

// Execute only the packaged terrain vertex and fragment stages. No window or game device is required.
enum Failure: Error { case message(String) }
guard CommandLine.arguments.count == 11,
      let width=Int(CommandLine.arguments[1]), let height=Int(CommandLine.arguments[2]),
      let device=MTLCreateSystemDefaultDevice(), let queue=device.makeCommandQueue() else {
    throw Failure.message("usage: offscreen W H vertex.metal fragment.metal camera.bin field.u32 surface.pfs ownership.u32 landscape.pfl output.rgba32f (requires Metal)")
}
func data(_ arg:Int) throws -> Data {try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[arg]),options:.mappedIfSafe)}
func textureBuffer(_ bytes:Data) throws -> MTLTexture {
    guard bytes.count>0 && bytes.count%4==0 else {throw Failure.message("invalid uint32 input")}
    let b=bytes.withUnsafeBytes{device.makeBuffer(bytes:$0.baseAddress!,length:bytes.count,options:.storageModeShared)}
    let desc=MTLTextureDescriptor.textureBufferDescriptor(with:.r32Uint,width:bytes.count/4,resourceOptions:.storageModeShared,usage:.shaderRead)
    guard let texture=b?.makeTexture(descriptor:desc,offset:0,bytesPerRow:bytes.count) else{throw Failure.message("texel buffer allocation failed")}
    return texture
}
func shader(_ arg:Int,_ name:String) throws -> MTLFunction {
    let options=MTLCompileOptions()
    if #available(macOS 15, *) {options.mathMode = .safe} else {options.fastMathEnabled=false}
    let lib=try device.makeLibrary(source:String(decoding:try data(arg),as:UTF8.self),options:options)
    guard let fn=lib.makeFunction(name:name) else {throw Failure.message("could not load "+name)}
    return fn
}
let pipe=MTLRenderPipelineDescriptor()
pipe.vertexFunction=try shader(3,"main0");pipe.fragmentFunction=try shader(4,"main0")
pipe.colorAttachments[0].pixelFormat = .rgba32Float
let state=try device.makeRenderPipelineState(descriptor:pipe)
let desc=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.rgba32Float,width:width,height:height,mipmapped:false)
desc.usage = [.renderTarget];desc.storageMode = .shared
guard let image=device.makeTexture(descriptor:desc) else {throw Failure.message("render target allocation")}
let textures=try [(1,textureBuffer(data(6))),(2,textureBuffer(data(7))),(3,textureBuffer(data(8))),(5,textureBuffer(data(9)))]
let uniforms=try data(5)
let fog:[Float]=[0.53,0.68,0.89,1,1000000,1100000,1000000,1100000,1100000,1100000,0,0]
let pass=MTLRenderPassDescriptor()
let target=pass.colorAttachments[0]!
target.texture=image;target.loadAction = .clear;target.storeAction = .store
target.clearColor=MTLClearColorMake(0,0,0,0)
var elapsed=[Double]()
for _ in 0..<12 {
    guard let command=queue.makeCommandBuffer(),let draw=command.makeRenderCommandEncoder(descriptor:pass) else{throw Failure.message("Metal encoder unavailable")}
    draw.setRenderPipelineState(state)
    uniforms.withUnsafeBytes{draw.setVertexBytes($0.baseAddress!,length:$0.count,index:0);draw.setFragmentBytes($0.baseAddress!,length:$0.count,index:0)}
    fog.withUnsafeBytes{draw.setFragmentBytes($0.baseAddress!,length:$0.count,index:4)}
    for (index, texture) in textures {draw.setFragmentTexture(texture,index:index)}
    draw.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:6)
    draw.endEncoding();command.commit();command.waitUntilCompleted()
    if let error=command.error{throw error}
    elapsed.append((command.gpuEndTime-command.gpuStartTime)*1000)
}
var pixels=Data(count:width*height*16)
pixels.withUnsafeMutableBytes{image.getBytes($0.baseAddress!,bytesPerRow:width*16,from:MTLRegionMake2D(0,0,width,height),mipmapLevel:0)}
try pixels.write(to:URL(fileURLWithPath:CommandLine.arguments[10]))
print("\(device.name) GPU command ms \(elapsed)")
