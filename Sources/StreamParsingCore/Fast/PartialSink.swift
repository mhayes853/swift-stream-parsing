// Borrows its schema so push/pop avoid ARC; sound because every frame's schema is owned by
// `rootSchema`, its parent's table/`children`, or `ignoredStreamSchema`. PROGRESSION.md,
// "Routing: frames borrow their schema".
@usableFromInline
struct BorrowedFrame {
  @usableFromInline var storage: UnsafeMutableRawPointer
  @usableFromInline unowned(unsafe) var schema: StreamSchema
  @usableFromInline var pendingField: Int32
  // Copied from `schema.routeBits` into the 24-byte frame's padding so scalars avoid chasing cold metadata.
  @usableFromInline var routeBits: UInt32

  @usableFromInline var leafRoute: _StreamLeafRoute { StreamRouteBits.leafRoute(self.routeBits) }
  @usableFromInline var elementKind: StreamFieldKind { StreamRouteBits.elementKind(self.routeBits) }
  @usableFromInline var elementOptional: Bool { StreamRouteBits.elementOptional(self.routeBits) }

  @usableFromInline
  init(storage: UnsafeMutableRawPointer, schema: StreamSchema) {
    self.storage = storage
    self.schema = schema
    self.pendingField = -1
    self.routeBits = 0
  }

  // Avoids forming a retained reference.
  @usableFromInline
  @inline(__always)
  init(storage: UnsafeMutableRawPointer, schemaBits: UnsafeRawPointer) {
    self.storage = storage
    self.schema = unsafeBitCast(schemaBits, to: StreamSchema.self)
    self.pendingField = -1
    self.routeBits = 0
  }

  // Plain load; `Unmanaged.passUnretained` on `unowned(unsafe)` first forms a retained reference.
  @usableFromInline
  @inline(__always)
  var schemaBits: UnsafeRawPointer { unsafeBitCast(self.schema, to: UnsafeRawPointer.self) }

  // Borrows stored closures inside the guaranteed-ref scope instead of copying/retaining them.
  @usableFromInline
  @inline(__always)
  func withSchema<R>(_ body: (StreamSchema) -> R) -> R {
    Unmanaged<StreamSchema>.fromOpaque(self.schemaBits)._withUnsafeGuaranteedRef(body)
  }
}

// File-scope on purpose: nested in a generic `PartialSink`, `scalarTarget = nil` lowered to a
// value-witness destroy (-20-30% on string elements).
@usableFromInline
struct ScalarTarget {
  var storage: UnsafeMutableRawPointer
  // Raw bits, not strong/`unowned(unsafe)`: strong made `= nil` a witness destroy, `unowned(unsafe)`
  // cost 4-5% byte-fed. `rootSchema` owns the graph.
  var schemaBits: UnsafeRawPointer
  var field: Int32

  @inline(__always)
  func withSchema<R>(_ body: (StreamSchema) -> R) -> R {
    Unmanaged<StreamSchema>.fromOpaque(self.schemaBits)._withUnsafeGuaranteedRef(body)
  }
  // When non-nil, `storage` is the member address except for `.custom`/`.container` (`tableTarget`).
  var entry: UnsafePointer<StreamFieldEntry>?
}

// `frameByteOffset` compares pointer differences on close instead of dividing by the 24-byte stride.
@usableFromInline
struct DynamicContainerRecord {
  @usableFromInline var destination: UnsafeMutableRawPointer
  @usableFromInline var cell: UnsafeMutableRawPointer
  // Restored on close so nested containers don't force uniqueness checks on outer elements; cleared on unseal.
  @usableFromInline var savedKnownUniqueTail: UInt
  @usableFromInline var frameByteOffset: Int32
  @usableFromInline var isArray: Bool

  @usableFromInline
  init(
    destination: UnsafeMutableRawPointer,
    cell: UnsafeMutableRawPointer,
    savedKnownUniqueTail: UInt,
    frameByteOffset: Int32,
    isArray: Bool
  ) {
    self.destination = destination
    self.cell = cell
    self.savedKnownUniqueTail = savedKnownUniqueTail
    self.frameByteOffset = frameByteOffset
    self.isArray = isArray
  }
}

// Non-generic on purpose: a phantom root type parameter cost ~30% in metadata accessors. Frames
// stay valid across appends and snapshots because containers hold their open element at a fixed offset.

/// A ``StreamParseSink`` that writes the tokens it receives into a value, routed by a
/// ``StreamSchema``.
///
/// ``PartialsStream`` owns one. Build your own to parse into a value without the stream around it,
/// feeding it from a ``JSONParser``.
public struct PartialSink: ~Copyable, StreamParseSink {
  public private(set) var streamFailure: StreamSinkFailure?

  @usableFromInline var root: UnsafeMutableRawPointer
  @usableFromInline var rootSchema: StreamSchema
  @usableFromInline var started = false
  // Cached top frame's `routeBits` so scalar entries avoid loading the top frame first.
  @usableFromInline var activeRouteBits: UInt32 = 0
  @usableFromInline var activeLeafRoute: _StreamLeafRoute {
    StreamRouteBits.leafRoute(self.activeRouteBits)
  }
  @usableFromInline var activeElementKindBits: UInt32 {
    self.activeRouteBits & StreamRouteBits.elementKindMask
  }
  @usableFromInline var pendingDictionaryStorage: UnsafeMutableRawPointer?

  // Address of a `StreamArray` tail proved unique during this parse call; must be cleared by
  // `commit()`, `reset()`, and `onFieldRecognized` before any caller can copy the destination.
  @usableFromInline var knownUniqueTail: UInt = PartialSink.noKnownUniqueTail

  // Sentinel: never a valid object pointer and distinct from nil (`0`).
  @usableFromInline static var noKnownUniqueTail: UInt { 1 }

  // Fixed allocation avoids `Array` uniqueness/bounds checks per key; `frameEnd` is stored instead
  // of a count to avoid a 24-byte `madd` on every entry point.
  @usableFromInline let frames: UnsafeMutablePointer<BorrowedFrame>
  @usableFromInline var frameEnd: UnsafeMutablePointer<BorrowedFrame>

  // Depth overflows past the first (which pushes `ignoredFrame` into the extra overflow slot so
  // unchecked `key`/scalar paths don't write into the parent).
  @usableFromInline var droppedFrameCount = 0

  // Cap + 1 because the parser checks depth after notifying the sink.
  @usableFromInline
  static var frameCapacity: Int { JSONParser.maximumDepth + 1 }

  @usableFromInline
  var frameCount: Int { self.frames.distance(to: self.frameEnd) }

  // One extra slot for `ignoredFrame` on overflow.
  @usableFromInline
  static var overflowCapacity: Int { Self.frameCapacity + 1 }

  /// Creates a sink that writes into the value at `root`, routing tokens by `schema`.
  ///
  /// - Parameters:
  ///   - root: The address of an initialized value of the type `schema` describes. The sink does not
  ///     check that the two agree, and the value must stay at this address for the sink's lifetime.
  ///   - schema: How tokens are routed into the value.
  ///   - validatedUTF8: Whether every string span the sink receives is well-formed UTF-8 on its
  ///     own, as ``JSONParser`` guarantees. Destinations may then skip validating it, so pass
  ///     `true` only for a producer that does: a `String` built from bytes that are not UTF-8
  ///     breaks its invariants.
  public init(root: UnsafeMutableRawPointer, schema: StreamSchema, validatedUTF8: Bool = false) {
    self.root = root
    self.rootSchema = schema
    self.frames = .allocate(capacity: Self.overflowCapacity)
    self.frameEnd = self.frames
    self.stringFlags = validatedUTF8 ? .validatedUTF8 : []
  }

  deinit {
    if self.dynamicState != 0 {
      Self.destroyDynamicState(self.dynamicStorage, state: self.dynamicState)
    }
    if let base = self.dynamicStorage { Self.deallocateDynamicStorage(base) }
    self.frames.deinitialize(count: self.frameCount)
    self.frames.deallocate()
  }

  /// Rewinds the sink to its freshly initialized state while keeping the frame allocation.
  ///
  /// The root pointer and schema stay: a reused sink writes the next document into the same
  /// slot the stream re-initializes. Legal in any state, including mid-document and after a
  /// recorded failure.
  public mutating func reset() {
    self.streamFailure = nil
    self.started = false
    self.activeRouteBits = 0
    self.pendingDictionaryStorage = nil
    if self.dynamicState != 0 {
      Self.destroyDynamicState(self.dynamicStorage, state: self.dynamicState)
      self.dynamicState = 0
    }
    self.frames.deinitialize(count: self.frameCount)
    self.frameEnd = self.frames
    self.droppedFrameCount = 0
    self.completedValues.removeAll(keepingCapacity: true)
    self.scalarTarget = nil
    self.homogeneousStringStorage = nil
    self.stringResultRaw = 0
    self.knownUniqueTail = Self.noKnownUniqueTail
  }

  /// Marks the end of a parse call. The sink forgets the storage it proved unique during the call,
  /// so a copy of the destination taken after this is never written into.
  ///
  /// A `StreamValue` container or string still open is written back into its value here, so the
  /// destination reads whole between calls.
  // `@inlinable` so byte-fed commits avoid a cross-module call on every byte.
  @inlinable
  public mutating func commit() {
    self.knownUniqueTail = Self.noKnownUniqueTail
    if _slowPath(self.dynamicState > 0) { self.sealDynamicState() }
  }

  // MARK: Frame stack

  @usableFromInline
  var topFrame: UnsafeMutablePointer<BorrowedFrame>? {
    self.frameEnd != self.frames ? self.frameEnd - 1 : nil
  }

  @usableFromInline
  mutating func pushFrame(_ initialFrame: BorrowedFrame) {
    // `<`, not `!=`: once the overflow slot is occupied, `frameEnd` sits past `frameCapacity`.
    guard self.frameEnd < self.frames + Self.frameCapacity else {
      self.pushOverflowFrame()
      return
    }
    var frame = initialFrame
    if frame.withSchema({ $0.completedValue != nil }) {
      frame = self.openCompletedValue(frame)
    }
    frame.routeBits = frame.schema.routeBits
    if frame.leafRoute.usesFrameElementIndex {
      // Reuses `pendingField` as the fixed-array element cursor to keep the frame 24 bytes.
      frame.pendingField = 0
    }
    self.frameEnd.initialize(to: frame)
    self.frameEnd += 1
    self.activeRouteBits = frame.routeBits
  }

  @usableFromInline
  @inline(never)
  mutating func pushOverflowFrame() {
    self.recordFailure(.depthExceeded)
    guard self.frameEnd < self.frames + Self.overflowCapacity else {
      self.droppedFrameCount &+= 1
      return
    }
    var frame = self.ignoredFrame
    frame.routeBits = frame.schema.routeBits
    self.frameEnd.initialize(to: frame)
    self.frameEnd += 1
    self.activeRouteBits = frame.routeBits
  }

  @usableFromInline
  mutating func popFrame() {
    guard self.droppedFrameCount == 0 else {
      self.droppedFrameCount &-= 1
      return
    }
    guard self.frameEnd != self.frames else { return }
    if !self.completedValues.isEmpty { self.finishCompletedValues() }
    self.frameEnd -= 1
    self.frameEnd.deinitialize(count: 1)
    self.activeRouteBits = self.frameEnd == self.frames
      ? 0
      : (self.frameEnd - 1).pointee.routeBits
  }

  // Outlined so ordinary push/pop do not carry conversion ownership and stack bookkeeping.
  @inline(never)
  private mutating func openCompletedValue(_ initialFrame: BorrowedFrame) -> BorrowedFrame {
    var frame = initialFrame
    while let hooks = frame.schema.completedValue {
      self.completedValues.append(
        _StreamPendingCompletedValue(depth: self.frameCount + 1, storage: frame.storage, hooks: hooks)
      )
      frame = BorrowedFrame(storage: hooks.begin(frame.storage), schema: hooks.source)
    }
    return frame
  }

