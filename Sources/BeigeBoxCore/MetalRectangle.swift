import Metal

/// Synchronous VRAM drawing. The emulation thread owns VRAM until the command finishes;
/// scanout continues drawing its separate immutable captures.
final class MetalRectangle {
    private let memory: MTLBuffer
    private let queue: MTLCommandQueue
    private let fill: MTLComputePipelineState
    private let scratch: MTLBuffer
    private let raster: MTLComputePipelineState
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

              kernel void rectangleRaster(device uchar *v [[buffer(0)]],
                                          constant uint *p [[buffer(1)]], uint2 i [[thread_position_in_grid]]) {
                  uint row = i.y, first = i.x * 4;
                  if (first >= p[2] || row >= p[3]) return;
                  uint address = p[0] + row * p[1] + first * p[4];
                  uint y = p[6] + row * p[7];
                  uint line = y & 7, bits = (line < 4 ? p[9] : p[10]) >> ((line & 3) * 8);
                  if (p[4] == 4 && (address & 15) == 0 && first + 3 < p[2] && p[17] == 0) {
                      uint4 x = p[5] + first + uint4(0, 1, 2, 3);
                      uint4 shifts = p[11] != 0 ? x & 7 : 7 - (x & 7);
                      bool4 fg = p[8] == 0 ? bool4(true) : ((uint4(bits) >> shifts) & 1) != 0;
                      device uint4 *pixels = (device uint4 *)(v + address);
                      *pixels = (*pixels & select(uint4(p[15]), uint4(p[14]), fg))
                                ^ select(uint4(p[21]), uint4(p[16]), fg);
                      return;
                  }
                  for (uint column = first; column < min(first + 4, p[2]); ++column) {
                      uint address = p[0] + row * p[1] + column * p[4];
                      uint x = p[5] + column;
                      bool fg = p[8] == 0 || ((bits >> (p[11] != 0 ? x & 7 : 7 - (x & 7))) & 1) != 0;
                      uint s = fg ? p[12] : p[13], old = 0;
                      if (p[4] == 4 && (address & 3) == 0) old = *((device uint *)(v + address));
                      else if (p[4] == 2 && (address & 1) == 0) old = *((device ushort *)(v + address));
                      else for (uint k = 0; k < p[4]; ++k) old |= uint(v[address + k]) << (k * 8);
                      if (p[17] == 1) return;
                      if (p[17] == 4 || p[17] == 5) {
                          bool equal = ((p[18] != 0 ? s : old) & p[20]) == (p[19] & p[20]);
                          if (p[17] == 5 ? equal : !equal) continue;
                      }
                      uint value = (old & (fg ? p[14] : p[15])) ^ (fg ? p[16] : p[21]);
                      if (p[4] == 4 && (address & 3) == 0) *((device uint *)(v + address)) = value;
                      else if (p[4] == 2 && (address & 1) == 0) *((device ushort *)(v + address)) = ushort(value);
                      else for (uint k = 0; k < p[4]; ++k) v[address + k] = uchar(value >> (k * 8));
                  }
              }
              """, options: nil),
              let function = library.makeFunction(name: "rectangleFill"),
              let fill = try? device.makeComputePipelineState(function: function),
              let rasterFunction = library.makeFunction(name: "rectangleRaster"),
              let raster = try? device.makeComputePipelineState(function: rasterFunction) else { return nil }
        self.memory = memory
        self.queue = queue
        self.fill = fill
        self.scratch = scratch
        self.raster = raster
    }

    /// Constant-colour and monochrome-pattern rectangles, including all sixteen mixes,
    /// write masks and colour comparisons. Disjoint destination pixels may run in parallel.
    func draw(_ op: ATIRage.Rectangle) -> Bool {
        guard !op.usesHost, !op.monoBlit, op.foregroundSource <= 1,
              op.monoPattern == nil || op.backgroundSource <= 1 else { return false }
        let firstColumn = max(0, op.xStep > 0 ? op.left - op.x : op.x - op.right)
        let lastColumn = min(op.width - 1, op.xStep > 0 ? op.right - op.x : op.x - op.left)
        let firstRow = max(0, op.yStep > 0 ? op.top - op.y : op.y - op.bottom)
        let lastRow = min(op.height - 1, op.yStep > 0 ? op.bottom - op.y : op.y - op.top)
        guard firstColumn <= lastColumn, firstRow <= lastRow else { return true }
        let columns = lastColumn - firstColumn + 1, rows = lastRow - firstRow + 1
        guard columns * rows * op.bytes >= 65536,
              rows == 1 || op.destinationPitch >= columns else { return false }
        let x = op.x + (op.xStep > 0 ? firstColumn : lastColumn) * op.xStep
        let y = op.y + firstRow * op.yStep
        let start = op.destination + (y * op.destinationPitch + x) * op.bytes
        let stride = op.yStep * op.destinationPitch * op.bytes
        let end = start + (rows - 1) * stride
        guard min(start, end) >= 0, max(start, end) <= memory.length - columns * op.bytes,
              let command = queue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder() else { return false }
        let pattern = op.monoPattern ?? 0
        let foreground = op.foregroundSource == 0 ? op.backgroundColor : op.foregroundColor
        let background = op.backgroundSource == 0 ? op.backgroundColor : op.foregroundColor
        // Constant sources reduce each masked mix to (destination & andMask) ^ xorMask.
        func masks(_ mix: UInt32, _ color: UInt32) -> (and: UInt32, xor: UInt32) {
            let truth = UInt32((UInt64(0x1248EDB7C963AF05) >> (min(mix, 15) * 4)) & 15)
            let zero = (truth & 1 != 0 ? ~color : 0) | (truth & 4 != 0 ? color : 0)
            let one = (truth & 2 != 0 ? ~color : 0) | (truth & 8 != 0 ? color : 0)
            return ((zero ^ one) | ~op.writeMask, zero & op.writeMask)
        }
        let foregroundMasks = masks(op.foregroundMix, foreground)
        let backgroundMasks = masks(op.backgroundMix, background)
        var parameters: [UInt32] = [UInt32(start), UInt32(truncatingIfNeeded: stride), UInt32(columns), UInt32(rows),
            UInt32(op.bytes), UInt32(x), UInt32(y), UInt32(truncatingIfNeeded: op.yStep),
            op.monoPattern == nil ? 0 : 1, UInt32(truncatingIfNeeded: pattern), UInt32(pattern >> 32),
            op.firstPixelAtLSB ? 1 : 0, foreground, background,
            foregroundMasks.and, backgroundMasks.and, foregroundMasks.xor, op.compareFunction,
            op.compareSource ? 1 : 0, op.compareColor, op.compareMask, backgroundMasks.xor]
        encoder.setComputePipelineState(raster)
        encoder.setBuffer(memory, offset: 0, index: 0)
        encoder.setBytes(&parameters, length: parameters.count * 4, index: 1)
        encoder.dispatchThreads(MTLSize(width: (columns + 3) / 4, height: rows, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: raster.threadExecutionWidth * 2, height: 2, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        precondition(command.status == .completed, "Metal raster failed: \(String(describing: command.error))")
        operations += 1
        return true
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
