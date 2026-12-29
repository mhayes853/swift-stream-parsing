import StreamParsingShims

// Skips a container whose sink answered `.skip` until its matching close (structural + string
// UTF-8/control checks only). Scalar loop is the fallback and oracle (`SkipBlockScanTests`).
// PROGRESSION.md, "The skip block scanner".
extension JSONParser {
  @inlinable
  @inline(never)
  mutating func consumeSkipRun<Sink: StreamParseSink & ~Copyable>(
    base: UnsafeRawPointer,
    from: Int,
    to: Int,
    into sink: inout Sink
  ) throws(JSONParsingError) -> Int {
    var i = from
    var state = self.state
    var depth = self.depth
    var containers = self.containers
    defer {
      self.state = state
      self.depth = depth
      self.containers = containers
    }
    if state != .skipping {
      guard let end = try self.resumeSkippedString(base: base, from: i, to: to, state: &state)
      else { return to }
      i = end
    }

    #if arch(arm64) || arch(x86_64)
      // Out of line so d8 saves don't hit byte-fed calls (-5.1% Twitter escaped discarding if
      // inlined); `blockKernelsAvailable` last so short chunks skip the load.
      if state == .skipping, i &+ 64 <= to, self.blockKernelsAvailable {
        // Branch-local copies avoid making the outer locals address-taken on byte-fed calls;
        // `defer` keeps throw state aligned with the scalar loop.
        var blockState = state
        var blockDepth = depth
        var blockContainers = containers
        defer {
          state = blockState
          depth = blockDepth
          containers = blockContainers
        }
        i = try self.consumeSkipBlocks(
          base: base, from: i, to: to, state: &blockState, depth: &blockDepth,
          containers: &blockContainers, into: &sink
        )
        if blockState.isStructural { return i }
        if blockState != .skipping {
          guard
            let end = try self.resumeSkippedString(
              base: base, from: i, to: to, state: &blockState
            )
          else { return to }
          i = end
        }
      }
    #endif

    while i < to {
      let scanned = streamWhitespaceEndByte(base: base, from: i, to: to)
      i = scanned.end
      if i == to { break }
      let byte = scanned.byte
      let at = i
      i &+= 1
      switch byte {
      case .asciiObjectStart:
        guard depth < Self.maximumDepth else {
          try Self.fail(.depthExceeded, byteOffset: self.consumedByteCount &+ at)
        }
        Self.pushContainer(object: true, depth: &depth, containers: &containers)
      case .asciiArrayStart:
        guard depth < Self.maximumDepth else {
          try Self.fail(.depthExceeded, byteOffset: self.consumedByteCount &+ at)
        }
        Self.pushContainer(object: false, depth: &depth, containers: &containers)
      case .asciiObjectEnd:
        guard Self.topIsObject(depth: depth, containers: containers) else {
          try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
        }
        if depth &- 1 == self.skipEndDepth {
          // Record before updating depth/state so a sink rejection leaves the same state as the
          // structural run.
          try self.record(.endObject, start: at, length: 1, end: i, base: base, into: &sink)
          depth &-= 1
          state = depth == 0 ? .done : .afterValue
          return i
        }
        depth &-= 1
      case .asciiArrayEnd:
        guard depth > 0, !Self.topIsObject(depth: depth, containers: containers) else {
          try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
        }
        if depth &- 1 == self.skipEndDepth {
          try self.record(.endArray, start: at, length: 1, end: i, base: base, into: &sink)
          depth &-= 1
          state = depth == 0 ? .done : .afterValue
          return i
        }
        depth &-= 1
      case .asciiQuote:
        guard let end = try self.skipStringBody(base: base, from: i, to: to, state: &state) else {
          return to
        }
        i = end
      case .asciiComma, .asciiColon:
        break
      case .asciiDash, .asciiDot, .asciiPlus, .asciiUpperE, .asciiZero ... .asciiNine:
        // Includes `.`, `+`, `E` because a chunk-cut skipped number can resume on any of them.
        i = streamNumberRunEnd(base: base, from: at, to: to)
      case .asciiLowerA ... .asciiLowerZ:
        break
      default:
        try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
      }
    }
    return to
  }

  #if arch(arm64) || arch(x86_64)
    // MARK: - The block path

    // By value, not `inout`: taking `validateFrom`'s address spills it for the whole block loop.
    @inlinable
    @inline(__always)
    mutating func settleValidation(
      base: UnsafeRawPointer, from: Int, to: Int
    ) throws(JSONParsingError) -> Int {
      if from >= 0 {
        try self.validateNonASCIIRun(base: base, from: from, to: to, reportAt: nil)
      }
      return -1
    }