  @inline(never)
  private mutating func finishCompletedValues() {
    while self.completedValues.last?.depth == self.frameCount {
      let completed = self.completedValues.removeLast()
      if self.streamFailure == nil {
        let result = completed.hooks.finish(completed.storage)
        if result != .applied { self.recordFailure(Self.failureReason(for: result)) }
      }
    }
  }

  // MARK: Containers

  public mutating func beginObject() -> StreamContainerDisposition {
    if _slowPath(
      self.activeLeafRoute == .arrayStreamValue || self.activeLeafRoute == .dictionaryStreamValue
    ) {
      return self.openNestedDynamicContainer(shape: .object)
    }
    return self.enterContainer(shape: .object)
  }

  public mutating func beginArray() -> StreamContainerDisposition {
    switch self.activeLeafRoute {
    case .arraySIMD2Double:
      if self.openSIMDDoubleElementIfReady(SIMD2<Double>.self, lanes: .simd2Double) {
        return .stream
      }
      return self.openKnownSIMDDoubleElement(.arraySIMD2Double)
    case .arraySIMD3Double:
      if self.openSIMDDoubleElementIfReady(SIMD3<Double>.self, lanes: .simd3Double) {
        return .stream
      }
      return self.openKnownSIMDDoubleElement(.arraySIMD3Double)
    case .arraySIMD4Double:
      if self.openSIMDDoubleElementIfReady(SIMD4<Double>.self, lanes: .simd4Double) {
        return .stream
      }
      return self.openKnownSIMDDoubleElement(.arraySIMD4Double)
    case .arrayOptionalSIMD2Double, .arrayOptionalSIMD3Double, .arrayOptionalSIMD4Double:
      return self.openKnownSIMDDoubleElement(self.activeLeafRoute)
    case .arrayStreamValue, .dictionaryStreamValue:
      return self.openNestedDynamicContainer(shape: .array)
    default:
      break
    }
    return self.enterContainer(shape: .array)
  }

  // Uses `elementSchemaBits` directly to avoid the global SIMD schema's lazy accessor.
  @inline(__always)
  private mutating func openSIMDDoubleElementIfReady<Vector: SIMD>(
    _ type: Vector.Type, lanes route: _StreamLeafRoute
  ) -> Bool where Vector.Scalar == Double {
    let top = self.frameEnd - 1
    guard self.frameEnd < self.frames + Self.frameCapacity,
      let schemaBits = top.pointee.schema.elementSchemaBits,
      let storage = top.pointee.storage.assumingMemoryBound(to: StreamArray<Vector>.self).pointee
        .openElementIfReady(.zero, knownUniqueTail: self.knownUniqueTail)
    else { return false }
    let bits = StreamRouteBits.pack(leafRoute: route, elementKind: .double, elementOptional: false)
    var frame = BorrowedFrame(storage: storage, schemaBits: schemaBits)
    assert(frame.schema.routeBits == bits && frame.schema.completedValue == nil)
    frame.pendingField = 0
    frame.routeBits = bits
    self.frameEnd.initialize(to: frame)
    self.frameEnd += 1
    self.activeRouteBits = bits
    return true
  }

  public mutating func endObject() {
    if _slowPath(self.activeLeafRoute == .dictionaryStreamValue) {
      self.closeTopDynamicContainer()
      return
    }
    self.popFrame()
  }

  public mutating func endArray() {
    // Frameless fast pop for `SIMD2/3/4<Double>` lane frames; everything else tail-calls.
    let lane = self.activeLeafRoute.rawValue &- _StreamLeafRoute.simd2Double.rawValue
    if lane < 3, self.completedValues.isEmpty {
      let top = self.frameEnd - 1
      if top.pointee.pendingField != Int32(lane) &+ 2 { self.recordFailure(.typeMismatch) }
      top.deinitialize(count: 1)
      self.frameEnd = top
      self.activeRouteBits = top == self.frames ? 0 : (top - 1).pointee.routeBits
      return
    }
    #if arch(arm64)
      if self.activeLeafRoute == .arrayStreamValue {
        self.closeTopDynamicContainer()
        return
      }
    #endif
    self.endArrayRouted()
  }

  @inline(never)
  private mutating func endArrayRouted() {
    if self.activeLeafRoute == .arrayStreamValue {
      self.closeTopDynamicContainer()
      return
    }
    if self.droppedFrameCount == 0, self.activeLeafRoute.usesFrameElementIndex,
      let top = self.topFrame, top.pointee.pendingField != top.pointee.schema.fixedElementCount
    {
      self.recordFailure(.typeMismatch)
    }
    self.popFrame()
  }

  private mutating func enterContainer(shape: StreamSchema.Shape) -> StreamContainerDisposition {
    guard self.started else {
      self.started = true
      let canHoldContainer = self.rootSchema.shape.canHold(container: shape)
      if !canHoldContainer {
        if self.rootSchema.isDynamicValue {
          return self.openDynamicContainer(
            storage: self.root,
            schemaBits: Unmanaged.passUnretained(self.rootSchema).toOpaque(),
            shape: shape
          )
        }
        self.recordFailure(.typeMismatch)
      }
      if canHoldContainer { self.rootSchema.prepareRoot(self.root) }
      self.pushFrame(
        canHoldContainer
          ? BorrowedFrame(storage: self.root, schema: self.rootSchema)
          : self.ignoredFrame
      )
      return .stream
    }

    let hasKnownDestination = self.hasKnownValueDestination
    guard let target = self.valueTarget() else {
      if hasKnownDestination {
        self.recordFailure(.typeMismatch)
        self.pushFrame(self.ignoredFrame)
        return .stream
      }
      // Pushed even when returning `.skip`: the disposition is advisory and `end*` always arrives.
      self.pushFrame(self.ignoredFrame)
      return .skip
    }
    guard target.schema.shape.canHold(container: shape) else {
      if target.schema.isDynamicValue {
        return self.openDynamicContainer(
          storage: target.storage,
          schemaBits: Unmanaged.passUnretained(target.schema).toOpaque(),
          shape: shape
        )
      }
      self.recordFailure(.typeMismatch)
      self.pushFrame(self.ignoredFrame)
      return .stream
    }
    self.pushFrame(target)
    return .stream
  }

  private var hasKnownValueDestination: Bool {
    guard let top = self.topFrame else { return false }
    switch top.pointee.schema.shape {
    case .array: return true
    case .object: return top.pointee.pendingField >= 0
    case .dictionary:
      return self.pendingDictionaryStorage != nil
    case .scalar: return true
    }
  }

  @inline(__always)
  private static func openElement(
    _ top: UnsafeMutablePointer<BorrowedFrame>, _ index: Int32
  ) -> UnsafeMutableRawPointer? {
    let stride = top.pointee.schema.elementStride
    if stride != 0 {
      return top.pointee.storage + Int(index) &* Int(stride)
    }
    // Guaranteed-ref scope avoids copying/retaining `appendElement` off the unowned schema.
    return Unmanaged<StreamSchema>.fromOpaque(top.pointee.schemaBits)._withUnsafeGuaranteedRef {
      $0.appendElement(top.pointee.storage, index)
    }
  }

  // `dictionary` is a literal at every call site so each copy folds to one arm.
  @inline(__always)
  private mutating func openElementSlot(
    _ top: UnsafeMutablePointer<BorrowedFrame>, dictionary: Bool
  ) -> (UnsafeMutableRawPointer, UnsafeRawPointer)? {
    let slot: UnsafeMutableRawPointer
    if dictionary {
      guard let pending = self.pendingDictionaryStorage else { return nil }
      self.pendingDictionaryStorage = nil
      slot = pending
    } else {
      let indexed = top.pointee.leafRoute == .inlineArray
      let index = indexed ? top.pointee.pendingField : -1
      if indexed, index >= top.pointee.schema.fixedElementCount {
        self.recordFailure(.capacityExceeded)
        return nil
      }
      guard let opened = Self.openElement(top, index) else {
        if indexed { self.recordFailure(.capacityExceeded) }
        return nil
      }
      if indexed { top.pointee.pendingField = index &+ 1 }
      slot = opened
    }
    guard let bits = top.pointee.schema.elementSchemaBits else { return nil }
    return (slot, bits)
  }

  private mutating func valueTarget() -> BorrowedFrame? {
    guard let top = self.topFrame else { return nil }
    switch top.pointee.schema.shape {
    case .array:
      guard let (slot, bits) = self.openElementSlot(top, dictionary: false) else { return nil }
      return BorrowedFrame(storage: slot, schemaBits: bits)
    case .object:
      guard top.pointee.pendingField >= 0 else { return nil }
      var field = top.pointee.pendingField
      if top.pointee.schema.keyRouting == .table {
        let entry = top.pointee.schema.fieldEntries.unsafelyUnwrapped + Int(field)
        guard entry.pointee.kind == .container else { return Self.dynamicMemberTarget(top, entry) }
        if let bits = entry.pointee.schemaBits {
          let member = top.pointee.storage + Int(entry.pointee.offset)
          if entry.pointee.hasPrepare {
            // Guaranteed-ref borrows the prepare closure without retaining it. See `_StreamFieldPrepareBox`.
            let box = top.pointee.schema.fieldPrepares.unsafelyUnwrapped[Int(field)].unsafelyUnwrapped
            Unmanaged<_StreamFieldPrepareBox>.fromOpaque(box)._withUnsafeGuaranteedRef {
              $0.body(member, entry.pointee.capacity)
            }
          }
          return BorrowedFrame(storage: member, schemaBits: bits)
        }
        field = entry.pointee.index
      }
      let entered = top.pointee.withSchema { $0.enterField(top.pointee.storage, field) }
      guard let frame = entered else { return nil }
      var borrowed = BorrowedFrame(
        storage: frame.storage, schemaBits: top.pointee.withSchema { $0.childSchemaBits(frame) }
      )
      borrowed.pendingField = frame.pendingField
      return borrowed
    case .dictionary:
      guard let (slot, bits) = self.openElementSlot(top, dictionary: true) else { return nil }
      return BorrowedFrame(storage: slot, schemaBits: bits)
    case .scalar:
      return nil
    }
  }

  // MARK: Keys

  // Outlined so the block walk doesn't inline it (which bloated `consumeStructuralBlocks` and
  // regressed every typed row). PROGRESSION.md, "Rejected: `key` with a frame, or inlined into the walk".
  @inline(never)
  public mutating func key(_ bytes: Span<UInt8>) {
    guard let top = self.topFrame else { return }
    switch top.pointee.schema.keyDispatch {
    case .table:
      Self.matchTableKey(top, bytes)
    case .ignore:
      top.pointee.pendingField = -1
    case .dictionary:
      self.dictionaryKey(top, bytes)
    case .match, .observedTable, .observedMatch:
      self.closureKey(top, bytes)
    }
  }

  // Call-free so `key` stays frameless; calling the tail compare inside the loop saved 12 registers per key.
  @inline(__always)
  private static func matchTableKey(_ top: UnsafeMutablePointer<BorrowedFrame>, _ key: Span<UInt8>) {
    let length = key.count
    guard length <= Int(UInt16.max) else {
      top.pointee.pendingField = -1
      return
    }
    let word = key._streamPaddedLeadingWord()
    let keyLength = UInt16(truncatingIfNeeded: length)
    let entries = top.pointee.schema.fieldEntries.unsafelyUnwrapped
    if let index = top.pointee.schema.fieldIndex {
      let mask = top.pointee.schema.fieldIndexMask
      var probe = Int(truncatingIfNeeded: streamFieldHash(word: word, length: keyLength)) & mask
      while true {
        let slot = index[probe]
        guard slot >= 0 else {
          top.pointee.pendingField = -1
          return
        }
        let entry = entries + Int(slot)
        if entry.pointee.keyWord == word && entry.pointee.keyLength == keyLength {
          guard length <= 8 else {
            Self.matchTableKeyTail(top, key, indexedFrom: probe)
            return
          }
          top.pointee.pendingField = slot
          return
        }
        probe = (probe &+ 1) & mask
      }
    }
    let count = top.pointee.schema.fieldCount
    var position = 0
    while position < count {
      let entry = entries + position
      if entry.pointee.keyWord == word && entry.pointee.keyLength == keyLength {
        guard length <= 8 else {
          Self.matchTableKeyTail(top, key, linearFrom: position)
          return
        }
        top.pointee.pendingField = Int32(truncatingIfNeeded: position)
        return
      }
      position &+= 1
    }
    top.pointee.pendingField = -1
  }

