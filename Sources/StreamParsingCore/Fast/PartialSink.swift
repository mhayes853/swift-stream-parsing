// A frame whose schema is borrowed, so nothing the sink holds retains and push/pop is a store and a
// decrement. Sound because every schema a frame can carry is owned by one that outlives it: a child
// the parent's field table or `children` holds, a container's element schema, a converted value's
// source, `rootSchema`, `ignoredStreamSchema`. A `StreamFrame` names its schema by position in the
// entering schema's `children` for exactly that reason. PROGRESSION.md, "Routing: frames
// borrow their schema".
@usableFromInline
struct BorrowedFrame {
  @usableFromInline var storage: UnsafeMutableRawPointer
  @usableFromInline unowned(unsafe) var schema: StreamSchema
  @usableFromInline var pendingField: Int32
  // In the 24-byte frame's padding: the schema's `routeBits` (leaf route, element kind and
  // optionality), copied when a container opens so a scalar tests a word on the frame rather than
  // chasing cold leaf metadata.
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

  // From a schema's object address, as the field table and a container schema hold it. The bits
  // become the unowned field directly; no reference is formed, so nothing is retained.
  @usableFromInline
  @inline(__always)
  init(storage: UnsafeMutableRawPointer, schemaBits: UnsafeRawPointer) {
    self.storage = storage
    self.schema = unsafeBitCast(schemaBits, to: StreamSchema.self)
    self.pendingField = -1
    self.routeBits = 0
  }

  // The unowned field back out as bits, for a `ScalarTarget` built from a frame: a bitcast is
  // a plain load, where `Unmanaged.passUnretained` of the field would first form a guaranteed
  // reference — which is the retain this type exists to avoid.
  @usableFromInline
  @inline(__always)
  var schemaBits: UnsafeRawPointer { unsafeBitCast(self.schema, to: UnsafeRawPointer.self) }

  // The zero-ARC closure call, same idiom as `ScalarTarget.withSchema`: a stored closure called
  // off the unowned field directly is copied first — a retain and a release of its context box
  // per call. Inside the guaranteed-ref scope the property call borrows.
  @usableFromInline
  @inline(__always)
  func withSchema<R>(_ body: (StreamSchema) -> R) -> R {
    Unmanaged<StreamSchema>.fromOpaque(self.schemaBits)._withUnsafeGuaranteedRef(body)
  }
}

// At file scope on purpose: nested in a generic `PartialSink`, its metadata depended on `Root` and
// `scalarTarget = nil` lowered to a value-witness destroy (20-30% on every string element). Kept
// here so re-introducing a type parameter cannot re-create the trap.
@usableFromInline
struct ScalarTarget {
  var storage: UnsafeMutableRawPointer
  // Raw bits, not a reference of any strength. Measured: a strong field made `scalarTarget = nil`
  // a value-witness destroy (4% of a small typed parse); `unowned(unsafe)` moved the retain/release
  // to every scalar use (4-5% byte-fed). Bits read through `Unmanaged` are +0; the root schema the
  // sink holds strong owns the graph.
  var schemaBits: UnsafeRawPointer
  var field: Int32

  // The only zero-ARC read: a computed strong `schema` costs a retain/release per scalar token;
  // the guaranteed-ref scope hands the reference over borrowed.
  @inline(__always)
  func withSchema<R>(_ body: (StreamSchema) -> R) -> R {
    Unmanaged<StreamSchema>.fromOpaque(self.schemaBits)._withUnsafeGuaranteedRef(body)
  }
  // The table entry the target came from, or nil for a target the closures apply: an array
  // element, a dictionary value, a scalar root, or a `custom`/`container` field. For a table
  // target `storage` is already the member's address.
  var entry: UnsafePointer<StreamFieldEntry>?
}

// One open `StreamValue` container on the sink's dynamic stack: where the container will be written
// back, which cell holds it while open, its frame's byte offset from `frames` (so closing compares
// a single pointer difference rather than dividing by the 24-byte frame stride), and whether it is
// an array or an object.
@usableFromInline
struct DynamicContainerRecord {
  @usableFromInline var destination: UnsafeMutableRawPointer
  @usableFromInline var cell: UnsafeMutableRawPointer
  // The parent container's `knownUniqueTail` before this child opened, restored on close so
  // nested containers (Canada's 56K coordinate pairs, CITM's arrays of objects) do not force
  // `swift_isUniquelyReferenced` on every enclosing element. Cleared by `unsealDynamicState()`.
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

// Routes parse events into a value described by a `StreamSchema`. Frames point into the value:
// only the innermost open container is mutated, and each holds its open element inline at a fixed
// offset, so neither an outer append nor a copy between parse calls invalidates a frame. Not
// generic over the root: a phantom parameter cost ~30% in metadata accessors on the table route.

/// A ``StreamParseSink`` that writes the tokens it receives into a value, routed by a
/// ``StreamSchema``.
///
/// ``PartialsStream`` owns one. Build your own to parse into a value without the stream around it,
/// feeding it from a ``JSONParser``.
public struct PartialSink: ~Copyable, StreamParseSink {
  // Strings accumulate into `StreamString`, paying per chunk call rather than per byte copied --
  // the sink escaped-value coalescing (`JSONParser.coalescedEscapedStringTail`) was built for.
  public private(set) var streamFailure: StreamSinkFailure?