    @inlinable
    @inline(never)
    mutating func consumeSkipBlocks<Sink: StreamParseSink & ~Copyable>(
      base: UnsafeRawPointer,
      from: Int,
      to: Int,
      state: inout State,
      depth: inout Int,
      containers: inout UInt64,
      into sink: inout Sink
    ) throws(JSONParsingError) -> Int {
      let skipEnd = Int(self.skipEndDepth)
      #if arch(x86_64)
        // Loop runs in C (`AVX2.c`) to avoid a per-block call; UTF-8 is validated in the same pass.
        var walk = stream_parsing_skip_state(
          position: from, depth: depth, containers: containers, in_string: 0, ends_odd: 0
        )
        let atBracket = stream_parsing_skip_blocks_avx2(
          base.assumingMemoryBound(to: UInt8.self), to, skipEnd, &walk
        )
        depth = walk.depth
        containers = walk.containers
        var p = walk.position
        let inStringCarry = walk.in_string
        let endsOddCarry = walk.ends_odd
        if atBracket != 0 {
          let byte = base.load(fromByteOffset: p, as: UInt8.self)
          let isObject = byte & 0x20 != 0
          guard byte & 0x02 == 0 else {
            try Self.fail(.depthExceeded, byteOffset: self.consumedByteCount &+ p)
          }
          guard depth > 0, isObject == Self.topIsObject(depth: depth, containers: containers) else {
            try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ p)
          }
          try self.record(
            isObject ? .endObject : .endArray,
            start: p, length: 1, end: p &+ 1, base: base, into: &sink
          )
          depth &-= 1
          state = depth == 0 ? .done : .afterValue
          return p &+ 1
        }
      #else
        // Carries describe `p`; updated only after a block passes so scalar fallback starts clean.
        var inStringCarry: UInt64 = 0
        var endsOddCarry: UInt64 = 0
        // Deferred UTF-8 range start (-1 when none); settled at the next all-ASCII block.
        var validateFrom = -1
        var p = from
        while p &+ 64 <= to {
          let classes = stream_parsing_classify_skip_block(
            base.advanced(by: p).assumingMemoryBound(to: UInt8.self), inStringCarry, endsOddCarry
          )
          if classes.needs_scalar != 0 { break }

          if classes.non_ascii != 0 {
            if validateFrom < 0 { validateFrom = p }
          } else {
            validateFrom = try self.settleValidation(base: base, from: validateFrom, to: p)
          }

          var brackets = classes.brackets
          while brackets != 0 {
            let at = p &+ brackets.trailingZeroBitCount
            brackets &= brackets &- 1
            // Bit 1 = opener, bit 5 = brace; one cached load beats two extra movemasks.
            let byte = base.load(fromByteOffset: at, as: UInt8.self)
            let isObject = byte & 0x20 != 0
            if byte & 0x02 != 0 {
              guard depth < Self.maximumDepth else {
                validateFrom = try self.settleValidation(base: base, from: validateFrom, to: at)
                try Self.fail(.depthExceeded, byteOffset: self.consumedByteCount &+ at)
              }
              Self.pushContainer(object: isObject, depth: &depth, containers: &containers)
            } else {
              guard depth > 0, isObject == Self.topIsObject(depth: depth, containers: containers)
              else {
                // Settle earlier UTF-8 errors first so error offsets match byte-fed parsing.
                validateFrom = try self.settleValidation(base: base, from: validateFrom, to: at)
                try Self.fail(.unexpectedToken, byteOffset: self.consumedByteCount &+ at)
              }
              if depth &- 1 == skipEnd {
                validateFrom = try self.settleValidation(base: base, from: validateFrom, to: at)
                try self.record(
                  isObject ? .endObject : .endArray,
                  start: at, length: 1, end: at &+ 1, base: base, into: &sink
                )
                depth &-= 1
                state = depth == 0 ? .done : .afterValue
                return at &+ 1
              }
              depth &-= 1
            }
          }

          inStringCarry = classes.in_string
          endsOddCarry = classes.ends_odd
          p &+= 64
        }
      #endif

      if endsOddCarry != 0 {
        state = .skippingEscape
      } else if inStringCarry != 0 {
        state = .skippingString
        // Back up before any straddling UTF-8 lead for both scalar resume and deferred validation.
        p = try self.trimmingIncompleteUTF8(base: base, from: from, to: p)
      }
      #if arch(arm64)
        validateFrom = try self.settleValidation(base: base, from: validateFrom, to: p)
      #endif
      return p
    }
  #endif

  @inlinable
  @inline(__always)
  mutating func resumeSkippedString(
    base: UnsafeRawPointer, from: Int, to: Int, state: inout State
  ) throws(JSONParsingError) -> Int? {
    var i = from
    if state == .skippingEscape {
      guard i < to else { return nil }
      // Reject raw control bytes even in skipped escapes; leave non-ASCII selectors for UTF-8
      // validation in `skipStringBody`.
      let selector = base.load(fromByteOffset: i, as: UInt8.self)
      guard selector >= .asciiSpace else {
        try Self.fail(.unterminatedString, byteOffset: self.consumedByteCount &+ i)
      }
      if selector < .utf8ContinuationFloor { i &+= 1 }
      state = .skippingString
    }
    guard let end = try self.skipStringBody(base: base, from: i, to: to, state: &state) else {
      return nil
    }
    state = .skipping
    return end
  }

  @inlinable
  mutating func skipStringBody(
    base: UnsafeRawPointer, from: Int, to: Int, state: inout State
  ) throws(JSONParsingError) -> Int? {
    var i = from
    while true {
      let run = streamStringRun(base: base, from: i, to: to)
      if run.end > i {
        let emitEnd =
          run.end == to ? try self.trimmingIncompleteUTF8(base: base, from: i, to: run.end) : run.end
        if emitEnd > i {
          try self.validateUTF8IfNeeded(
            base: base, from: i, to: emitEnd, containsNonASCII: run.containsNonASCII, reportAt: nil
          )
        }
        if emitEnd < run.end {
          try self.holdPendingUTF8(base: base, from: emitEnd, to: run.end)
        }
        i = run.end
      }
      guard i < to else {
        state = .skippingString
        return nil
      }
      let byte = base.load(fromByteOffset: i, as: UInt8.self)
      let byteAt = i
      i &+= 1
      if byte == .asciiQuote {
        return i
      } else if byte == .asciiBackslash {
        guard i < to else {
          state = .skippingEscape
          return nil
        }
        // Match `resumeSkippedString`'s selector handling.
        let selector = base.load(fromByteOffset: i, as: UInt8.self)
        guard selector >= .asciiSpace else {
          throw self.error(.unterminatedString, at: i)
        }
        if selector < .utf8ContinuationFloor { i &+= 1 }
      } else {
        throw self.error(.unterminatedString, at: byteAt)
      }
    }
  }
}