  // The tail compare is inline here, so this walk is a leaf too.
  @inline(never)
  private static func matchTableKeyTail(
    _ top: UnsafeMutablePointer<BorrowedFrame>, _ key: Span<UInt8>, linearFrom start: Int
  ) {
    let word = key._streamPaddedLeadingWord()
    let keyLength = UInt16(truncatingIfNeeded: key.count)
    let entries = top.pointee.schema.fieldEntries.unsafelyUnwrapped
    let keyBytes = top.pointee.schema.fieldKeyBytes.unsafelyUnwrapped
    let count = top.pointee.schema.fieldCount
    var position = start
    while position < count {
      let entry = entries + position
      if entry.pointee.keyWord == word && entry.pointee.keyLength == keyLength
        && Self.longKeyTailMatches(entry, keyBytes: keyBytes, key)
      {
        top.pointee.pendingField = Int32(truncatingIfNeeded: position)
        return
      }
      position &+= 1
    }
    top.pointee.pendingField = -1
  }

  @inline(never)
  private static func matchTableKeyTail(
    _ top: UnsafeMutablePointer<BorrowedFrame>, _ key: Span<UInt8>, indexedFrom start: Int
  ) {
    let word = key._streamPaddedLeadingWord()
    let keyLength = UInt16(truncatingIfNeeded: key.count)
    let entries = top.pointee.schema.fieldEntries.unsafelyUnwrapped
    let keyBytes = top.pointee.schema.fieldKeyBytes.unsafelyUnwrapped
    let index = top.pointee.schema.fieldIndex.unsafelyUnwrapped
    let mask = top.pointee.schema.fieldIndexMask
    var probe = start
    while true {
      let slot = index[probe]
      guard slot >= 0 else {
        top.pointee.pendingField = -1
        return
      }
      let entry = entries + Int(slot)
      if entry.pointee.keyWord == word && entry.pointee.keyLength == keyLength
        && Self.longKeyTailMatches(entry, keyBytes: keyBytes, key)
      {
        top.pointee.pendingField = slot
        return
      }
      probe = (probe &+ 1) & mask
    }
  }

  // Precondition: `key.count > 8` with its first word already matched.
  @inline(__always)
  private static func longKeyTailMatches(
    _ entry: UnsafePointer<StreamFieldEntry>, keyBytes: UnsafePointer<UInt8>, _ key: Span<UInt8>
  ) -> Bool {
    key.withUnsafeBufferPointer { buffer in
      let stored = UnsafeRawPointer(keyBytes + Int(entry.pointee.keyStart))
      let given = UnsafeRawPointer(buffer.baseAddress.unsafelyUnwrapped)
      let last = buffer.count &- 8
      var offset = 8
      while offset < last {
        if stored.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
          != given.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
        {
          return false
        }
        offset &+= 8
      }
      return stored.loadUnaligned(fromByteOffset: last, as: UInt64.self)
        == given.loadUnaligned(fromByteOffset: last, as: UInt64.self)
    }
  }

  // Outlined so `key` stays frameless.
  @inline(never)
  private mutating func dictionaryKey(_ top: UnsafeMutablePointer<BorrowedFrame>, _ bytes: Span<UInt8>) {
    switch self.activeLeafRoute {
    case .dictionaryStreamString, .dictionaryOptionalStreamString,
      .dictionaryBool, .dictionaryOptionalBool:
      self.pendingDictionaryStorage = self.openKnownDictionaryValue(
        top.pointee.storage, route: self.activeLeafRoute, forKey: bytes
      )
      return
    case .dictionaryStreamValue:
      if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
      let dictionary = top.pointee.storage
        .assumingMemoryBound(to: StreamDictionary<StreamValue>.self)
      guard let base = self.dynamicStorage else {
        self.pendingDictionaryStorage = dictionary.pointee._openValue(
          forKey: bytes, constructingSome: .some(.null), knownUniqueTail: &self.knownUniqueTail
        )
        return
      }
      self.pendingDictionaryStorage = dictionary.pointee._openValue(
        forKey: bytes, constructingSome: .some(.null), shapes: Self.dynamicShapes(base),
        knownUniqueTail: &self.knownUniqueTail
      )
      return
    default:
      break
    }
    // Accessed through `top`, not a local: binding the schema locally retained it across `enterKey`.
    self.pendingDictionaryStorage = top.pointee.withSchema { $0.enterKey(top.pointee.storage, bytes) }
  }

  @inline(never)
  private mutating func closureKey(_ top: UnsafeMutablePointer<BorrowedFrame>, _ bytes: Span<UInt8>) {
    switch top.pointee.schema.keyDispatch {
    case .match:
      top.pointee.pendingField = top.pointee.withSchema { $0.matchField(bytes) }
    case .observedTable:
      let entry = Self.matchTable(top, bytes)
      top.pointee.pendingField = entry
      if entry >= 0 {
        let field = top.pointee.schema.fieldEntries.unsafelyUnwrapped[Int(entry)].index
        top.pointee.withSchema {
          $0.onFieldRecognized!(top.pointee.storage, _streamFieldID(field))
        }
      }
      // The hook is caller code running on the partial mid-call, and may copy a member.
      self.knownUniqueTail = Self.noKnownUniqueTail
    case .observedMatch:
      let field = top.pointee.withSchema { $0.matchField(bytes) }
      top.pointee.pendingField = field
      if field >= 0 {
        top.pointee.withSchema {
          $0.onFieldRecognized!(top.pointee.storage, _streamFieldID(field))
        }
      }
      self.knownUniqueTail = Self.noKnownUniqueTail
    case .table, .dictionary, .ignore:
      return
    }
  }

  // MARK: Scalars

  public mutating func stringBegin() {
    switch self.activeLeafRoute {
    case .arrayStreamString, .arrayOptionalStreamString,
      .dictionaryStreamString, .dictionaryOptionalStreamString:
      self.homogeneousStringStorage = self.openKnownStreamStringTarget(self.activeLeafRoute)
      self.scalarTarget = nil
      return
    case .arrayStreamValue, .dictionaryStreamValue:
      self.openDynamicContainerString(self.activeLeafRoute)
      return
    case .simd2Number, .simd3Number, .simd4Number,
      .simd2Double, .simd3Double, .simd4Double,
      .optionalSIMD2Double, .optionalSIMD3Double, .optionalSIMD4Double:
      self.scalarTarget = nil
      self.recordFailure(.typeMismatch)
      return
    default:
      break
    }
    if self.activeElementKindBits != 0 {
      self.openKnownStringSlot()
      return
    }
    let target = self.resolveScalarTarget()
    self.scalarTarget = target
    guard let target else { return }
    if let entry = target.entry {
      let result = self.openTableString(entry, target.storage)
      if result != .applied {
        self.scalarTarget = nil
        self.recordFailure(Self.failureReason(for: result))
      }
      return
    }
    if target.withSchema({ $0.isDynamicValue }) {
      self.scalarTarget = nil
      self.openDynamicString(target.storage)
      return
    }
    // Empty `.begin` span materializes the slot and surfaces mismatches at the opening quote.
    let info = StringInfo(flags: self.stringFlags.union(.begin))
    let result = target.withSchema { $0.applyString(target.storage, target.field, Span(), info) }
    if result != .applied {
      self.scalarTarget = nil
      self.recordFailure(Self.failureReason(for: result))
    }
  }

  // Outlined so `stringBegin`'s object path keeps its instruction stream; inlined, it doubled the
  // function.
  @inline(never)
  private mutating func openKnownStringSlot() {
    self.scalarTarget = nil
    guard let (slot, kind) = self.knownScalarSlot() else { return }
    switch kind {
    case .streamString:
      self.homogeneousStringStorage = slot
    default:
      self.recordFailure(.typeMismatch)
    }
  }

  public mutating func stringChunk(_ bytes: Span<UInt8>) {
    if let storage = self.homogeneousStringStorage {
      storage.assumingMemoryBound(to: StreamString.self).pointee.streamAppend(utf8: bytes, info: StringInfo())
      return
    }
    if _slowPath(self.dynamicState < 0) {
      self.appendSealedDynamicStringChunk(bytes)
      return
    }
    guard let target = self.scalarTarget else { return }
    // Branchless `max` fold (branching here cost Twitter discarding 8.7%); surfaced in `stringEnd`.
    // PROGRESSION.md, "The chunk check that cost 8.7%".
    let info = StringInfo(flags: self.stringFlags)
    let result = target.withSchema { $0.applyString(target.storage, target.field, bytes, info) }
    self.stringResultRaw = max(self.stringResultRaw, result.rawValue)
  }

  public mutating func stringEnd() {
    if _slowPath(self.dynamicState != 0) {
      if self.closeDynamicStringIfOpen() { return }
    }
    if self.stringResultRaw == 0, let target = self.scalarTarget {
      let info = StringInfo(flags: self.stringFlags.union(.end))
      let result = target.withSchema { $0.applyString(target.storage, target.field, Span(), info) }
      self.stringResultRaw = result.rawValue
    }
    self.homogeneousStringStorage = nil
    self.scalarTarget = nil
    if self.stringResultRaw != 0 {
      self.recordFailure(
        Self.failureReason(for: StreamApplyResult(rawValue: self.stringResultRaw)!)
      )
      self.stringResultRaw = 0
    }
  }

  public mutating func string(_ bytes: Span<UInt8>) {
    if self.activeElementKindBits == 0, let top = self.topFrame,
      top.pointee.schema.shape == .object
    {
      let field = top.pointee.pendingField
      switch top.pointee.schema.keyRouting {
      case .table:
        if field >= 0 {
          let entry = top.pointee.schema.fieldEntries.unsafelyUnwrapped + Int(field)
          let result = self.writeTableString(entry, frame: top, bytes)
          if result != .applied { self.recordFailure(Self.failureReason(for: result)) }
        }
        return
      case .match:
        if field >= 0 {
          let result = top.pointee.schema.applyString(
            top.pointee.storage, field, bytes,
            StringInfo(flags: self.stringFlags.union([.begin, .end]))
          )
          if result != .applied { self.recordFailure(Self.failureReason(for: result)) }
        }
        return
      default:
        break
      }
    }
    if self.activeLeafRoute == .arrayStreamValue {
      self.appendDynamicArrayString(bytes)
      return
    }
    if self.activeLeafRoute == .dictionaryStreamValue {
      self.storeDynamicDictionaryString(bytes)
      return
    }
    self.stringBegin()
    if self.streamFailure != nil {
      // Clear string state so a driver that keeps feeding after failure doesn't route to this slot.
      self.homogeneousStringStorage = nil
      self.scalarTarget = nil
      self.stringResultRaw = 0
      return
    }
    if bytes.count > 0 { self.stringChunk(bytes) }
    self.stringEnd()
  }

