import Metal

/// Synchronous VRAM drawing. The emulation thread owns VRAM until the command finishes;
/// scanout continues drawing its separate immutable captures.
final class MetalRectangle {
    private let memory: MTLBuffer
    private let queue: MTLCommandQueue
    private let fill: MTLComputePipelineState
    private let scratch: MTLBuffer
    private(set) var operations = 0

    init?(pointer: UnsafeMutablePointer<UInt8>, size: Int) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let memory = device.makeBuffer(bytesNoCopy: pointer, length: size, options: .storageModeShared, deallocator: nil),
              let scratch = device.makeBuffer(length: size, options: .storageModePrivate),
              let library = try? device.makeLibrary(source: """
              #include <metal_stdlib>
              using namespace metal;
              kernel void rectangleFill(device uchar *v [[buffer(0)]],
                                        constant uint *p [[buffer(1)]], uint i [[thread_position_in_grid]]) {
                  if (i >= p[2] * p[3]) return;
                  uint row = i / p[2], column = i % p[2];
                  uint address = p[0] + row * p[1] + column;
                  v[address] = uchar(p[4] >> ((column % p[5]) * 8));
              }
              """, options: nil),
              let function = library.makeFunction(name: "rectangleFill"),
              let fill = try? device.makeComputePipelineState(function: function) else { return nil }
        self.memory = memory
        self.queue = queue
        self.fill = fill
        self.scratch = scratch
    }

    /// Rows have already been bounds-checked. Copies preserve CPU memmove ordering even
    /// when source and destination overlap across rows, by staging each row in sequence.
    func draw(destination: Int, destinationStride: Int, source: Int?, sourceStride: Int,
              rowBytes: Int, rows: Int, color: UInt32, pixelBytes: Int) -> Bool {
        guard rows > 0, rowBytes > 0, rowBytes <= memory.length,
              [1, 2, 4].contains(pixelBytes), rowBytes % pixelBytes == 0 else { return false }
        for row in 0..<rows {
            let offset = destination + row * destinationStride
            guard offset >= 0, offset <= memory.length - rowBytes else { return false }
            if let source {
                let from = source + row * sourceStride
                guard from >= 0, from <= memory.length - rowBytes,
                      from % 4 == 0, offset % 4 == 0, rowBytes % 4 == 0 else { return false }
            }
        }
        // Parallel fills must not have overlapping destination rows.
        if source == nil && rows > 1 && abs(destinationStride) < rowBytes { return false }
        guard let command = queue.makeCommandBuffer() else { return false }
        if let source {
            guard let encoder = command.makeBlitCommandEncoder() else { return false }
            for row in 0..<rows {
                encoder.copy(from: memory, sourceOffset: source + row * sourceStride,
                             to: scratch, destinationOffset: 0, size: rowBytes)
                encoder.copy(from: scratch, sourceOffset: 0, to: memory,
                             destinationOffset: destination + row * destinationStride, size: rowBytes)
            }
            encoder.endEncoding()
        } else {
            guard let encoder = command.makeComputeCommandEncoder() else { return false }
            var parameters = [UInt32(destination), UInt32(truncatingIfNeeded: destinationStride),
                              UInt32(rowBytes), UInt32(rows), color, UInt32(pixelBytes)]
            encoder.setComputePipelineState(fill)
            encoder.setBuffer(memory, offset: 0, index: 0)
            encoder.setBytes(&parameters, length: parameters.count * 4, index: 1)
            encoder.dispatchThreads(MTLSize(width: rowBytes * rows, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: fill.threadExecutionWidth, height: 1, depth: 1))
            encoder.endEncoding()
        }
        command.commit()
        command.waitUntilCompleted()
        // Do not replay a failed GPU command over potentially modified overlapping source data.
        precondition(command.status == .completed, "Metal rectangle failed: \(String(describing: command.error))")
        operations += 1
        return true
    }
}