  @usableFromInline var root: UnsafeMutableRawPointer
  @usableFromInline var rootSchema: StreamSchema
  @usableFromInline var started = false
  // The top frame's `routeBits`, cached next to `started`, so the common scalar route tests a
  // fixed word rather than calling out to rediscover the top frame and its schema.
  @usableFromInline var activeRouteBits: UInt32 = 0
  @usableFromInline var activeLeafRoute: _StreamLeafRoute {
    StreamRouteBits.leafRoute(self.activeRouteBits)
  }
  // Non-zero when a scalar arriving at the top frame has a typed slot: an element, value or
  // lane of a kind the table writes.
  @usableFromInline var activeElementKindBits: UInt32 {
    self.activeRouteBits & StreamRouteBits.elementKindMask
  }
  // The slot `enterKey` opened for the value after the last dictionary key, written through the
  // dictionary schema's `elementSchema`. Consumed by the value that follows.
  @usableFromInline var pendingDictionaryStorage: UnsafeMutableRawPointer?

  // The address of a `StreamArray` tail block this parse call has already proved unique, so the
  // number and fixed-width element appends skip the runtime uniqueness call on it; see
  // `StreamArray.nextSlot(knownUniqueTail:)` for why that holds within a call. Forgotten by
  // `commit()` -- the end of every parse call, and so before any copy a caller can take -- by
  // `reset()`, and after an `onFieldRecognized` hook, which runs mid-call. A driver that feeds this sink without a parser must call `commit()` before
  // copying the destination.
  @usableFromInline var knownUniqueTail: UInt = PartialSink.noKnownUniqueTail

  // Never an object address, and never equal to the zero a missing tail reads as.
  @usableFromInline static var noKnownUniqueTail: UInt { 1 }

  // The frame stack: one fixed allocation (the parser caps depth), sparing `key(_:)` the uniqueness
  // and bounds checks an `Array` charged per key. Capacity is the cap plus one: the cap is checked
  // *after* the sink is told a container opened, so the rejected depth's frame arrives first.
  @usableFromInline let frames: UnsafeMutablePointer<BorrowedFrame>
  // One past the top frame, `frames` when the stack is empty. Stored instead of a count: a frame is
  // 24 bytes, so `frames + (count - 1)` was a `mov #24` and a three-cycle `madd` at the head of
  // every entry point, on the chain to the top frame's schema. From the end pointer the top frame's
  // fields are negative offsets of a plain load. Same slot in the sink, same frame addresses.
  @usableFromInline var frameEnd: UnsafeMutablePointer<BorrowedFrame>

  // Frames there was no room for, kept balanced for a caller that catches the depth error and keeps
  // feeding. Only containers past the *first* overflow count: that one is pushed as `ignoredFrame`
  // into the reserved slot, because `key(_:)` and the scalar entries have no depth test and would
  // otherwise write an over-deep key into the parent.
  @usableFromInline var droppedFrameCount = 0

  @usableFromInline
  static var frameCapacity: Int { JSONParser.maximumDepth + 1 }

  // Derived, for the paths that need a depth -- completed values, `deinit`, `reset` -- none of
  // which runs more than once per container.
  @usableFromInline
  var frameCount: Int { self.frames.distance(to: self.frameEnd) }

  // One slot past every frame a legal document can produce, reserved for the ignored frame that
  // absorbs an over-deep subtree. Nothing the parser feeds ever reaches it -- the parser rejects
  // the depth first -- so it costs one 24-byte frame in an allocation that already exists.
  @usableFromInline
  static var overflowCapacity: Int { Self.frameCapacity + 1 }