  // Frameless fast path for exact `[Double]`/`[Int]` appends; everything else tail-calls out of
  // line to avoid a 12-register prologue. PROGRESSION.md, "Landed: typed array numbers and SIMD
  // lanes finish in a frameless `PartialSink.number`".
  public mutating func number(_ bytes: Span<UInt8>, info: NumberInfo) {
    let route = self.activeLeafRoute
    if route == .arrayDouble {
      if let value = streamParseDoubleExact(info), let top = self.topFrame,
        top.pointee.storage.assumingMemoryBound(to: StreamArray<Double>.self).pointee
          .appendClosedIfReady(value, knownUniqueTail: self.knownUniqueTail)
      {
        return
      }
      self.appendHomogeneousDouble(bytes, info: info)
      return
    }
    if route == .arrayInt {
      if let value = streamParseIntExact(info), let top = self.topFrame,
        top.pointee.storage.assumingMemoryBound(to: StreamArray<Int>.self).pointee
          .appendClosedIfReady(value, knownUniqueTail: self.knownUniqueTail)
      {
        return
      }
      self.appendHomogeneousInt(bytes, info: info)
      return
    }
    let lane = route.rawValue &- _StreamLeafRoute.simd2Double.rawValue
    if lane < 3 {
      self.storeSIMDDoubleLaneByKernel(bytes, info: info)
      return
    }
    #if arch(arm64)
      // Kept off x86-64, where an extra branch here shifted loop alignment on Canada.
      if route == .arrayStreamValue {
        self.appendDynamicArrayNumberFast(bytes, info: info)
        return
      }
      if route == .dictionaryStreamValue {
        self.storeDynamicDictionaryNumber(bytes, info: info)
        return
      }
    #endif
    if self.activeElementKindBits != 0 {
      self.applyKnownNumber(bytes, info: info)
      return
    }
    self.numberRouted(bytes, info: info)
  }

  // Calls Eisel-Lemire directly: coordinate lanes are mostly non-exact (91% in Canada), so
  // testing Clinger's exact tier first mispredicted.
  @inline(never)
  private mutating func storeSIMDDoubleLaneByKernel(_ bytes: Span<UInt8>, info: NumberInfo) {
    let lanes = Int32(self.activeLeafRoute.rawValue &- _StreamLeafRoute.simd2Double.rawValue) &+ 2
    if let value = streamParseDoubleKernel(info), let top = self.topFrame {
      let index = top.pointee.pendingField
      if index < lanes {
        top.pointee.pendingField = index &+ 1
        (top.pointee.storage + Int(index) &* MemoryLayout<Double>.stride)
          .assumingMemoryBound(to: Double.self).pointee = value
        return
      }
    }
    self.storeSIMDDoubleLane(bytes, info: info)
  }

  @inline(never)
  private mutating func numberRouted(_ bytes: Span<UInt8>, info: NumberInfo) {
    if let top = self.topFrame, top.pointee.schema.shape == .object {
      let field = top.pointee.pendingField
      switch top.pointee.schema.keyRouting {
      case .table:
        if field >= 0 {
          let entry = top.pointee.schema.fieldEntries.unsafelyUnwrapped + Int(field)
          let kind = entry.pointee.kind
          let result =
            kind == .custom
            ? top.pointee.schema.applyNumber(top.pointee.storage, entry.pointee.index, bytes, info)
            : kind == .delegated
              ? Self.delegateNumber(
                entry, top.pointee.storage + Int(entry.pointee.offset), bytes, info
              )
              : Self.writeTableNumber(
                entry, member: top.pointee.storage + Int(entry.pointee.offset), bytes, info
              )
          if result != .applied { self.recordFailure(Self.failureReason(for: result)) }
        }
        return
      case .match:
        if field >= 0 {
          let result = top.pointee.schema.applyNumber(top.pointee.storage, field, bytes, info)
          if result != .applied { self.recordFailure(Self.failureReason(for: result)) }
        }
        return
      default:
        break
      }
    }
    if self.activeLeafRoute == .arrayStreamValue {
      self.appendDynamicArrayNumber(bytes, info: info)
      return
    }
    if self.activeLeafRoute == .dictionaryStreamValue {
      self.storeDynamicDictionaryNumber(bytes, info: info)
      return
    }
    self.applyNumberNormally(bytes, info: info)
  }

  public mutating func boolean(_ value: Bool) {
    switch self.activeLeafRoute {
    case .arrayBool, .arrayOptionalBool, .dictionaryBool, .dictionaryOptionalBool:
      self.applyKnownBoolean(value, route: self.activeLeafRoute)
      return
    case .simd2Number, .simd3Number, .simd4Number,
      .simd2Double, .simd3Double, .simd4Double,
      .optionalSIMD2Double, .optionalSIMD3Double, .optionalSIMD4Double:
      self.recordFailure(.typeMismatch)
      return
    default:
      if self.activeElementKindBits != 0 {
        self.applyKnownBoolean(value)
        return
      }
      if let top = self.topFrame, top.pointee.schema.shape == .object {
        let field = top.pointee.pendingField
        switch top.pointee.schema.keyRouting {
        case .table:
          if field >= 0 {
            let entry = top.pointee.schema.fieldEntries.unsafelyUnwrapped + Int(field)
            let kind = entry.pointee.kind
            let result =
              kind == .custom
              ? top.pointee.schema.applyBoolean(top.pointee.storage, entry.pointee.index, value)
              : kind == .delegated
                ? Self.delegateBoolean(entry, top.pointee.storage + Int(entry.pointee.offset), value)
                : Self.writeTableBoolean(
                  entry, member: top.pointee.storage + Int(entry.pointee.offset), value
                )
            if result != .applied { self.recordFailure(Self.failureReason(for: result)) }
          }
          return
        case .match:
          if field >= 0 {
            let result = top.pointee.schema.applyBoolean(top.pointee.storage, field, value)
            if result != .applied { self.recordFailure(Self.failureReason(for: result)) }
          }
          return
        default:
          break
        }
      }
      self.applyBooleanNormally(value)
      return
    }
  }

  public mutating func null() {
    if self.topFrame == nil, !self.started {
      let result = self.rootSchema.applyNull(self.root, StreamSchema.wholeValueField)
      if result != .applied {
        self.recordFailure(Self.failureReason(for: result))
      }
      return
    }
    switch self.activeLeafRoute {
    case .arrayOptionalStreamString, .arrayOptionalBool,
      .arrayOptionalDouble, .arrayOptionalInt,
      .dictionaryOptionalStreamString, .dictionaryOptionalBool:
      self.applyKnownNull(self.activeLeafRoute)
      return
    case .simd2Number, .simd3Number, .simd4Number,
      .simd2Double, .simd3Double, .simd4Double,
      .optionalSIMD2Double, .optionalSIMD3Double, .optionalSIMD4Double:
      self.recordFailure(.typeMismatch)
      return
    default:
      if self.activeElementKindBits != 0 {
        self.applyKnownNull()
        return
      }
      if let top = self.topFrame, top.pointee.schema.shape == .object {
        let field = top.pointee.pendingField
        switch top.pointee.schema.keyRouting {
        case .table:
          if field >= 0 {
            let entry = top.pointee.schema.fieldEntries.unsafelyUnwrapped + Int(field)
            let kind = entry.pointee.kind
            let result =
              kind == .custom || kind == .container
              ? top.pointee.schema.applyNull(top.pointee.storage, entry.pointee.index)
              : kind == .delegated
                ? Self.delegateNull(entry, top.pointee.storage + Int(entry.pointee.offset))
                : Self.writeTableNull(entry, member: top.pointee.storage + Int(entry.pointee.offset))
            if result != .applied { self.recordFailure(Self.failureReason(for: result)) }
          }
          return
        case .match:
          if field >= 0 {
            let result = top.pointee.schema.applyNull(top.pointee.storage, field)
            if result != .applied { self.recordFailure(Self.failureReason(for: result)) }
          }
          return
        default:
          break
        }
      }
      self.applyNullNormally()
      return
    }
  }

  // MARK: Scalar routing

  @usableFromInline var scalarTarget: ScalarTarget?

  @usableFromInline var homogeneousStringStorage: UnsafeMutableRawPointer?

  @usableFromInline var stringResultRaw: UInt8 = 0

  // Configuration; `reset()` preserves it.
  @usableFromInline var stringFlags: StringInfo.Flags = []

  // Kept after hot fields: ordinary parses never touch this stack.
  @usableFromInline var completedValues: [_StreamPendingCompletedValue] = []

  // MARK: Dynamic values

  // `StreamValue` boxes string/array/object payloads indirectly, so open dynamic values live in one
  // sink-owned slab (`dynamicStorage`, kept across `reset()` along with cached shapes).
  // `dynamicState` packs container count (bits 0..7) and open-string flag (bit 8); positive =
  // unsealed, negative = sealed by `commit()` and lazily unsealed on the next dynamic mutation.
  @usableFromInline var dynamicStorage: UnsafeMutableRawPointer?
  @usableFromInline var dynamicState = 0

  @usableFromInline static var dynamicStringFlag: Int { 0x100 }
  @usableFromInline static var dynamicCountMask: Int { 0xFF }

  @usableFromInline
  static var dynamicCellStride: Int {
    let stride = Swift.max(
      MemoryLayout<StreamArray<StreamValue>>.stride,
      MemoryLayout<StreamDictionary<StreamValue>>.stride
    )
    return (stride &+ 15) & ~15
  }

  @usableFromInline static var dynamicStringOffset: Int { 16 }

  @usableFromInline
  static var dynamicRecordsOffset: Int {
    let end = Self.dynamicStringOffset &+ MemoryLayout<StreamString>.stride
    return (end &+ 15) & ~15
  }

  @usableFromInline
  static var dynamicCellsOffset: Int {
    let end = Self.dynamicRecordsOffset
      &+ Self.frameCapacity &* MemoryLayout<DynamicContainerRecord>.stride
    return (end &+ 15) & ~15
  }

  @usableFromInline
  static var dynamicShapesOffset: Int {
    let end = Self.dynamicCellsOffset &+ Self.frameCapacity &* Self.dynamicCellStride
    return (end &+ 15) & ~15
  }

  @usableFromInline
  static var dynamicStorageByteCount: Int {
    Self.dynamicShapesOffset
      &+ StreamDictionaryShape.cacheCount &* MemoryLayout<StreamDictionaryShape>.stride
  }

  @inline(__always)
  private static func dynamicShapes(
    _ base: UnsafeMutableRawPointer
  ) -> UnsafeMutablePointer<StreamDictionaryShape> {
    (base + Self.dynamicShapesOffset).assumingMemoryBound(to: StreamDictionaryShape.self)
  }

  @inline(never)
  private static func allocateDynamicStorage() -> UnsafeMutableRawPointer {
    let raw = UnsafeMutableRawPointer.allocate(
      byteCount: Self.dynamicStorageByteCount, alignment: 16
    )
    (raw + Self.dynamicShapesOffset).initializeMemory(
      as: StreamDictionaryShape.self, repeating: StreamDictionaryShape(),
      count: StreamDictionaryShape.cacheCount
    )
    return raw
  }

  @usableFromInline
  @inline(never)
  static func deallocateDynamicStorage(_ base: UnsafeMutableRawPointer) {
    Self.dynamicShapes(base).deinitialize(count: StreamDictionaryShape.cacheCount)
    base.deallocate()
  }

  @inline(__always)
  private mutating func ensureDynamicStorage() -> UnsafeMutableRawPointer {
    if let existing = self.dynamicStorage { return existing }
    let raw = Self.allocateDynamicStorage()
    self.dynamicStorage = raw
    return raw
  }

  @inline(__always)
  private static func dynamicStringDestPointer(
    _ base: UnsafeMutableRawPointer
  ) -> UnsafeMutablePointer<UnsafeMutableRawPointer> {
    base.assumingMemoryBound(to: UnsafeMutableRawPointer.self)
  }

  @inline(__always)
  private static func dynamicStringCell(
    _ base: UnsafeMutableRawPointer
  ) -> UnsafeMutablePointer<StreamString> {
    (base + Self.dynamicStringOffset).assumingMemoryBound(to: StreamString.self)
  }

  @inline(__always)
  private static func dynamicRecordsBase(
    _ base: UnsafeMutableRawPointer
  ) -> UnsafeMutablePointer<DynamicContainerRecord> {
    (base + Self.dynamicRecordsOffset).assumingMemoryBound(to: DynamicContainerRecord.self)
  }

  @inline(__always)
  private static func dynamicCellAddress(
    _ base: UnsafeMutableRawPointer, at index: Int
  ) -> UnsafeMutableRawPointer {
    base + (Self.dynamicCellsOffset &+ index &* Self.dynamicCellStride)
  }

