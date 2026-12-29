#if arch(arm64) || arch(x86_64)
  import StreamParsingShims

  // Mirrors `consumeStructural` over 64-byte classifier masks; keep arms in sync. Unsettled blocks
  // return to the scalar loop. PROGRESSION.md, "The structural block walk".
  extension JSONParser {
    // Mask helpers spelled per arch: x86-64 avoids variable shifts (which claim `rcx` with no
    // spare register) by deriving words from the lowest set bit.

    // Bits `0...bit` (`bit` is lowest set in `mask`).
    @inlinable
    @_transparent
    static func throughLowest(_ mask: UInt64, bit: Int) -> UInt64 {
      #if arch(x86_64)
        return mask ^ (mask &- 1)
      #else
        return ((UInt64(1) &<< UInt64(bit)) &<< 1) &- 1
      #endif
    }

    // Bits `0..<bit`.
    @inlinable
    @_transparent
    static func belowLowest(_ mask: UInt64, bit: Int) -> UInt64 {
      #if arch(x86_64)
        return ~mask & (mask &- 1)
      #else
        return (UInt64(1) &<< UInt64(bit)) &- 1
      #endif
    }

    // Bits from `bit + count` up. On arm64 `bit + count < 64`; on x86-64 overflow yields 0, ending
    // the block so end-of-block boundary checks can be omitted.
    @inlinable
    @_transparent
    static func fromLowest(_ mask: UInt64, bit: Int, plus count: UInt64) -> UInt64 {
      #if arch(x86_64)
        return 0 &- ((mask & (0 &- mask)) &<< count)
      #else
        return UInt64.max &<< (UInt64(bit) &+ count)
      #endif
    }

    // Out of line so the classifier's vector constants don't add a d8 save/restore to
    // `consumeStructuralRun`'s prologue.
    @inlinable
    @inline(never)
    mutating func consumeStructuralBlocks<Sink: StreamParseSink & ~Copyable>(
      base: UnsafeRawPointer,
      from: Int,
      to: Int,
      state: inout State,
      depth: inout Int,
      containers: inout UInt64,
      into sink: inout Sink
    ) throws(JSONParsingError) -> Int {
      var p = from
      // Re-anchors after tokens past the block so carries stay 0; a fixed grid classifies every
      // long string's interior (LLM -20%).
      outer: while p &+ 64 <= to {
        let classes = stream_parsing_classify_structural_block(
          base.advanced(by: p).assumingMemoryBound(to: UInt8.self), 0, 0
        )
        // Bail at block start so error offsets match the scalar loop.
        if classes.needs_scalar != 0 { return p }
        if classes.ladder_block != 0 { return p }
        let containsNonASCII = classes.non_ascii != 0
        var mask = classes.starts

        while mask != 0 {
          let bit = mask.trailingZeroBitCount
          let at = p &+ bit
          let byte = base.load(fromByteOffset: at, as: UInt8.self)
          let raw = state.rawValue

          if byte == .asciiQuote, raw <= State.firstKey.rawValue,
            raw != State.afterValue.rawValue
          {
            let consumed = Self.throughLowest(mask, bit: bit)
            let closers = classes.quote & ~consumed
            // Scanned here: handing back re-classified the block per string (Qwen workspace -26%).
            guard closers != 0 else {
              let run = streamStringRun(base: base, from: at &+ 1, to: to)
              let closed =
                run.end < to && base.load(fromByteOffset: run.end, as: UInt8.self) == .asciiQuote
              if raw <= State.firstValue.rawValue {
                self.isKeyToken = false
                guard closed else {
                  if run.end < to {
                    let next = try self.consumeEscapedStringInRun(
                      base: base, quoteAt: at, from: at &+ 1, to: to, run: run, into: &sink
                    )
                    state = self.state
                    if !state.isStructural { return next }
                    if next &- p >= 64 {
                      p = next
                      continue outer
                    }
                    mask &= UInt64.max &<< UInt64(next &- p)
                    continue
                  }
                  self.stringBeginPending = true
                  state = .inString
                  return at &+ 1
                }
                do throws(JSONParsingError) {
                  try self.validateUTF8IfNeeded(
                    base: base, from: at &+ 1, to: run.end,
                    containsNonASCII: run.containsNonASCII, reportAt: nil
                  )
                } catch {
                  try self.record(
                    .stringBegin, start: at, length: 1, end: at &+ 1, base: base, into: &sink
                  )
                  try Self.fail(error)
                }
                try self.record(
                  .string, start: at &+ 1, length: run.end &- at &- 1, end: run.end &+ 1,
                  base: base, into: &sink
                )
                state = .afterValue
              } else {
                guard closed else {
                  self.isKeyToken = true
                  self.bufferCount = 0
                  self.keyContainsNonASCII = false
                  state = .inKey
                  return at &+ 1
                }
                try self.emitKeyInPlace(
                  base: base, from: at &+ 1, to: run.end, containsNonASCII: run.containsNonASCII,
                  into: &sink
                )
                state = .afterKey
              }
              if run.end &+ 1 &- p >= 64 {
                p = run.end &+ 1
                continue outer
              }
              mask &= UInt64.max &<< UInt64(run.end &+ 1 &- p)
              continue
            }
            let closeBit = closers.trailingZeroBitCount
            let closeAt = p &+ closeBit
            let escapes =
              classes.backslash & ~consumed & Self.belowLowest(closers, bit: closeBit)

            if escapes != 0 {
              guard raw <= State.firstValue.rawValue else { return at }
              self.isKeyToken = false
              let run = streamStringRun(base: base, from: at &+ 1, to: to)
              let next = try self.consumeEscapedStringInRun(
                base: base, quoteAt: at, from: at &+ 1, to: to, run: run, into: &sink
              )
              state = self.state
              if !state.isStructural { return next }
              if next &- p >= 64 {
                p = next
                continue outer
              }
              mask &= UInt64.max &<< UInt64(next &- p)
              continue
            }

            if raw <= State.firstValue.rawValue {
              self.isKeyToken = false
              do throws(JSONParsingError) {
                try self.validateUTF8IfNeeded(
                  base: base, from: at &+ 1, to: closeAt, containsNonASCII: containsNonASCII,
                  reportAt: nil
                )
              } catch {
                // `stringBegin` precedes the error on the call-per-event path; keep that order.
                try self.record(
                  .stringBegin, start: at, length: 1, end: at &+ 1, base: base, into: &sink
                )
                try Self.fail(error)
              }
              try self.record(
                .string, start: at &+ 1, length: closeAt &- at &- 1, end: closeAt &+ 1,
                base: base, into: &sink
              )
              state = .afterValue
            } else {
              try self.emitKeyInPlace(
                base: base, from: at &+ 1, to: closeAt, containsNonASCII: containsNonASCII,
                into: &sink
              )
              // Fuse an adjacent `:` with the key to skip a mask-loop trip; `closeBit != 63` keeps
              // the load in block.
              if closeBit != 63,
                base.load(fromByteOffset: closeAt &+ 1, as: UInt8.self) == .asciiColon
              {
                state = .value
                #if !arch(x86_64)
                  if closeBit == 62 {
                    p = closeAt &+ 2
                    continue outer
                  }
                #endif
                mask &= Self.fromLowest(closers, bit: closeBit, plus: 2)
                continue
              }
              state = .afterKey
            }
            #if !arch(x86_64)
              if closeBit == 63 {
                p = closeAt &+ 1
                continue outer
              }
            #endif
            mask &= Self.fromLowest(closers, bit: closeBit, plus: 1)
            continue
          }

          if raw <= State.firstValue.rawValue {
            switch byte {
            case .asciiObjectStart:
              let disposition = try self.recordContainerOpen(
                object: true, end: at &+ 1, into: &sink
              )
              guard depth < Self.maximumDepth else {
                try Self.fail(.depthExceeded, byteOffset: self.consumedByteCount &+ at)
              }
              Self.pushContainer(object: true, depth: &depth, containers: &containers)
              // Skipping in place lost where subtrees outlive the block. PROGRESSION.md,
              // "Skipping a subtree inside the block walk (built, measured, rejected)".
              if disposition != .stream {
                self.skipEndDepth = UInt8(truncatingIfNeeded: depth &- 1)
                state = .skipping
                return at &+ 1
              }
              state = .firstKey
            case .asciiArrayStart:
              let disposition = try self.recordContainerOpen(
                object: false, end: at &+ 1, into: &sink
              )
              guard depth < Self.maximumDepth else {
                try Self.fail(.depthExceeded, byteOffset: self.consumedByteCount &+ at)
              }
              Self.pushContainer(object: false, depth: &depth, containers: &containers)
              if disposition != .stream {
                self.skipEndDepth = UInt8(truncatingIfNeeded: depth &- 1)
                state = .skipping
                return at &+ 1
              }
              state = .firstValue
            case .asciiArrayEnd:
              guard state == .firstValue, !Self.topIsObject(depth: depth, containers: containers)
              else {
                try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
              }
              try self.record(
                .endArray, start: at, length: 1, end: at &+ 1, base: base, into: &sink
              )
              depth &-= 1
              if depth == 0 {
                state = .done
                return at &+ 1
              }
              state = .afterValue
            case .asciiLowerT:
              guard to &- at >= 4,
                UInt32(littleEndian: base.loadUnaligned(fromByteOffset: at, as: UInt32.self))
                  == 0x6575_7274
              else { return at }
              try self.record(
                .boolean, start: at, length: 4, end: at &+ 4, extra: 1, base: base, into: &sink
              )
              state = .afterValue
              if bit &+ 4 >= 64 {
                p = at &+ 4
                continue outer
              }
              mask &= Self.fromLowest(mask, bit: bit, plus: 4)
              continue
            case .asciiLowerF:
              guard to &- at >= 5,
                UInt32(littleEndian: base.loadUnaligned(fromByteOffset: at &+ 1, as: UInt32.self))
                  == 0x6573_6c61
              else { return at }
              try self.record(
                .boolean, start: at, length: 5, end: at &+ 5, base: base, into: &sink
              )
              state = .afterValue
              if bit &+ 5 >= 64 {
                p = at &+ 5
                continue outer
              }
              mask &= Self.fromLowest(mask, bit: bit, plus: 5)
              continue
            case .asciiLowerN:
              guard to &- at >= 4,
                UInt32(littleEndian: base.loadUnaligned(fromByteOffset: at, as: UInt32.self))
                  == 0x6c6c_756e
              else { return at }
              try self.record(.null, start: at, length: 4, end: at &+ 4, base: base, into: &sink)
              state = .afterValue
              if bit &+ 4 >= 64 {
                p = at &+ 4
                continue outer
              }
              mask &= Self.fromLowest(mask, bit: bit, plus: 4)
              continue
            case .asciiDash, .asciiZero ... .asciiNine:
              let ends = classes.scalar_end & Self.fromLowest(mask, bit: bit, plus: 0)
              var end = p &+ ends.trailingZeroBitCount
              if ends == 0 {
                end = streamNumberRunEnd(base: base, from: end, to: to)
                guard end < to else {
                  self.resetNumber()
                  state = .number
                  return at
                }
              }
              // Single emit site (`emitNumber` is forced inline; a second copy added 118 insns).
              // Malformed numbers bail to the scalar loop so errors report at the offending byte.
              do throws(JSONParsingError) {
                try self.emitNumber(base: base, from: at, to: end, into: &sink, reportAt: end)
              } catch {
                guard case .invalidNumber = error.reason else { throw error }
                return at
              }
              state = .afterValue
              if depth > 0, end &+ 1 < to,
                base.load(fromByteOffset: end, as: UInt8.self) == .asciiComma,
                !Self.topIsObject(depth: depth, containers: containers)
              {
                let resume = try self.fuseNumberRun(base: base, comma: end, to: to, into: &sink)
                guard resume >= 0 else {
                  state = .number
                  return ~resume
                }
                if resume &- p >= 64 {
                  p = resume
                  continue outer
                }
                mask &= UInt64.max &<< UInt64(resume &- p)
                continue
              }
              if end &- p >= 64 {
                p = end
                continue outer
              }
              mask &= Self.fromLowest(ends, bit: end &- p, plus: 0)
              continue
            default:
              try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
            }

          } else if raw == State.afterValue.rawValue {
            switch byte {
            case .asciiComma:
              guard depth > 0 else {
                try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
              }
              state = Self.topIsObject(depth: depth, containers: containers) ? .key : .value
            case .asciiArrayEnd:
              guard depth > 0, !Self.topIsObject(depth: depth, containers: containers) else {
                try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
              }
              try self.record(
                .endArray, start: at, length: 1, end: at &+ 1, base: base, into: &sink
              )
              depth &-= 1
              if depth == 0 {
                state = .done
                return at &+ 1
              }
              state = .afterValue
            case .asciiObjectEnd:
              guard Self.topIsObject(depth: depth, containers: containers) else {
                try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
              }
              try self.record(
                .endObject, start: at, length: 1, end: at &+ 1, base: base, into: &sink
              )
              depth &-= 1
              if depth == 0 {
                state = .done
                return at &+ 1
              }
              state = .afterValue
            default:
              try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
            }

          } else if raw <= State.firstKey.rawValue {
            switch byte {
            case .asciiObjectEnd:
              guard state == .firstKey, Self.topIsObject(depth: depth, containers: containers)
              else {
                try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
              }
              try self.record(
                .endObject, start: at, length: 1, end: at &+ 1, base: base, into: &sink
              )
              depth &-= 1
              if depth == 0 {
                state = .done
                return at &+ 1
              }
              state = .afterValue
            default:
              try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
            }

          } else if raw == State.afterKey.rawValue {
            guard byte == .asciiColon else {
              try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
            }
            state = .value
          } else if raw == State.done.rawValue {
            try Self.fail(.trailingContent, byteOffset: self.consumedByteCount &+ at)
          } else {
            try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
          }
          mask &= mask &- 1
        }

        p &+= 64
      }
      return p
    }
  }
#endif