  // A document whose root is an array, a dictionary or a bare scalar is as valid as one rooted
  // in an object, so the root's shape comes from its schema rather than from a constraint.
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
    // Before the frames go: a `StreamValue` container or string still open lives in `dynamicStorage`.
    if self.dynamicState != 0 {
      Self.destroyDynamicState(self.dynamicStorage, state: self.dynamicState)
      self.dynamicState = 0
    }
    // Frames are trivially destroyable, so this is bookkeeping rather than work — kept in the
    // same shape as `deinit` so a frame that ever grows a non-trivial field is still correct.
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
  //
  // `@inlinable`, and the write-back behind a `@usableFromInline` call: the parser commits after
  // every byte of a byte-fed string, and a body the client cannot see is a call there.
  // `dynamicState > 0` holds only when dynamic state is open and unsealed (dirty): a typed parse
  // leaves it 0, and a sealed dynamic parse leaves it negative so whitespace/key/number-digit
  // bytes skip sealing altogether.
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
    // `<`, not `!=`: once the ignored frame fills the overflow slot, `frameEnd` sits one past
    // `frameCapacity`, and an equality test would let the next container push out of bounds.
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
      // Objects use this field for a matched member. A fixed-width array has no keys, so the same
      // four bytes are its element cursor without increasing the 24-byte frame.
      frame.pendingField = 0
    }
    self.frameEnd.initialize(to: frame)
    self.frameEnd += 1
    self.activeRouteBits = frame.routeBits
  }

  // The cold half of `pushFrame`, outlined so the depth check stays a predicted-not-taken branch
  // over a call rather than inlining the overflow bookkeeping into every container open.
  @usableFromInline
  @inline(never)
  mutating func pushOverflowFrame() {
    self.recordFailure(.depthExceeded)
    guard self.frameEnd < self.frames + Self.overflowCapacity else {
      // Already inside an ignored subtree: the top frame discards, so deeper containers only have
      // to stay balanced against `popFrame`.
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
    // A SIMD element of a `[SIMD2/3/4<Double>]` opens here with no call when its slot is ready, as
    // `number` stores a lane; the full open is a tail call.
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

  // The element open and frame push of `openKnownSIMDDoubleElement` for a non-optional element,
  // when neither needs a call: room on the frame stack, and an element slot `openElementIfReady`
  // can fill. The frame's schema is the array schema's element schema -- the exact SIMD schema, the
  // only one whose route maps to this array route -- so the global's lazy accessor stays off the
  // path. False, with nothing changed, otherwise.
  @inline(__always)
  private mutating func openSIMDDoubleElementIfReady<Vector: SIMD>(
    _ type: Vector.Type, lanes route: _StreamLeafRoute
  ) -> Bool where Vector.Scalar == Double {
    // The route word is the top frame's, so the stack is not empty.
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
    // A `SIMD2/3/4<Double>` lane frame (Canada's every coordinate pair): the route word says it is
    // the top frame, so nothing was dropped above it, and the arity is the route's rather than a
    // load through the frame's schema. The pop is `popFrame`'s with those two tests settled, and
    // with no completed value pending it makes no call, so this path needs no frame; anything
    // else is a tail call.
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
      // A fixed array -- an `InlineArray`, a SIMD vector -- that closes short of its arity.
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
      // A container under an unknown object key is ignored. Every other missing target describes
      // a known destination whose schema cannot accept a container — that stays `.stream` so the
      // failure just recorded surfaces at the opening bracket, exactly as before.
      if hasKnownDestination {
        self.recordFailure(.typeMismatch)
        self.pushFrame(self.ignoredFrame)
        return .stream
      }
      // The ignored frame is pushed even though the answer is `.skip`: the disposition is
      // advisory, so the interior may still arrive (a deliverer that cannot skip), and the
      // matching end call always does. Either way the frame is popped exactly once.
      self.pushFrame(self.ignoredFrame)
      return .skip
    }
    guard target.schema.shape.canHold(container: shape) else {
      // A `StreamValue` holds whichever container arrives; every other schema that gets here
      // has just been handed a shape it cannot hold.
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

  // The slot for the next element of the array frame at `top`: addressed from the cursor when
  // the schema declares a stride, opened by the schema's `appendElement` otherwise.
  @inline(__always)
  private static func openElement(
    _ top: UnsafeMutablePointer<BorrowedFrame>, _ index: Int32
  ) -> UnsafeMutableRawPointer? {
    let stride = top.pointee.schema.elementStride
    if stride != 0 {
      return top.pointee.storage + Int(index) &* Int(stride)
    }
    // In a guaranteed-ref scope, as in `ScalarTarget.withSchema`: loading `appendElement` off the
    // unowned schema copied the closure, a retain/release per element.
    return Unmanaged<StreamSchema>.fromOpaque(top.pointee.schemaBits)._withUnsafeGuaranteedRef {
      $0.appendElement(top.pointee.storage, index)
    }
  }

  // The array and dictionary arms `valueTarget` and `resolveScalarTarget` share: open the next
  // element slot and pair it with the element schema. `dictionary` is a literal at all four call
  // sites, so each copy folds to the arm it asked for.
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
        // More elements than the fixed array declares: bounded storage overflowing. An array
        // that closes *short* of its arity is still a mismatch, checked in `endArray`.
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
    // A slot with nothing to describe it -- a hand-written schema that declared no element
    // schema -- is a destination the sink cannot write, and is ignored.
    guard let bits = top.pointee.schema.elementSchemaBits else { return nil }
    return (slot, bits)
  }

  // The frame a value is written through, appending an array element first. Whether that frame
  // can hold the arriving value is the caller's question.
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
        // A scalar member cannot hold a container; the caller reads nil against a known
        // destination as the mismatch it is. The exception is a `StreamValue` member, which is
        // `delegated` for its scalars and entered here for its containers.
        guard entry.pointee.kind == .container else { return Self.dynamicMemberTarget(top, entry) }
        // The entry names the child's schema: the frame is the member's address and that schema,
        // once the member is prepared -- an optional materialised, a capacity reserved. No
        // closure for a member that needs neither, and never a `StreamFrame` to lower.
        if let bits = entry.pointee.schemaBits {
          let member = top.pointee.storage + Int(entry.pointee.offset)
          if entry.pointee.hasPrepare {
            // Through a guaranteed reference to the box: a closure loaded out of the table's
            // memory was a copy, a retain/release around every call. See `_StreamFieldPrepareBox`.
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

  // One load and one switch over the schema's precomputed routing. `ignore` spares the closure call
  // (load, retain, indirect call, release) on frames over undeclared subtrees, which see most keys
  // of a partly modelled document -- 52% of `twitter.json`'s.
  //
  // Outlined on purpose: frameless, it is small enough that the walk inlined it, which grew
  // `consumeStructuralBlocks<PartialSink>` from 1383 to 1550 instructions and cost every typed row.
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

  // `matchTable` for `key`, writing the result. The scan stops at the first entry whose first word
  // and length match; a key of at most a word is then matched, and a longer one hands its tail to
  // `matchTableKeyTail`. Nothing in the scan is a call, so `key` keeps no frame: with the tail
  // compare called from inside the loop, nine values lived across it and `key` saved twelve
  // registers per key for every arm.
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

  // The rest of `matchTableKey` for a key longer than a word, from its first candidate: the tail
  // compare is inline here, so the walk is a leaf too.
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

  // `streamFieldTailMatches`'s compare, inline: the key is longer than a word and its first word
  // already matched, so words from offset 8, then the last word ending at both keys' ends.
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

  // `key`'s arms that call out, each outlined so `key` itself does not save the registers they
  // need.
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
      // No storage yet only for a typed `[String: StreamValue]` that has held no container.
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
    // The key span does not outlive this call, so the value's slot is opened now rather than
    // remembered and opened when the value arrives.
    // Read through the frame each time, not bound to a local: a local passed to `enterKey` kept the
    // schema alive across the call, a retain per dictionary entry. In place it is a borrow.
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
      // The hook is caller code running on the partial mid-call, and may copy a member.
      self.knownUniqueTail = Self.noKnownUniqueTail
    case .table, .dictionary, .ignore:
      // `key` handles these before calling here.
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
      // A table member: materialised and reserved here, appended to in place by the chunks.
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
    // The empty span both materializes the destination and settles whether it accepts strings at
    // all, so a mismatch is reported at the opening quote rather than at the first chunk.
    let info = StringInfo(flags: self.stringFlags.union(.begin))
    let result = target.withSchema { $0.applyString(target.storage, target.field, Span(), info) }
    if result != .applied {
      self.scalarTarget = nil
      self.recordFailure(Self.failureReason(for: result))
    }
  }

  // An element, value or lane of a kind the table knows: a string slot is opened in place and
  // the chunks append to it; any other kind cannot hold a string. Outlined so `stringBegin`'s
  // object path keeps its instruction stream; inlined, it doubled the function.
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
    // Deliberately not a branch. Measured: checking the result here cost Twitter discarding 8.7%
    // (the compare kept the schema live and broke the tail call); the `max` fold is at parity, and
    // sticky since `applied` is zero. The failure surfaces at the closing quote, same token.
    // PROGRESSION.md, "The chunk check that cost 8.7%".
    let info = StringInfo(flags: self.stringFlags)
    let result = target.withSchema { $0.applyString(target.storage, target.field, bytes, info) }
    self.stringResultRaw = max(self.stringResultRaw, result.rawValue)
  }

  public mutating func stringEnd() {
    if _slowPath(self.dynamicState != 0) {
      if self.closeDynamicStringIfOpen() { return }
    }
    // The closing quote's call, which a destination that already refused a chunk does not get.
    if self.stringResultRaw == 0, let target = self.scalarTarget {
      let info = StringInfo(flags: self.stringFlags.union(.end))
      let result = target.withSchema { $0.applyString(target.storage, target.field, Span(), info) }
      self.stringResultRaw = result.rawValue
    }
    self.homogeneousStringStorage = nil
    self.scalarTarget = nil
    // Once per string value rather than per chunk, which is what makes the fold above worth it.
    if self.stringResultRaw != 0 {
      self.recordFailure(
        Self.failureReason(for: StreamApplyResult(rawValue: self.stringResultRaw)!)
      )
      self.stringResultRaw = 0
    }
  }

  // The whole-string form: a table entry writes the member in place, a matched field takes the
  // string in one call carrying both `.begin` and `.end`. Elements, dictionary values and roots
  // unroll into the chunked triple.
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
      // Clear what `stringBegin` set, as `stringEnd` would minus the report: left live, a driver
      // that keeps feeding after a recorded failure routes the next string to this destination.
      self.homogeneousStringStorage = nil
      self.scalarTarget = nil
      self.stringResultRaw = 0
      return
    }
    if bytes.count > 0 { self.stringChunk(bytes) }
    self.stringEnd()
  }

  // The three homogeneous routes (`[Double]`, `[Int]`, a `SIMD2/3/4<Double>` lane) finish here when
  // the token converts exactly and the slot is ready -- room in a tail this call already proved
  // unique, a lane inside the vector's arity -- with no call on that path, so `number` needs no
  // frame. Everything else, including those routes' own misses, is a tail call into an outlined
  // full path that repeats the work from the start. Before, the object arms inline here made every
  // element pay a twelve-register prologue, and the conversion was two more frames.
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
    // `simd2Double ... simd4Double` are contiguous, and the arity is the distance from two below.
    let lane = route.rawValue &- _StreamLeafRoute.simd2Double.rawValue
    if lane < 3 {
      self.storeSIMDDoubleLaneByKernel(bytes, info: info)
      return
    }
    #if arch(arm64)
      // On arm64, `StreamArray<StreamValue>` and `StreamDictionary<StreamValue>` numbers tail-call
      // directly instead of bouncing through `numberRouted`. Kept off x86-64 where adding a branch
      // to `PartialSink.number` shifted loop alignment on Canada.
      if route == .arrayStreamValue {
        self.appendDynamicArrayNumberFast(bytes, info: info)
        return
      }
      if route == .dictionaryStreamValue {
        self.storeDynamicDictionaryNumber(bytes, info: info)
        return
      }
    #endif
    // SIMD lanes included: the frame carries the lane kind and the schema the lane stride.
    if self.activeElementKindBits != 0 {
      self.applyKnownNumber(bytes, info: info)
      return
    }
    self.numberRouted(bytes, info: info)
  }

  // A SIMD lane, converted by Eisel-Lemire first rather than after Clinger's `<= 2^53` test: the
  // lanes are coordinates, and in Canada 9% of them are exact at random positions, so that test
  // mispredicted on the way to the kernel 91% of them need anyway. Call-free when the kernel answers
  // and the lane is inside the arity; anything else is a tail call into the full lane path.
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

  // The object and closure number routes, outlined so `number` is entered with no frame: inline,
  // the table arm's twelve-register frame was paid by every `[Double]` element and SIMD lane too.
  // The entry tail-calls this, and the typed slots (`applyKnownNumber`) directly.
  @inline(never)
  private mutating func numberRouted(_ bytes: Span<UInt8>, info: NumberInfo) {
    // A scalar under an object frame always directly follows its key, so the matched field is
    // fresh and the value is a typed store at the member's offset: no frame resolution, no
    // `ScalarTarget`.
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
      // The pairing, as in `number` above.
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
      // The pairing, as in `number` above. `container` joins `custom` on the closure route: a
      // null for a container member nils the optional through the schema.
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

  // The open string value's worst result so far, as a raw value so chunks can fold into it
  // without branching. Read and reset once per value in `stringEnd`.
  @usableFromInline var stringResultRaw: UInt8 = 0

  // `.validatedUTF8` when the producer vouches for its string bytes, else empty; folded into the
  // `StringInfo` of every string call. Configuration, so `reset()` keeps it.
  @usableFromInline var stringFlags: StringInfo.Flags = []

  // Kept after the existing hot fields. Ordinary parsing never allocates this stack.
  @usableFromInline var completedValues: [_StreamPendingCompletedValue] = []

  // MARK: Dynamic values
  //
  // A `StreamValue` learns its shape from the token that arrives, and it is an enum: its string,
  // array and object cases are `indirect`, so each payload lives in a compiler-owned box with no
  // address to point a frame at. Open containers and an open chunked string therefore live beside
  // the value in one sink-owned allocation (`dynamicStorage`), allocated on first dynamic use and
  // kept across `reset()`:
  //
  //   [0]               destination pointer of the open dynamic string (`UnsafeMutableRawPointer`)
  //   [16]              open dynamic `StreamString` cell
  //   [recordsOffset]   `frameCapacity` `DynamicContainerRecord`s (stack indexed by `0..<count`)
  //   [cellsOffset]     `frameCapacity` container cells (`StreamArray` / `StreamDictionary`)
  //   [shapesOffset]    `StreamDictionaryShape.cacheCount` key lists of closed objects, which the
  //                     objects after them adopt (`StreamDictionary._openValue(forKey:shapes:)`).
  //                     Not part of the open state: kept across `reset()`, since a reused sink
  //                     mostly sees the shapes it saw last time, and released only in `deinit`.
  //
  // `dynamicState` packs the stack count (bits 0..7) and open-string flag (bit 8) into one signed
  // word:
  //   - `0`: nothing dynamic is open.
  //   - `> 0`: unsealed (dirty) — `commit()` writes open string and containers back into their
  //     `StreamValue` destinations (innermost first) and negates `dynamicState`.
  //   - `< 0`: sealed — destinations already hold copies from the last `commit()`. `commit()` does
  //     nothing until a dynamic route actually mutates state, which lazily unseals (`dynamicState =
  //     -dynamicState` and drops the sealed copies so the live cells stay uniquely referenced).
  //
  // Because unsealing is lazy on dynamic routes only, `StreamParseSink` needs no `resume()` call
  // and typed parses pay zero per-call checks outside `commit()`. Whitespace, key bytes, number
  // digits and literal bytes in byte-fed `StreamValue` input also skip sealing/unsealing.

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

  // Out of line: once per sink.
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

  // Writes `newValue` into a `StreamValue` slot without calling the out-of-line destroy witness
  // when the slot currently holds `.null` (every fresh dictionary value, array element, and open
  // container destination on the non-repeated path).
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

  // Opens a `StreamValue` container at root, on a typed struct member, or in an optional element.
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
    // An optional slot is materialised, so the write-back assigns over a value that is there.
    Unmanaged<StreamSchema>.fromOpaque(schemaBits)._withUnsafeGuaranteedRef {
      $0.prepareRoot(storage)
    }
    self.pushDynamicContainerFrame(destination: storage, shape: shape)
    return .stream
  }

  // Opens a nested `StreamValue` container directly from an enclosing `StreamArray<StreamValue>`
  // or `StreamDictionary<StreamValue>` without `valueTarget` or schema closures.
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

  // Closes the top frame when its route is `.arrayStreamValue` or `.dictionaryStreamValue`.
  // Falls through to `popFrame()` when the container is a typed `[StreamValue]` /
  // `[String: StreamValue]` rather than an open dynamic container cell.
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

  // Opens a chunked `StreamValue` string in the sink's string cell and points
  // `homogeneousStringStorage` at it so every chunk appends in place without re-boxing.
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

  // Reached when a byte-fed or cross-chunk dynamic string was sealed by the prior `commit()`
  // (which cleared `homogeneousStringStorage` so typed strings stay untouched). Unseals and
  // appends in place.
  @inline(never)
  private mutating func appendSealedDynamicStringChunk(_ bytes: Span<UInt8>) {
    self.unsealDynamicState()
    if let storage = self.homogeneousStringStorage {
      storage.assumingMemoryBound(to: StreamString.self).pointee
        .streamAppend(utf8: bytes, info: StringInfo())
    }
  }

  // Moves an open dynamic string out of its cell into its `StreamValue` destination. Returns true
  // when a dynamic string was closed.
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
  // Frameless fast path for `StreamArray<StreamValue>` numbers on arm64: checks that a unique tail
  // with room is already live *before* parsing the number (so element 0 of a fresh array, like
  // half of Canada's coordinate pairs, does not parse twice), then stores exact ints, Clinger
  // doubles or Eisel-Lemire doubles directly into the slot. Everything else tail-calls
  // `appendDynamicArrayNumber`.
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

  // Whole-value scalar routes for `StreamArray<StreamValue>` and `StreamDictionary<StreamValue>`:
  // bypass `resolveScalarTarget`, schema closures, `pending` round-trips (arrays append directly
  // via `knownUniqueTail`), and the `stringBegin`/`stringChunk`/`stringEnd` triple. Obtaining one
  // trivial slot and initialising the chosen trivial case directly avoids both duplicating
  // `nextSlot` and marking the block non-trivial, so number-only blocks skip `swift_arrayDestroy`.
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

  // Called only with trivial `StreamValue` cases (`.bool`, `.null`), so trivial blocks stay trivial.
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

  // A fresh dictionary entry already starts at `.null`, so a non-repeated `null` value only clears
  // `pendingDictionaryStorage` without writing or destroying the slot.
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

  // Innermost first: the open string (if any) into its destination, then each open container into
  // its destination. Clears `homogeneousStringStorage` when an open string is sealed so the next
  // `stringChunk` lazily unseals before appending.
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

  // Drops the copies `sealDynamicState` left in every open destination (outermost first) so each
  // live cell is uniquely referenced again, and restores `homogeneousStringStorage` for an open
  // string.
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

  // For `reset()` and `deinit`: drops any open string and open containers left in `dynamicStorage`.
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

  // A `delegated` member whose schema is a `StreamValue`'s, as a frame over the member: the one
  // scalar-kinded entry a container can enter. Nil for every other entry, which is the mismatch
  // `valueTarget` answered here before.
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
    // Constructed in the space the closed element vacates. `_openElement(_:)` re-marked the box
    // `nil` and then assigned over it, destroying that `nil` out of line through the optional's
    // metadata on every element.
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
    // Initialised over the `nil` the drain leaves, as `_openElement(constructing:)` does for an
    // element: assigning destroyed that `nil` out of line through the optional's metadata.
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

  // Returns `.stream`, so `beginArray` tail-calls it.
  @inline(never)
  private mutating func openKnownSIMDDoubleElement(
    _ route: _StreamLeafRoute
  ) -> StreamContainerDisposition {
    // `activeRouteBits` is zero with an empty stack, so the top frame is this array. Asserted, not
    // tolerated: returning without pushing would let the matching `endArray` pop the parent.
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

  // `pushFrame` for one of the three exact SIMD schemas, with what it would read off the schema
  // written as constants: they carry no completed value, their route word is fixed, and a lane
  // frame's cursor starts at zero. Leaves only the depth test, whose overflow arm is `pushFrame`'s.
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

  // The full `[Double]` element path, tail-called by `number` when its call-free attempt declines:
  // a token past Clinger's tier, a tail to seal, grow or prove unique, an open element to drain.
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

  // The full `[Int]` element path, on the same terms as `appendHomogeneousDouble`. (Inlined into
  // `number` it needed `@_transparent` to stay there; outlined, the fast path above replaced it.)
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

  // The lane store for a `SIMD2/3/4<Double>` frame (Canada's coordinates). These routes exist only
  // for non-optional `.double` elements, so `knownScalarSlot` and `storeNumber`'s twelve-way switch
  // collapse to a bounds check and a scaled store. The cursor is bumped before the conversion so a
  // refused token leaves the frame where `knownScalarSlot` would. The full path; `number` stores an
  // exact lane itself and tail-calls this for the rest (Canada: the 91% past 2^53).
  @inline(never)
  private mutating func storeSIMDDoubleLane(_ bytes: Span<UInt8>, info: NumberInfo) {
    guard let top = self.topFrame else { return }
    let index = top.pointee.pendingField
    guard index < top.pointee.schema.fixedElementCount else {
      // Past the vector's arity: the same mismatch the lane path has always reported.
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

  // The typed slot paths and the closure routes below, each outlined behind one word test in its
  // entry point, so the entry tail-calls a route without saving the closure branch's registers.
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

  // The slot and kind for a scalar at the top frame when its child kind is one the table writes:
  // an array element (opened here), a dictionary value (opened by the key), a SIMD lane or
  // `InlineArray` slot (from the cursor). Nil sends it down the closure path.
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
          // Past the arity: bounded storage overflowing for an `InlineArray`, a mismatch for a
          // vector, which is what each reported before the lanes were typed.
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

  // The key match against the top frame's table, through the schema's raw views: nothing here
  // loads a reference, so nothing is retained per key.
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

  // A table entry's target. For a kind the table writes, `storage` is the member's own address,
  // as it is for a `delegated` one, whose schema takes the member; a `custom` or `container` entry
  // keeps the object's storage, which is what its closures take.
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

  // The typed store behind every number kind: convert, then write the value or its `.some`. The
  // optional store is a typed assignment rather than a raw write because `Optional`'s tag is
  // laid out per payload type, and the compiler knows where.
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

  // The kinds the table writes, at the member's own address. `custom` is the caller's to route to
  // the closure, so the schema never comes through here, and `delegated` to its own schema
  // (`delegateNumber`); both are refused if they arrive.
  @inline(never)
  private static func writeTableNumber(
    _ entry: UnsafePointer<StreamFieldEntry>,
    member: UnsafeMutableRawPointer,
    _ bytes: Span<UInt8>,
    _ info: NumberInfo
  ) -> StreamApplyResult {
    Self.storeNumber(entry.pointee.kind, optional: entry.pointee.isOptional, at: member, bytes, info)
  }

  // A number of `kind` at `member`, or `.unsupported` for a kind that is not a number. One switch
  // shared by the table, the element, the value and the lane paths. Inlined: as an outlined call
  // it cost the SIMD lane path 3% against the direct Double store it replaced.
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

  // A null clears an optional member of any kind the table writes. A container member is nulled
  // through the closure, which knows the container's type; a non-optional member is a mismatch,
  // as `_streamApplyNull`'s disfavoured overload always reported it.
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

  // Opens a string member for in-place appends: materialises an optional, reserves the hinted
  // capacity, and points the chunk path at the storage. `storage` is the member's own address
  // for a kind the table writes and the object's for `custom`.
  @inline(never)
  private mutating func openTableString(
    _ entry: UnsafePointer<StreamFieldEntry>,
    _ storage: UnsafeMutableRawPointer
  ) -> StreamApplyResult {
    // Ahead of the switch, as in `number`, and behind the schema word rather than the kind: a
    // fourth arm, or a kind test SimplifyCFG folds into one, turns its compare chain into a jump
    // table. No string kind the table writes carries a schema.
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
      // The closure route, exactly as before the table: the empty span materialises and settles.
      let target = self.scalarTarget.unsafelyUnwrapped
      let field = entry.pointee.index
      let info = StringInfo(flags: self.stringFlags.union(.begin))
      return target.withSchema { $0.applyString(storage, field, Span(), info) }
    default:
      return .unsupported
    }
  }

  // The whole-string form of `openTableString`, written from the frame.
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
      // `appendWhole`, not `streamAppend`: the whole-string append without `memmove` calls.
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

  // A `delegated` entry's own schema, borrowed: zero-ARC, as `ScalarTarget.withSchema`. The table
  // owns it for as long as the parent schema lives.
  @inline(__always)
  private static func withDelegate<R>(
    _ entry: UnsafePointer<StreamFieldEntry>, _ body: (StreamSchema) -> R
  ) -> R {
    Unmanaged<StreamSchema>.fromOpaque(entry.pointee.schemaBits.unsafelyUnwrapped)
      ._withUnsafeGuaranteedRef(body)
  }

  // A `delegated` entry's scalars, which the table writers refuse (their switches answer
  // `.unsupported` for the kind). Tested by the callers ahead of the writer rather than inside it:
  // in `writeTableNumber`, even a test calling out of line cost the inlining of every integer
  // conversion (8 calls where the baseline has none), and a retry after the writer's refusal kept
  // the token live across the call, three spills on every table number. Ahead of it, the call into
  // the writer is the baseline's instruction for instruction, behind one byte compare.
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

  // Retargeted at the child with no entry, so the chunks and `stringEnd` take the closure route
  // through `scalarTarget`, as an element or a dictionary value does. For a `StreamValue` member,
  // materialise an optional and open the dynamic string cell directly.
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

  // The whole-string form: one call carrying `.begin` and `.end`, as `writeTableString` makes
  // for `custom`.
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

  // The child decides what a null means, optional member or not.
  @inline(never)
  private static func delegateNull(
    _ entry: UnsafePointer<StreamFieldEntry>, _ member: UnsafeMutableRawPointer
  ) -> StreamApplyResult {
    Self.withDelegate(entry) { $0.applyNull(member, StreamSchema.wholeValueField) }
  }


  private mutating func resolveScalarTarget() -> ScalarTarget? {
    guard let top = self.topFrame else {
      // A bare scalar document never opens a container, so no frame was ever pushed and the
      // root is the destination.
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

  // A nil target means the destination has no such field, which is not an error: unknown keys
  // have always been ignored. A target that refuses the token is a type mismatch, because the
  // key matched something that cannot hold this kind of value. `table` writes a target that is a
  // field entry; `body` is the closure route for everything else.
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

  // The sink reports one reason per failed apply. `unsupported` and anything a later version of
  // the enum adds read as a mismatch, which is what this sink could always say about a token a
  // destination refused; only capacity has a distinct answer.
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

  // A frame over a subtree the destination has no field for, whose schema discards everything;
  // without it an unknown key's nested object routes to the parent. Built from bits: storing the
  // global as a reference was a retain/release per ignored container.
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