  // Avoids the out-of-line destroy witness when overwriting a fresh `.null` slot.
  @inline(__always)
  private static func assignDynamicValue(
    _ slot: UnsafeMutablePointer<StreamValue>, _ newValue: consuming StreamValue
  ) {
    if _fastPath(slot.pointee.isNull) {
      slot.initialize(to: newValue)
    } else {
      slot.pointee = newValue
    }
  }

  @inline(__always)
  private mutating func pushDynamicContainerFrame(
    destination: UnsafeMutableRawPointer, shape: StreamSchema.Shape
  ) {
    let base = self.ensureDynamicStorage()
    let count = self.dynamicState & Self.dynamicCountMask
    let cell = Self.dynamicCellAddress(base, at: count)
    let isArray = shape == .array
    let schemaBits: UnsafeRawPointer
    let routeBits: UInt32
    if isArray {
      cell.initializeMemory(as: StreamArray<StreamValue>.self, to: StreamArray())
      schemaBits = _streamValueArraySchemaBits
      routeBits = StreamRouteBits.pack(
        leafRoute: .arrayStreamValue, elementKind: .custom, elementOptional: false
      )
    } else {
      cell.initializeMemory(as: StreamDictionary<StreamValue>.self, to: StreamDictionary())
      schemaBits = _streamValueObjectSchemaBits
      routeBits = StreamRouteBits.pack(
        leafRoute: .dictionaryStreamValue, elementKind: .custom, elementOptional: false
      )
    }
    let frameByteOffset = Int32(
      truncatingIfNeeded: UnsafeRawPointer(self.frameEnd) - UnsafeRawPointer(self.frames)
    )
    (Self.dynamicRecordsBase(base) + count).initialize(
      to: DynamicContainerRecord(
        destination: destination,
        cell: cell,
        savedKnownUniqueTail: self.knownUniqueTail,
        frameByteOffset: frameByteOffset,
        isArray: isArray
      )
    )
    self.dynamicState &+= 1
    var frame = BorrowedFrame(storage: cell, schemaBits: schemaBits)
    assert(frame.schema.routeBits == routeBits && frame.schema.completedValue == nil)
    frame.routeBits = routeBits
    self.frameEnd.initialize(to: frame)
    self.frameEnd += 1
    self.activeRouteBits = routeBits
  }

  @inline(never)
  private mutating func openDynamicContainer(
    storage: UnsafeMutableRawPointer,
    schemaBits: UnsafeRawPointer,
    shape: StreamSchema.Shape
  ) -> StreamContainerDisposition {
    guard self.frameEnd < self.frames + Self.frameCapacity else {
      self.pushOverflowFrame()
      return .stream
    }
    if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
    // Materialize optional slots before write-back assigns over them.
    Unmanaged<StreamSchema>.fromOpaque(schemaBits)._withUnsafeGuaranteedRef {
      $0.prepareRoot(storage)
    }
    self.pushDynamicContainerFrame(destination: storage, shape: shape)
    return .stream
  }

  @inline(never)
  private mutating func openNestedDynamicContainer(
    shape: StreamSchema.Shape
  ) -> StreamContainerDisposition {
    guard self.frameEnd < self.frames + Self.frameCapacity else {
      self.pushOverflowFrame()
      return .stream
    }
    if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
    let slot: UnsafeMutableRawPointer
    if self.activeLeafRoute == .arrayStreamValue {
      let top = self.frameEnd - 1
      slot = top.pointee.storage.assumingMemoryBound(to: StreamArray<StreamValue>.self).pointee
        .openElement(.null, knownUniqueTail: &self.knownUniqueTail)
    } else {
      guard let pending = self.pendingDictionaryStorage else {
        self.pushFrame(self.ignoredFrame)
        return .skip
      }
      self.pendingDictionaryStorage = nil
      slot = pending
    }
    self.pushDynamicContainerFrame(destination: slot, shape: shape)
    return .stream
  }

  // Typed `[StreamValue]` / `[String: StreamValue]` share this route without a dynamic cell and
  // fall through to `popFrame()`.
  @inline(never)
  private mutating func closeTopDynamicContainer() {
    let active = self.dynamicState < 0 ? -self.dynamicState : self.dynamicState
    let count = active & Self.dynamicCountMask
    guard count > 0, let base = self.dynamicStorage else {
      self.popFrame()
      return
    }
    let top = self.frameEnd - 1
    let record = Self.dynamicRecordsBase(base) + (count &- 1)
    let topOffset = Int32(
      truncatingIfNeeded: UnsafeRawPointer(top) - UnsafeRawPointer(self.frames)
    )
    guard record.pointee.frameByteOffset == topOffset else {
      self.popFrame()
      return
    }
    if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
    let value = record.pointee.destination.assumingMemoryBound(to: StreamValue.self)
    if record.pointee.isArray {
      let arrayCell = record.pointee.cell.assumingMemoryBound(to: StreamArray<StreamValue>.self)
      if arrayCell.pointee.tail == nil && arrayCell.pointee.pending == nil {
        arrayCell.deinitialize(count: 1)
        Self.assignDynamicValue(value, _streamValueEmptyArray)
      } else {
        Self.assignDynamicValue(value, .array(arrayCell.move()))
      }
    } else {
      let dictCell = record.pointee.cell.assumingMemoryBound(to: StreamDictionary<StreamValue>.self)
      if dictCell.pointee.isEmpty {
        dictCell.deinitialize(count: 1)
        Self.assignDynamicValue(value, _streamValueEmptyObject)
      } else {
        dictCell.pointee._installShape(into: Self.dynamicShapes(base))
        Self.assignDynamicValue(value, .object(dictCell.move()))
      }
    }
    self.knownUniqueTail = record.pointee.savedKnownUniqueTail
    self.dynamicState &-= 1
    top.deinitialize(count: 1)
    self.frameEnd = top
    self.activeRouteBits = top == self.frames ? 0 : (top - 1).pointee.routeBits
  }

  @inline(never)
  private mutating func openDynamicString(_ destination: UnsafeMutableRawPointer) {
    if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
    let base = self.ensureDynamicStorage()
    Self.dynamicStringDestPointer(base).pointee = destination
    let cell = Self.dynamicStringCell(base)
    cell.initialize(to: StreamString())
    self.homogeneousStringStorage = UnsafeMutableRawPointer(cell)
    self.dynamicState |= Self.dynamicStringFlag
  }

  @inline(never)
  private mutating func openDynamicContainerString(_ route: _StreamLeafRoute) {
    self.scalarTarget = nil
    if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
    let slot: UnsafeMutableRawPointer
    if route == .arrayStreamValue {
      let top = self.frameEnd - 1
      slot = top.pointee.storage.assumingMemoryBound(to: StreamArray<StreamValue>.self).pointee
        .openElement(.null, knownUniqueTail: &self.knownUniqueTail)
    } else {
      guard let pending = self.pendingDictionaryStorage else { return }
      self.pendingDictionaryStorage = nil
      slot = pending
    }
    self.openDynamicString(slot)
  }

  @inline(never)
  private mutating func appendSealedDynamicStringChunk(_ bytes: Span<UInt8>) {
    self.unsealDynamicState()
    if let storage = self.homogeneousStringStorage {
      storage.assumingMemoryBound(to: StreamString.self).pointee
        .streamAppend(utf8: bytes, info: StringInfo())
    }
  }

  @inline(never)
  private mutating func closeDynamicStringIfOpen() -> Bool {
    let active = self.dynamicState < 0 ? -self.dynamicState : self.dynamicState
    guard (active & Self.dynamicStringFlag) != 0, let base = self.dynamicStorage else {
      return false
    }
    if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
    let cell = Self.dynamicStringCell(base)
    let destination = Self.dynamicStringDestPointer(base).pointee
      .assumingMemoryBound(to: StreamValue.self)
    if cell.pointee.tail == nil && cell.pointee.inlineCount == 0 {
      cell.deinitialize(count: 1)
      Self.assignDynamicValue(destination, _streamValueEmptyString)
    } else {
      Self.assignDynamicValue(destination, .string(cell.move()))
    }
    self.homogeneousStringStorage = nil
    self.dynamicState &= ~Self.dynamicStringFlag
    return true
  }

  #if arch(arm64)
  // Check for a unique tail with room before parsing so fresh arrays don't parse element 0 twice.
  @inline(never)
  private mutating func appendDynamicArrayNumberFast(_ bytes: Span<UInt8>, info: NumberInfo) {
    if _fastPath(self.dynamicState >= 0), let top = self.topFrame {
      let array = top.pointee.storage.assumingMemoryBound(to: StreamArray<StreamValue>.self)
      if array.pointee.pending == nil,
        array.pointee.tailBits == self.knownUniqueTail,
        array.pointee.tailCount < array.pointee.tail.unsafelyUnwrapped.slotCapacity
      {
        assert(
          isKnownUniquelyReferenced(&array.pointee.tail), "A remembered unique tail is shared"
        )
        let slot = array.pointee.tail.unsafelyUnwrapped.base + array.pointee.tailCount
        if let int = streamParseIntExact(info) {
          slot.initialize(to: .int(int))
          array.pointee.advance()
          return
        }
        if let double = streamParseDoubleExact(info) ?? streamParseDoubleKernel(info) {
          slot.initialize(to: .double(double))
          array.pointee.advance()
          return
        }
      }
    }
    self.appendDynamicArrayNumber(bytes, info: info)
  }
  #endif

  // Uses `nextTrivialSlot` so number-only blocks stay trivial and skip `swift_arrayDestroy`.
  @inline(never)
  private mutating func appendDynamicArrayNumber(_ bytes: Span<UInt8>, info: NumberInfo) {
    if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
    guard let top = self.topFrame else { return }
    let array = top.pointee.storage.assumingMemoryBound(to: StreamArray<StreamValue>.self)
    if let int = streamParseIntExact(info) {
      if array.pointee.pending != nil {
        let pendingSlot = array.pointee.nextSlot(knownUniqueTail: &self.knownUniqueTail)
        array.pointee.movePending(to: pendingSlot)
      }
      array.pointee.nextTrivialSlot(knownUniqueTail: &self.knownUniqueTail).initialize(to: .int(int))
      array.pointee.advance()
    } else if let double = streamParseDoubleExact(info) ?? streamParseDoubleSlow(bytes, info: info) {
      if array.pointee.pending != nil {
        let pendingSlot = array.pointee.nextSlot(knownUniqueTail: &self.knownUniqueTail)
        array.pointee.movePending(to: pendingSlot)
      }
      array.pointee.nextTrivialSlot(knownUniqueTail: &self.knownUniqueTail)
        .initialize(to: .double(double))
      array.pointee.advance()
    } else {
      self.recordFailure(.typeMismatch)
    }
  }

  @inline(never)
  private mutating func storeDynamicDictionaryNumber(_ bytes: Span<UInt8>, info: NumberInfo) {
    if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
    guard let slot = self.pendingDictionaryStorage else { return }
    self.pendingDictionaryStorage = nil
    let typed = slot.assumingMemoryBound(to: StreamValue.self)
    if let int = streamParseIntExact(info) {
      Self.assignDynamicValue(typed, .int(int))
    } else if let double = streamParseDoubleInline(bytes, info: info) {
      Self.assignDynamicValue(typed, .double(double))
    } else {
      self.recordFailure(.typeMismatch)
    }
  }

  @inline(never)
  private mutating func appendDynamicArrayString(_ bytes: Span<UInt8>) {
    if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
    guard let top = self.topFrame else { return }
    if bytes.count == 0 {
      top.pointee.storage.assumingMemoryBound(to: StreamArray<StreamValue>.self).pointee
        .appendClosed(_streamValueEmptyString, knownUniqueTail: &self.knownUniqueTail)
    } else {
      var string = StreamString()
      string.appendWhole(utf8: bytes)
      top.pointee.storage.assumingMemoryBound(to: StreamArray<StreamValue>.self).pointee
        .appendClosed(.string(consume string), knownUniqueTail: &self.knownUniqueTail)
    }
  }

  @inline(never)
  private mutating func storeDynamicDictionaryString(_ bytes: Span<UInt8>) {
    if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
    guard let slot = self.pendingDictionaryStorage else { return }
    self.pendingDictionaryStorage = nil
    let typed = slot.assumingMemoryBound(to: StreamValue.self)
    if bytes.count == 0 {
      Self.assignDynamicValue(typed, _streamValueEmptyString)
    } else {
      var string = StreamString()
      string.appendWhole(utf8: bytes)
      Self.assignDynamicValue(typed, .string(consume string))
    }
  }

  // Precondition: `value` is a trivial `StreamValue` case so trivial blocks stay trivial.
  @inline(never)
  private mutating func appendDynamicArrayScalar(_ value: consuming StreamValue) {
    if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
    guard let top = self.topFrame else { return }
    let array = top.pointee.storage.assumingMemoryBound(to: StreamArray<StreamValue>.self)
    if array.pointee.pending != nil {
      let pendingSlot = array.pointee.nextSlot(knownUniqueTail: &self.knownUniqueTail)
      array.pointee.movePending(to: pendingSlot)
    }
    array.pointee.nextTrivialSlot(knownUniqueTail: &self.knownUniqueTail).initialize(to: value)
    array.pointee.advance()
  }

  @inline(never)
  private mutating func storeDynamicDictionaryScalar(_ value: consuming StreamValue) {
    if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
    guard let slot = self.pendingDictionaryStorage else { return }
    self.pendingDictionaryStorage = nil
    Self.assignDynamicValue(slot.assumingMemoryBound(to: StreamValue.self), consume value)
  }

  // Fresh dictionary slots start `.null`, so only repeated keys need a write.
  @inline(never)
  private mutating func storeDynamicDictionaryNull() {
    if _slowPath(self.dynamicState < 0) { self.unsealDynamicState() }
    guard let slot = self.pendingDictionaryStorage else { return }
    self.pendingDictionaryStorage = nil
    let typed = slot.assumingMemoryBound(to: StreamValue.self)
    if _slowPath(!typed.pointee.isNull) {
      typed.pointee = .null
    }
  }

  // Innermost first; clears `homogeneousStringStorage` so the next `stringChunk` lazily unseals.
  @usableFromInline
  @inline(never)
  mutating func sealDynamicState() {
    guard let base = self.dynamicStorage else { return }
    let state = self.dynamicState
    if (state & Self.dynamicStringFlag) != 0 {
      let cell = Self.dynamicStringCell(base)
      let destination = Self.dynamicStringDestPointer(base).pointee
        .assumingMemoryBound(to: StreamValue.self)
      if cell.pointee.tail == nil && cell.pointee.inlineCount == 0 {
        Self.assignDynamicValue(destination, _streamValueEmptyString)
      } else {
        Self.assignDynamicValue(destination, .string(cell.pointee))
      }
      self.homogeneousStringStorage = nil
    }
    var index = state & Self.dynamicCountMask
    let records = Self.dynamicRecordsBase(base)
    while index > 0 {
      index &-= 1
      let record = records + index
      let value = record.pointee.destination.assumingMemoryBound(to: StreamValue.self)
      if record.pointee.isArray {
        let arrayCell = record.pointee.cell.assumingMemoryBound(to: StreamArray<StreamValue>.self)
        if arrayCell.pointee.tail == nil && arrayCell.pointee.pending == nil {
          Self.assignDynamicValue(value, _streamValueEmptyArray)
        } else {
          Self.assignDynamicValue(value, .array(arrayCell.pointee))
        }
      } else {
        let dictCell = record.pointee.cell.assumingMemoryBound(to: StreamDictionary<StreamValue>.self)
        if dictCell.pointee.isEmpty {
          Self.assignDynamicValue(value, _streamValueEmptyObject)
        } else {
          Self.assignDynamicValue(value, .object(dictCell.pointee))
        }
      }
    }
    self.dynamicState = -state
  }

  // Drops sealed copies outermost first so live cells become uniquely referenced again.
  @usableFromInline
  @inline(never)
  mutating func unsealDynamicState() {
    guard let base = self.dynamicStorage else { return }
    let state = -self.dynamicState
    self.dynamicState = state
    let count = state & Self.dynamicCountMask
    let records = Self.dynamicRecordsBase(base)
    var index = 0
    while index < count {
      records[index].destination.assumingMemoryBound(to: StreamValue.self).pointee = .null
      records[index].savedKnownUniqueTail = Self.noKnownUniqueTail
      index &+= 1
    }
    if (state & Self.dynamicStringFlag) != 0 {
      Self.dynamicStringDestPointer(base).pointee.assumingMemoryBound(to: StreamValue.self)
        .pointee = .null
      self.homogeneousStringStorage = UnsafeMutableRawPointer(Self.dynamicStringCell(base))
    }
  }

  @usableFromInline
  @inline(never)
  static func destroyDynamicState(_ storage: UnsafeMutableRawPointer?, state: Int) {
    guard let base = storage else { return }
    let active = state < 0 ? -state : state
    if (active & Self.dynamicStringFlag) != 0 {
      Self.dynamicStringCell(base).deinitialize(count: 1)
    }
    let count = active & Self.dynamicCountMask
    let records = Self.dynamicRecordsBase(base)
    var index = 0
    while index < count {
      if records[index].isArray {
        records[index].cell.assumingMemoryBound(to: StreamArray<StreamValue>.self)
          .deinitialize(count: 1)
      } else {
        records[index].cell.assumingMemoryBound(to: StreamDictionary<StreamValue>.self)
          .deinitialize(count: 1)
      }
      index &+= 1
    }
  }

  @inline(never)
  private static func dynamicMemberTarget(
    _ top: UnsafeMutablePointer<BorrowedFrame>, _ entry: UnsafePointer<StreamFieldEntry>
  ) -> BorrowedFrame? {
    guard entry.pointee.kind == .delegated, let bits = entry.pointee.schemaBits else { return nil }
    let target = BorrowedFrame(
      storage: top.pointee.storage + Int(entry.pointee.offset), schemaBits: bits
    )
    return target.schema.isDynamicValue ? target : nil
  }

  @inline(never)
  private mutating func openKnownStreamStringTarget(
    _ route: _StreamLeafRoute
  ) -> UnsafeMutableRawPointer? {
    guard let top = self.topFrame else { return nil }
    switch route {
    // Constructs in place rather than assigning over `nil`, avoiding an out-of-line destroy per element.
    case .arrayStreamString:
      return top.pointee.storage.assumingMemoryBound(to: StreamArray<StreamString>.self)
        .pointee._openElement(constructing: StreamString())
    case .arrayOptionalStreamString:
      return top.pointee.storage.assumingMemoryBound(to: StreamArray<StreamString?>.self)
        .pointee._openElement(constructing: .some(StreamString()))
    case .dictionaryStreamString:
      guard let pending = self.pendingDictionaryStorage else { return nil }
      self.pendingDictionaryStorage = nil
      return pending
    case .dictionaryOptionalStreamString:
      guard let pending = self.pendingDictionaryStorage else { return nil }
      self.pendingDictionaryStorage = nil
      _streamMaterializeOptional(pending, as: StreamString.self)
      return pending
    default:
      return nil
    }
  }

  @inline(never)
  private mutating func applyKnownBoolean(_ value: Bool, route: _StreamLeafRoute) {
    switch route {
    case .arrayBool:
      guard let top = self.topFrame else { return }
      _ = top.pointee.storage.assumingMemoryBound(to: StreamArray<Bool>.self).pointee
        ._openElement(value)
    case .arrayOptionalBool:
      guard let top = self.topFrame else { return }
      _ = top.pointee.storage.assumingMemoryBound(to: StreamArray<Bool?>.self).pointee
        ._openElement(.some(value))
    case .dictionaryBool:
      guard let storage = self.pendingDictionaryStorage else { return }
      self.pendingDictionaryStorage = nil
      storage.assumingMemoryBound(to: Bool.self).pointee = value
    case .dictionaryOptionalBool:
      guard let storage = self.pendingDictionaryStorage else { return }
      self.pendingDictionaryStorage = nil
      storage.assumingMemoryBound(to: Bool?.self).pointee = .some(value)
    default:
      return
    }
  }

  @inline(never)
  private mutating func applyKnownNull(_ route: _StreamLeafRoute) {
    switch route {
    case .arrayOptionalStreamString:
      guard let top = self.topFrame else { return }
      _ = top.pointee.storage.assumingMemoryBound(to: StreamArray<StreamString?>.self)
        .pointee._openElement(nil)
    case .arrayOptionalBool:
      guard let top = self.topFrame else { return }
      _ = top.pointee.storage.assumingMemoryBound(to: StreamArray<Bool?>.self)
        .pointee._openElement(nil)
    case .arrayOptionalDouble:
      guard let top = self.topFrame else { return }
      _ = top.pointee.storage.assumingMemoryBound(to: StreamArray<Double?>.self)
        .pointee._openElement(nil)
    case .arrayOptionalInt:
      guard let top = self.topFrame else { return }
      _ = top.pointee.storage.assumingMemoryBound(to: StreamArray<Int?>.self)
        .pointee._openElement(nil)
    case .dictionaryOptionalStreamString:
      guard let storage = self.pendingDictionaryStorage else { return }
      self.pendingDictionaryStorage = nil
      storage.assumingMemoryBound(to: StreamString?.self).pointee = nil
    case .dictionaryOptionalBool:
      guard let storage = self.pendingDictionaryStorage else { return }
      self.pendingDictionaryStorage = nil
      storage.assumingMemoryBound(to: Bool?.self).pointee = nil
    default:
      return
    }
  }

  @inline(never)
  private mutating func openKnownDictionaryValue(
    _ storage: UnsafeMutableRawPointer,
    route: _StreamLeafRoute,
    forKey key: Span<UInt8>
  ) -> UnsafeMutableRawPointer {
    switch route {
    case .dictionaryStreamString:
      return storage.assumingMemoryBound(to: StreamDictionary<StreamString>.self).pointee
        ._openValue(
          forKey: key, constructingSome: .some(StreamString()),
          knownUniqueTail: &self.knownUniqueTail
        )
    case .dictionaryOptionalStreamString:
      return storage.assumingMemoryBound(to: StreamDictionary<StreamString?>.self).pointee
        ._openValue(
          forKey: key, constructingSome: .some(.some(StreamString())),
          knownUniqueTail: &self.knownUniqueTail
        )
    case .dictionaryBool:
      return storage.assumingMemoryBound(to: StreamDictionary<Bool>.self).pointee
        ._openValue(forKey: key, initial: false, knownUniqueTail: &self.knownUniqueTail)
    case .dictionaryOptionalBool:
      return storage.assumingMemoryBound(to: StreamDictionary<Bool?>.self).pointee
        ._openValue(forKey: key, initial: .some(false), knownUniqueTail: &self.knownUniqueTail)
    default:
      preconditionFailure("A generic dictionary route reached the closed leaf opener")
    }
  }

  @inline(never)
  private mutating func openKnownSIMDDoubleElement(
    _ route: _StreamLeafRoute
  ) -> StreamContainerDisposition {
    guard let top = self.topFrame else {
      preconditionFailure("A SIMD array element opened with no frame for the array itself")
    }
    switch route {
    case .arraySIMD2Double:
      let storage = top.pointee.storage.assumingMemoryBound(
        to: StreamArray<SIMD2<Double>>.self
      ).pointee.openElement(.zero, knownUniqueTail: &self.knownUniqueTail)
      self.pushSIMDDoubleFrame(storage, _streamSIMD2DoubleSchema, lanes: .simd2Double)
    case .arraySIMD3Double:
      let storage = top.pointee.storage.assumingMemoryBound(
        to: StreamArray<SIMD3<Double>>.self
      ).pointee.openElement(.zero, knownUniqueTail: &self.knownUniqueTail)
      self.pushSIMDDoubleFrame(storage, _streamSIMD3DoubleSchema, lanes: .simd3Double)
    case .arraySIMD4Double:
      let storage = top.pointee.storage.assumingMemoryBound(
        to: StreamArray<SIMD4<Double>>.self
      ).pointee.openElement(.zero, knownUniqueTail: &self.knownUniqueTail)
      self.pushSIMDDoubleFrame(storage, _streamSIMD4DoubleSchema, lanes: .simd4Double)
    case .arrayOptionalSIMD2Double:
      let storage = top.pointee.storage.assumingMemoryBound(
        to: StreamArray<SIMD2<Double>?>.self
      ).pointee.openElement(.some(.zero), knownUniqueTail: &self.knownUniqueTail)
      self.pushSIMDDoubleFrame(storage, _streamSIMD2DoubleSchema, lanes: .simd2Double)
    case .arrayOptionalSIMD3Double:
      let storage = top.pointee.storage.assumingMemoryBound(
        to: StreamArray<SIMD3<Double>?>.self
      ).pointee.openElement(.some(.zero), knownUniqueTail: &self.knownUniqueTail)
      self.pushSIMDDoubleFrame(storage, _streamSIMD3DoubleSchema, lanes: .simd3Double)
    case .arrayOptionalSIMD4Double:
      let storage = top.pointee.storage.assumingMemoryBound(
        to: StreamArray<SIMD4<Double>?>.self
      ).pointee.openElement(.some(.zero), knownUniqueTail: &self.knownUniqueTail)
      self.pushSIMDDoubleFrame(storage, _streamSIMD4DoubleSchema, lanes: .simd4Double)
    default:
      preconditionFailure("A non-SIMD-array route reached the closed SIMD element opener")
    }
    return .stream
  }

  @inline(__always)
  private mutating func pushSIMDDoubleFrame(
    _ storage: UnsafeMutableRawPointer, _ schema: StreamSchema, lanes route: _StreamLeafRoute
  ) {
    guard self.frameEnd < self.frames + Self.frameCapacity else {
      self.pushFrame(BorrowedFrame(storage: storage, schema: schema))
      return
    }
    let bits = StreamRouteBits.pack(leafRoute: route, elementKind: .double, elementOptional: false)
    assert(schema.completedValue == nil && schema.routeBits == bits)
    var frame = BorrowedFrame(storage: storage, schema: schema)
    frame.pendingField = 0
    frame.routeBits = bits
    self.frameEnd.initialize(to: frame)
    self.frameEnd += 1
    self.activeRouteBits = bits
  }

  @inline(never)
  private mutating func appendHomogeneousDouble(_ bytes: Span<UInt8>, info: NumberInfo) {
    guard let value = streamParseDoubleInline(bytes, info: info) else {
      self.recordFailure(.typeMismatch)
      return
    }
    guard let top = self.topFrame else { return }
    top.pointee.storage.assumingMemoryBound(to: StreamArray<Double>.self).pointee
      .appendClosed(value, knownUniqueTail: &self.knownUniqueTail)
  }

  @inline(never)
  private mutating func appendHomogeneousInt(_ bytes: Span<UInt8>, info: NumberInfo) {
    guard let value = Int(streamParsing: bytes, info: info) else {
      self.recordFailure(.typeMismatch)
      return
    }
    guard let top = self.topFrame else { return }
    top.pointee.storage.assumingMemoryBound(to: StreamArray<Int>.self).pointee
      .appendClosed(value, knownUniqueTail: &self.knownUniqueTail)
  }

  // Bumps cursor before conversion to match `knownScalarSlot` on rejection. PROGRESSION.md,
  // "The SIMD lane store bypasses the known-slot resolution".
  @inline(never)
  private mutating func storeSIMDDoubleLane(_ bytes: Span<UInt8>, info: NumberInfo) {
    guard let top = self.topFrame else { return }
    let index = top.pointee.pendingField
    guard index < top.pointee.schema.fixedElementCount else {
      self.recordFailure(.typeMismatch)
      return
    }
    top.pointee.pendingField = index &+ 1
    guard let value = streamParseDoubleInline(bytes, info: info) else {
      self.recordFailure(.typeMismatch)
      return
    }
    (top.pointee.storage + Int(index) &* MemoryLayout<Double>.stride)
      .assumingMemoryBound(to: Double.self).pointee = value
  }

  @inline(never)
  private mutating func applyKnownNumber(_ bytes: Span<UInt8>, info: NumberInfo) {
    guard let (slot, kind) = self.knownScalarSlot() else { return }
    let result = Self.storeNumber(
      kind, optional: StreamRouteBits.elementOptional(self.activeRouteBits), at: slot, bytes, info
    )
    if result != .applied { self.recordFailure(Self.failureReason(for: result)) }
  }

  @inline(never)
  private mutating func applyKnownBoolean(_ value: Bool) {
    guard let (slot, kind) = self.knownScalarSlot() else { return }
    let result = Self.storeBoolean(
      kind, optional: StreamRouteBits.elementOptional(self.activeRouteBits), at: slot, value
    )
    if result != .applied { self.recordFailure(Self.failureReason(for: result)) }
  }

  @inline(never)
  private mutating func applyKnownNull() {
    guard let (slot, kind) = self.knownScalarSlot() else { return }
    let result = Self.storeNull(
      kind, optional: StreamRouteBits.elementOptional(self.activeRouteBits), at: slot
    )
    if result != .applied { self.recordFailure(Self.failureReason(for: result)) }
  }

  @inline(never)
  private mutating func applyNumberNormally(_ bytes: Span<UInt8>, info: NumberInfo) {
    self.withScalarTarget(
      table: { entry, storage, schema in
        switch entry.pointee.kind {
        case .custom: schema.applyNumber(storage, entry.pointee.index, bytes, info)
        case .delegated: Self.delegateNumber(entry, storage, bytes, info)
        default: Self.writeTableNumber(entry, member: storage, bytes, info)
        }
      }
    ) { storage, field, schema in
      schema.applyNumber(storage, field, bytes, info)
    }
  }

  @inline(never)
  private mutating func applyBooleanNormally(_ value: Bool) {
    if self.activeLeafRoute == .arrayStreamValue {
      self.appendDynamicArrayScalar(.bool(value))
      return
    }
    if self.activeLeafRoute == .dictionaryStreamValue {
      self.storeDynamicDictionaryScalar(.bool(value))
      return
    }
    self.withScalarTarget(
      table: { entry, storage, schema in
        switch entry.pointee.kind {
        case .custom: schema.applyBoolean(storage, entry.pointee.index, value)
        case .delegated: Self.delegateBoolean(entry, storage, value)
        default: Self.writeTableBoolean(entry, member: storage, value)
        }
      }
    ) { storage, field, schema in
      schema.applyBoolean(storage, field, value)
    }
  }

  @inline(never)
  private mutating func applyNullNormally() {
    if self.activeLeafRoute == .arrayStreamValue {
      self.appendDynamicArrayScalar(.null)
      return
    }
    if self.activeLeafRoute == .dictionaryStreamValue {
      self.storeDynamicDictionaryNull()
      return
    }
    self.withScalarTarget(
      table: { entry, storage, schema in
        switch entry.pointee.kind {
        case .custom, .container: schema.applyNull(storage, entry.pointee.index)
        case .delegated: Self.delegateNull(entry, storage)
        default: Self.writeTableNull(entry, member: storage)
        }
      }
    ) { storage, field, schema in
      schema.applyNull(storage, field)
    }
  }

  // MARK: Known scalar slots

  @inline(__always)
  private mutating func knownScalarSlot() -> (UnsafeMutableRawPointer, StreamFieldKind)? {
    guard let top = self.topFrame else { return nil }
    let kind = top.pointee.elementKind
    guard kind != .custom else { return nil }
    switch top.pointee.schema.shape {
    case .array:
      if top.pointee.leafRoute.usesFrameElementIndex {
        let index = top.pointee.pendingField
        guard index < top.pointee.schema.fixedElementCount else {
          self.recordFailure(
            top.pointee.leafRoute == .inlineArray ? .capacityExceeded : .typeMismatch
          )
          return nil
        }
        top.pointee.pendingField = index &+ 1
        return (
          top.pointee.storage + Int(index) &* Int(top.pointee.schema.elementStride), kind
        )
      }
      guard let slot = top.pointee.schema.appendElement(top.pointee.storage, -1) else {
        return nil
      }
      return (slot, kind)
    case .dictionary:
      guard let slot = self.pendingDictionaryStorage else { return nil }
      self.pendingDictionaryStorage = nil
      return (slot, kind)
    case .object, .scalar:
      return nil
    }
  }

  // MARK: Table writes

  @inline(__always)
  private static func matchTable(
    _ frame: UnsafeMutablePointer<BorrowedFrame>, _ key: Span<UInt8>
  ) -> Int32 {
    if let index = frame.pointee.schema.fieldIndex {
      return streamMatchFieldIndexed(
        frame.pointee.schema.fieldEntries.unsafelyUnwrapped,
        index: index,
        mask: frame.pointee.schema.fieldIndexMask,
        keyBytes: frame.pointee.schema.fieldKeyBytes.unsafelyUnwrapped,
        key
      )
    }
    return streamMatchField(
      frame.pointee.schema.fieldEntries.unsafelyUnwrapped,
      count: frame.pointee.schema.fieldCount,
      keyBytes: frame.pointee.schema.fieldKeyBytes.unsafelyUnwrapped,
      key
    )
  }

  // `.custom`/`.container` pass the parent object's storage; all other kinds take the member address.
  @inline(__always)
  private static func tableTarget(
    _ entry: UnsafePointer<StreamFieldEntry>,
    _ storage: UnsafeMutableRawPointer,
    _ schemaBits: UnsafeRawPointer
  ) -> ScalarTarget {
    let kind = entry.pointee.kind
    let direct = kind != .custom && kind != .container
    return ScalarTarget(
      storage: direct ? storage + Int(entry.pointee.offset) : storage,
      schemaBits: schemaBits,
      field: entry.pointee.index,
      entry: entry
    )
  }

  @inline(__always)
  private static func storeNumber<T: StreamNumberConvertible>(
    _ type: T.Type,
    at storage: UnsafeMutableRawPointer,
    optional: Bool,
    _ bytes: Span<UInt8>,
    _ info: NumberInfo
  ) -> StreamApplyResult {
    guard let value = T(streamParsing: bytes, info: info) else { return .unsupported }
    if optional {
      storage.assumingMemoryBound(to: T?.self).pointee = value
    } else {
      storage.assumingMemoryBound(to: T.self).pointee = value
    }
    return .applied
  }

  @inline(__always)
  private static func storeNil<T>(
    _ type: T.Type, at storage: UnsafeMutableRawPointer
  ) -> StreamApplyResult {
    storage.assumingMemoryBound(to: T?.self).pointee = nil
    return .applied
  }

  @inline(never)
  private static func writeTableNumber(
    _ entry: UnsafePointer<StreamFieldEntry>,
    member: UnsafeMutableRawPointer,
    _ bytes: Span<UInt8>,
    _ info: NumberInfo
  ) -> StreamApplyResult {
    Self.storeNumber(entry.pointee.kind, optional: entry.pointee.isOptional, at: member, bytes, info)
  }

  // Inlined: outlining cost the SIMD lane path 3% vs a direct Double store.
  @inline(__always)
  private static func storeNumber(
    _ kind: StreamFieldKind,
    optional: Bool,
    at member: UnsafeMutableRawPointer,
    _ bytes: Span<UInt8>,
    _ info: NumberInfo
  ) -> StreamApplyResult {
    switch kind {
    case .int: return Self.storeNumber(Int.self, at: member, optional: optional, bytes, info)
    case .double: return Self.storeNumber(Double.self, at: member, optional: optional, bytes, info)
    case .int64: return Self.storeNumber(Int64.self, at: member, optional: optional, bytes, info)
    case .uint64: return Self.storeNumber(UInt64.self, at: member, optional: optional, bytes, info)
    case .uint: return Self.storeNumber(UInt.self, at: member, optional: optional, bytes, info)
    case .int32: return Self.storeNumber(Int32.self, at: member, optional: optional, bytes, info)
    case .uint32: return Self.storeNumber(UInt32.self, at: member, optional: optional, bytes, info)
    case .int16: return Self.storeNumber(Int16.self, at: member, optional: optional, bytes, info)
    case .uint16: return Self.storeNumber(UInt16.self, at: member, optional: optional, bytes, info)
    case .int8: return Self.storeNumber(Int8.self, at: member, optional: optional, bytes, info)
    case .uint8: return Self.storeNumber(UInt8.self, at: member, optional: optional, bytes, info)
    case .float: return Self.storeNumber(Float.self, at: member, optional: optional, bytes, info)
    case .custom, .bool, .streamString, .container, .delegated:
      return .unsupported
    }
  }

  @inline(never)
  private static func writeTableBoolean(
    _ entry: UnsafePointer<StreamFieldEntry>,
    member: UnsafeMutableRawPointer,
    _ value: Bool
  ) -> StreamApplyResult {
    Self.storeBoolean(entry.pointee.kind, optional: entry.pointee.isOptional, at: member, value)
  }

  @inline(__always)
  private static func storeBoolean(
    _ kind: StreamFieldKind, optional: Bool, at member: UnsafeMutableRawPointer, _ value: Bool
  ) -> StreamApplyResult {
    guard kind == .bool else { return .unsupported }
    if optional {
      member.assumingMemoryBound(to: Bool?.self).pointee = value
    } else {
      member.assumingMemoryBound(to: Bool.self).pointee = value
    }
    return .applied
  }

  @inline(never)
  private static func writeTableNull(
    _ entry: UnsafePointer<StreamFieldEntry>,
    member: UnsafeMutableRawPointer
  ) -> StreamApplyResult {
    Self.storeNull(entry.pointee.kind, optional: entry.pointee.isOptional, at: member)
  }

  @inline(never)
  private static func storeNull(
    _ kind: StreamFieldKind, optional: Bool, at member: UnsafeMutableRawPointer
  ) -> StreamApplyResult {
    guard optional else { return .unsupported }
    switch kind {
    case .int: return Self.storeNil(Int.self, at: member)
    case .double: return Self.storeNil(Double.self, at: member)
    case .int64: return Self.storeNil(Int64.self, at: member)
    case .uint64: return Self.storeNil(UInt64.self, at: member)
    case .uint: return Self.storeNil(UInt.self, at: member)
    case .int32: return Self.storeNil(Int32.self, at: member)
    case .uint32: return Self.storeNil(UInt32.self, at: member)
    case .int16: return Self.storeNil(Int16.self, at: member)
    case .uint16: return Self.storeNil(UInt16.self, at: member)
    case .int8: return Self.storeNil(Int8.self, at: member)
    case .uint8: return Self.storeNil(UInt8.self, at: member)
    case .float: return Self.storeNil(Float.self, at: member)
    case .bool: return Self.storeNil(Bool.self, at: member)
    case .streamString: return Self.storeNil(StreamString.self, at: member)
    case .custom, .container, .delegated:
      return .unsupported
    }
  }

  @inline(never)
  private mutating func openTableString(
    _ entry: UnsafePointer<StreamFieldEntry>,
    _ storage: UnsafeMutableRawPointer
  ) -> StreamApplyResult {
    // Gated on `schemaBits != nil` ahead of the switch so SimplifyCFG keeps a compare chain instead
    // of a jump table.
    if entry.pointee.schemaBits != nil, entry.pointee.kind == .delegated {
      return self.openDelegatedString(entry, storage)
    }
    switch entry.pointee.kind {
    case .streamString:
      if entry.pointee.isOptional {
        _streamMaterializeOptional(storage, as: StreamString.self)
      }
      if entry.pointee.capacity > 0 {
        storage.assumingMemoryBound(to: StreamString.self).pointee
          .streamReserve(utf8ByteCount: Int(entry.pointee.capacity))
      }
      self.homogeneousStringStorage = storage
      self.scalarTarget = nil
      return .applied
    case .custom:
      let target = self.scalarTarget.unsafelyUnwrapped
      let field = entry.pointee.index
      let info = StringInfo(flags: self.stringFlags.union(.begin))
      return target.withSchema { $0.applyString(storage, field, Span(), info) }
    default:
      return .unsupported
    }
  }

  @inline(never)
  private mutating func writeTableString(
    _ entry: UnsafePointer<StreamFieldEntry>,
    frame: UnsafeMutablePointer<BorrowedFrame>,
    _ bytes: Span<UInt8>
  ) -> StreamApplyResult {
    let storage = frame.pointee.storage
    let member = storage + Int(entry.pointee.offset)
    // See `openTableString`.
    if entry.pointee.schemaBits != nil, entry.pointee.kind == .delegated {
      return Self.delegateString(entry, member, bytes, self.stringFlags)
    }
    switch entry.pointee.kind {
    case .streamString:
      if entry.pointee.isOptional {
        _streamMaterializeOptional(member, as: StreamString.self)
      }
      let string = member.assumingMemoryBound(to: StreamString.self)
      if entry.pointee.capacity > 0 {
        string.pointee.streamReserve(utf8ByteCount: Int(entry.pointee.capacity))
      }
      string.pointee.appendWhole(utf8: bytes)
      return .applied
    case .custom:
      return frame.pointee.schema.applyString(
        storage, entry.pointee.index, bytes,
        StringInfo(flags: self.stringFlags.union([.begin, .end]))
      )
    default:
      return .unsupported
    }
  }

  @inline(__always)
  private static func withDelegate<R>(
    _ entry: UnsafePointer<StreamFieldEntry>, _ body: (StreamSchema) -> R
  ) -> R {
    Unmanaged<StreamSchema>.fromOpaque(entry.pointee.schemaBits.unsafelyUnwrapped)
      ._withUnsafeGuaranteedRef(body)
  }

  // Callers check `.delegated` before `writeTableNumber`: putting the check inside prevented
  // inlining integer conversions and added three spills per table number.
  @inline(never)
  private static func delegateNumber(
    _ entry: UnsafePointer<StreamFieldEntry>, _ member: UnsafeMutableRawPointer,
    _ bytes: Span<UInt8>, _ info: NumberInfo
  ) -> StreamApplyResult {
    Self.withDelegate(entry) { $0.applyNumber(member, StreamSchema.wholeValueField, bytes, info) }
  }

  @inline(never)
  private static func delegateBoolean(
    _ entry: UnsafePointer<StreamFieldEntry>, _ member: UnsafeMutableRawPointer, _ value: Bool
  ) -> StreamApplyResult {
    Self.withDelegate(entry) { $0.applyBoolean(member, StreamSchema.wholeValueField, value) }
  }

  @inline(never)
  private mutating func openDelegatedString(
    _ entry: UnsafePointer<StreamFieldEntry>, _ member: UnsafeMutableRawPointer
  ) -> StreamApplyResult {
    let schemaBits = entry.pointee.schemaBits.unsafelyUnwrapped
    let isDynamic = Unmanaged<StreamSchema>.fromOpaque(schemaBits)._withUnsafeGuaranteedRef {
      if $0.isDynamicValue {
        $0.prepareRoot(member)
        return true
      }
      return false
    }
    if isDynamic {
      self.scalarTarget = nil
      self.openDynamicString(member)
      return .applied
    }
    let target = ScalarTarget(
      storage: member, schemaBits: schemaBits,
      field: StreamSchema.wholeValueField, entry: nil
    )
    self.scalarTarget = target
    let info = StringInfo(flags: self.stringFlags.union(.begin))
    return target.withSchema { $0.applyString(member, StreamSchema.wholeValueField, Span(), info) }
  }

  @inline(never)
  private static func delegateString(
    _ entry: UnsafePointer<StreamFieldEntry>, _ member: UnsafeMutableRawPointer,
    _ bytes: Span<UInt8>, _ flags: StringInfo.Flags
  ) -> StreamApplyResult {
    Self.withDelegate(entry) {
      $0.applyString(
        member, StreamSchema.wholeValueField, bytes, StringInfo(flags: flags.union([.begin, .end]))
      )
    }
  }

  @inline(never)
  private static func delegateNull(
    _ entry: UnsafePointer<StreamFieldEntry>, _ member: UnsafeMutableRawPointer
  ) -> StreamApplyResult {
    Self.withDelegate(entry) { $0.applyNull(member, StreamSchema.wholeValueField) }
  }


  private mutating func resolveScalarTarget() -> ScalarTarget? {
    guard let top = self.topFrame else {
      guard !self.started else { return nil }
      guard self.rootSchema.shape == .scalar else {
        self.recordFailure(.typeMismatch)
        return nil
      }
      return ScalarTarget(
        storage: self.root,
        schemaBits: Unmanaged.passUnretained(self.rootSchema).toOpaque(),
        field: StreamSchema.wholeValueField,
        entry: nil
      )
    }
    switch top.pointee.schema.shape {
    case .array:
      guard let (slot, bits) = self.openElementSlot(top, dictionary: false) else { return nil }
      return ScalarTarget(
        storage: slot, schemaBits: bits, field: StreamSchema.wholeValueField, entry: nil
      )
    case .object:
      guard top.pointee.pendingField >= 0 else { return nil }
      if top.pointee.schema.keyRouting == .table {
        let entry = top.pointee.schema.fieldEntries.unsafelyUnwrapped + Int(top.pointee.pendingField)
        return Self.tableTarget(entry, top.pointee.storage, top.pointee.schemaBits)
      }
      return ScalarTarget(
        storage: top.pointee.storage, schemaBits: top.pointee.schemaBits,
        field: top.pointee.pendingField, entry: nil
      )
    case .dictionary:
      guard let (slot, bits) = self.openElementSlot(top, dictionary: true) else { return nil }
      return ScalarTarget(
        storage: slot, schemaBits: bits, field: StreamSchema.wholeValueField, entry: nil
      )
    case .scalar:
      return ScalarTarget(
        storage: top.pointee.storage, schemaBits: top.pointee.schemaBits,
        field: StreamSchema.wholeValueField, entry: nil
      )
    }
  }

  private mutating func withScalarTarget(
    table: (UnsafePointer<StreamFieldEntry>, UnsafeMutableRawPointer, StreamSchema) -> StreamApplyResult,
    _ body: (UnsafeMutableRawPointer, Int32, StreamSchema) -> StreamApplyResult
  ) {
    guard let target = self.resolveScalarTarget() else { return }
    let result =
      if let entry = target.entry {
        target.withSchema { table(entry, target.storage, $0) }
      } else {
        target.withSchema { body(target.storage, target.field, $0) }
      }
    if result != .applied {
      self.recordFailure(Self.failureReason(for: result))
    }
  }

  @usableFromInline
  static func failureReason(for result: StreamApplyResult) -> StreamSinkFailure.Reason {
    switch result {
    case .capacityExceeded: .capacityExceeded
    case .conversionFailed: .conversionFailed
    default: .typeMismatch
    }
  }

  @usableFromInline
  mutating func recordFailure(_ reason: StreamSinkFailure.Reason) {
    guard self.streamFailure == nil else { return }
    self.streamFailure = StreamSinkFailure(reason: reason)
  }

  // Built from raw bits: referencing the global retained/released per ignored container.
  @usableFromInline
  var ignoredFrame: BorrowedFrame {
    BorrowedFrame(storage: self.root, schemaBits: ignoredStreamSchemaBits)
  }
}

@usableFromInline let ignoredStreamSchema = StreamSchema(shape: .object)
@usableFromInline nonisolated(unsafe) let ignoredStreamSchemaBits = UnsafeRawPointer(
  Unmanaged.passUnretained(ignoredStreamSchema).toOpaque()
)

extension PartialSink {
  /// Creates a sink that writes into the value at `root`, routed by the schema its type declares.
  ///
  /// `root` must point to an initialized value, which has to stay at that address for the sink's
  /// lifetime.
  public init<Root: StreamPartial>(root: UnsafeMutablePointer<Root>, validatedUTF8: Bool = false) {
    self.init(
      root: UnsafeMutableRawPointer(root), schema: Root.streamSchema, validatedUTF8: validatedUTF8
    )
  }
}
