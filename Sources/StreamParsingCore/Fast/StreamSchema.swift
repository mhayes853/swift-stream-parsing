/// A container frame pushed by ``StreamSchema/enterField``: the storage address being written and
/// its schema's index in the entering schema's ``StreamSchema/children`` (or ``reentering``).
///
/// Traps if `childIndex` is outside `children` and not ``reentering``.
public struct StreamFrame {
  /// Address of the container being written; must stay valid until the container closes.
  public var storage: UnsafeMutableRawPointer
  /// Position of the container's schema in the entering schema's ``StreamSchema/children``,
  /// or ``reentering``.
  public var childIndex: Int
  /// Pending field identifier, or `-1` for a new frame.
  public var pendingField: Int32

  public init(storage: UnsafeMutableRawPointer, childIndex: Int, pendingField: Int32 = -1) {
    self.storage = storage
    self.childIndex = childIndex
    self.pendingField = pendingField
  }

  /// Names the entering schema itself when a container is self-similar (e.g., a recursive node).
  public static var reentering: Int { -1 }
}

// MARK: - Closed homogeneous leaf routes

// Closed type pairings `PartialSink` writes without closures; everything else stays `.generic`.
// Scalar `value...` cases exist only for container builders to map into frame routes.
@usableFromInline
enum _StreamLeafRoute: UInt8, Sendable {
  case generic
  case valueStreamString
  case valueBool
  case valueDouble
  case valueInt
  case valueOptionalStreamString
  case valueOptionalBool
  case valueOptionalDouble
  case valueOptionalInt
  case arrayStreamString
  case arrayOptionalStreamString
  case arrayBool
  case arrayOptionalBool
  case arrayDouble
  case arrayInt
  case arrayOptionalDouble
  case arrayOptionalInt
  case dictionaryStreamString
  case dictionaryOptionalStreamString
  case dictionaryBool
  case dictionaryOptionalBool
  // Contiguous and ordered by width: the sink recovers the arity of a Double lane route from its
  // distance to `simd2Double`. The generic cases still call `applyNumber`; the Double cases bypass
  // it.
  case simd2Number
  case simd3Number
  case simd4Number
  case simd2Double
  case simd3Double
  case simd4Double
  case optionalSIMD2Double
  case optionalSIMD3Double
  case optionalSIMD4Double
  case arraySIMD2Double
  case arraySIMD3Double
  case arraySIMD4Double
  case arrayOptionalSIMD2Double
  case arrayOptionalSIMD3Double
  case arrayOptionalSIMD4Double
  case inlineArray
  case valueStreamValue
  case arrayStreamValue
  case dictionaryStreamValue

  @usableFromInline
  var fixedSIMDLaneCount: Int32 {
    switch self {
    case .simd2Number, .simd2Double, .optionalSIMD2Double: 2
    case .simd3Number, .simd3Double, .optionalSIMD3Double: 3
    case .simd4Number, .simd4Double, .optionalSIMD4Double: 4
    default: 0
    }
  }

  // For a vector one optional deeper than the typed routes' storage types describe: its lanes are
  // stored through the schema's `applyNumber`.
  @usableFromInline
  var closureLaneRoute: Self {
    switch self.fixedSIMDLaneCount {
    case 2: .simd2Number
    case 3: .simd3Number
    case 4: .simd4Number
    default: self
    }
  }

  @usableFromInline
  var usesFrameElementIndex: Bool {
    self == .inlineArray || self.fixedSIMDLaneCount != 0
  }

  @usableFromInline
  static func optionalValue(_ base: Self) -> Self {
    switch base {
    case .valueStreamString: .valueOptionalStreamString
    case .valueBool: .valueOptionalBool
    case .valueDouble: .valueOptionalDouble
    case .valueInt: .valueOptionalInt
    case .simd2Double: .optionalSIMD2Double
    case .simd3Double: .optionalSIMD3Double
    case .simd4Double: .optionalSIMD4Double
    // No optional twin, but the lane route must survive: it is what makes the frame count lanes,
    // and without it every lane of an optional element finds no slot and is dropped.
    case .simd2Number, .simd3Number, .simd4Number: base
    default: .generic
    }
  }

  @usableFromInline
  static func array(_ element: Self) -> Self {
    switch element {
    case .valueStreamString: .arrayStreamString
    case .valueOptionalStreamString: .arrayOptionalStreamString
    case .valueBool: .arrayBool
    case .valueOptionalBool: .arrayOptionalBool
    case .valueDouble: .arrayDouble
    case .valueInt: .arrayInt
    case .valueOptionalDouble: .arrayOptionalDouble
    case .valueOptionalInt: .arrayOptionalInt
    case .simd2Double: .arraySIMD2Double
    case .simd3Double: .arraySIMD3Double
    case .simd4Double: .arraySIMD4Double
    case .optionalSIMD2Double: .arrayOptionalSIMD2Double
    case .optionalSIMD3Double: .arrayOptionalSIMD3Double
    case .optionalSIMD4Double: .arrayOptionalSIMD4Double
    case .valueStreamValue: .arrayStreamValue
    default: .generic
    }
  }

  @usableFromInline
  static func dictionary(_ value: Self) -> Self {
    switch value {
    case .valueStreamString: .dictionaryStreamString
    case .valueOptionalStreamString: .dictionaryOptionalStreamString
    case .valueBool: .dictionaryBool
    case .valueOptionalBool: .dictionaryOptionalBool
    case .valueStreamValue: .dictionaryStreamValue
    default: .generic
    }
  }
}

// Packs leafRoute (0..7), elementKind (8..15), elementOptional (16); non-zero `elementKindMask`
// signals a typed scalar slot.
@usableFromInline
enum StreamRouteBits {
  @usableFromInline static var elementKindShift: UInt32 { 8 }
  @usableFromInline static var elementKindMask: UInt32 { 0xff << 8 }
  @usableFromInline static var elementOptionalBit: UInt32 { 1 << 16 }

  @inlinable
  static func pack(
    leafRoute: _StreamLeafRoute, elementKind: StreamFieldKind, elementOptional: Bool
  ) -> UInt32 {
    UInt32(leafRoute.rawValue)
      | (UInt32(elementKind.rawValue) << Self.elementKindShift)
      | (elementOptional ? Self.elementOptionalBit : 0)
  }

  // Bit casts, not `init(rawValue:)`, whose range check and unwrap put a dozen instructions into
  // each scalar entry point. Sound because the word was packed from these enums.
  @inlinable
  static func leafRoute(_ bits: UInt32) -> _StreamLeafRoute {
    unsafeBitCast(UInt8(truncatingIfNeeded: bits), to: _StreamLeafRoute.self)
  }

  @inlinable
  static func elementKind(_ bits: UInt32) -> StreamFieldKind {
    unsafeBitCast(UInt8(truncatingIfNeeded: bits >> Self.elementKindShift), to: StreamFieldKind.self)
  }

  @inlinable
  static func elementOptional(_ bits: UInt32) -> Bool { bits & Self.elementOptionalBit != 0 }
}

// `@unchecked` for the raw views the schema keeps of its field table and element schema: immutable
// pointers into storage the schema itself owns for its whole lifetime, never written after `init`.
public final class StreamSchema: @unchecked Sendable {
  public enum Shape: UInt8, Sendable {
    case object
    case array
    case dictionary
    case scalar

    // Without this a scalar destination absorbs any container that reaches it, because a scalar
    // frame ignores keys and applies every token to itself.
    func canHold(container kind: Shape) -> Bool {
      switch (self, kind) {
      case (.object, .object), (.dictionary, .object), (.array, .array): true
      default: false
      }
    }
  }

  /// Identifies which schema variant a type provides based on where the value appears; used as
  /// part of the ``StreamSchemaCache`` key.
  @nonexhaustive
  public enum Usage: Hashable, Sendable {
    /// Document root (``StreamPartial/streamSchema``).
    case root
    /// Array element (``StreamPartial/streamArrayElementSchema``).
    case arrayElement
    /// Dictionary value (``StreamPartial/streamDictionaryValueSchema``).
    case dictionaryValue
    /// Object member entered as its own frame (``StreamContainerPartial/streamObjectMemberSchema``).
    case objectMember
  }

  public let shape: Shape

  /// Prepares root storage before a container frame writes into it (e.g., materializing `Optional`).
  public let prepareRoot: @Sendable (UnsafeMutableRawPointer) -> Void

  /// Sentinel field identifier (`-1`) passed to apply closures when writing a non-object value
  /// (an array element, dictionary value, or bare scalar root).
  public static let wholeValueField = Int32(-1)

  // Precomputed so a subtree the destination has no field for, 52% of `twitter.json`'s keys for a
  // typical model, never loads and calls a closure to reach `{ _ in -1 }`.
  @usableFromInline
  enum KeyRouting: UInt8, Sendable {
    case match
    case dictionary
    case ignore
    // Keys resolve against the field table; `pendingField` on such a frame is a table index.
    case table
  }

  @usableFromInline let keyRouting: KeyRouting
  @usableFromInline let keyDispatch: _StreamKeyDispatch

  // `fields` owns the table. The sink reads the raw views, because loading a class reference off a
  // frame's `unowned(unsafe)` schema is a retain and a release, and the sink does it per key.
  @usableFromInline let fields: StreamFieldTable?
  @usableFromInline let fieldEntries: UnsafePointer<StreamFieldEntry>?
  @usableFromInline let fieldCount: Int
  @usableFromInline let fieldKeyBytes: UnsafePointer<UInt8>?
  @usableFromInline let fieldPrepares: UnsafePointer<UnsafeRawPointer?>?
  // Nil at or below `StreamFieldTable.indexThreshold`.
  @usableFromInline let fieldIndex: UnsafePointer<Int32>?
  @usableFromInline let fieldIndexMask: Int

  var declaredFields: [StreamField] { self.fields?.declared ?? [] }

  // Owned here while `elementSchemaBits` is copied unretained into frames, avoiding a
  // retain/release per element.
  public let elementSchema: StreamSchema?
  @usableFromInline let elementSchemaBits: UnsafeRawPointer?

  // Non-zero for a fixed array -- an `InlineArray`, a SIMD vector's lanes -- so the sink addresses
  // element `i` at `storage + i * elementStride` and calls nothing.
  @usableFromInline let elementStride: Int32

  // Lets an array element, dictionary value or SIMD lane of a known type be a typed store at the
  // slot rather than a closure call; `custom` for anything else. `scalarOptional` says the slot is
  // an `Optional` opened `.some`, so a null writes `nil`.
  @usableFromInline let scalarKind: StreamFieldKind
  @usableFromInline let scalarOptional: Bool

  // The child's `scalarKind` and `scalarOptional`, cached on the container so the sink does not
  // chase the element schema per scalar.
  @usableFromInline let elementKind: StreamFieldKind
  @usableFromInline let elementOptional: Bool

  // `leafRoute`, `elementKind` and `elementOptional` in one word: one load and one store at push,
  // where three bytes measured as a 1-3% drift on every corpus. Layout in `StreamRouteBits`.
  @usableFromInline let routeBits: UInt32

  // Read when one schema is wrapped in another, so the wrapper does not install a matcher over a
  // destination that has none.
  @usableFromInline let ignoresKeys: Bool

  // Returns the field identifier for a key, or -1 when the destination has no such field.
  public let matchField: @Sendable (Span<UInt8>) -> Int32

  // Returns `StreamApplyResult` instead of throwing because every token checks it on the hot path;
  // `field` is `wholeValueField` for non-object destinations.
  public let applyString: @Sendable (
    UnsafeMutableRawPointer, Int32, Span<UInt8>, StringInfo
  ) -> StreamApplyResult
  public let applyNumber: @Sendable (
    UnsafeMutableRawPointer, Int32, Span<UInt8>, NumberInfo
  ) -> StreamApplyResult
  public let applyBoolean: @Sendable (UnsafeMutableRawPointer, Int32, Bool) -> StreamApplyResult
  public let applyNull: @Sendable (UnsafeMutableRawPointer, Int32) -> StreamApplyResult

  // Returns a container frame for `field`, materializing if absent and resuming if already present.
  public let enterField: @Sendable (UnsafeMutableRawPointer, Int32) -> StreamFrame?

  // Arrays only: returns the slot for `index` (ignored by dynamic arrays), written via
  // `elementSchema`.
  public let appendElement: @Sendable (UnsafeMutableRawPointer, Int32) -> UnsafeMutableRawPointer?

  // Dictionaries only: returns the slot for a dynamic key, written via `elementSchema`.
  public let enterKey: @Sendable (UnsafeMutableRawPointer, Span<UInt8>) -> UnsafeMutableRawPointer?

  @usableFromInline let leafRoute: _StreamLeafRoute

  // Negative for a dynamic array. Kept off the frame, which it would grow from 24 to 32 bytes.
  @usableFromInline let fixedElementCount: Int32

  // Keeps the template alive for the schema's lifetime; closures capture only its raw pointer.
  @usableFromInline let templateOwner: _StreamTemplateStorage?

  // For a converted container, which borrows its source's normal schema while the sink remembers
  // where to write the completed value. Kept off the frame, which stays 24 bytes.
  @usableFromInline let completedValue: _StreamCompletedValueHooks?

  /// Called once for each recognized object key, before its value is applied.
  /// Aliases share an identifier; unknown keys are not reported. Nil incurs no hook dispatch.
  public let onFieldRecognized: (@Sendable (UnsafeMutableRawPointer, StreamFieldID) -> Void)?

  // Last, after every field the sink reads per token, so that these move none of them.

  /// Child schemas indexed by ``enterField`` frames; retained here for the parse lifetime.
  public let children: [StreamSchema]

  // Strong owner for `StreamFrame.reentering` when a wrapper forwards `enterField` and `children`
  // from a base schema (nil means `self`).
  @usableFromInline let enterFieldOwner: StreamSchema?

  // A `StreamValue` takes whichever container arrives, so this is read where `Shape.canHold` has
  // refused one. The shape stays `.scalar`, so scalars reach the apply closures as for any other
  // scalar destination.
  @usableFromInline let isDynamicValue: Bool

  /// Creates a schema describing how tokens write into storage of `shape`.
  ///
  /// Omitted apply closures return ``StreamApplyResult/unsupported`` (reported as a type mismatch).
  /// `fields` outranks `matchField` and traps on duplicate keys; `enterField` indexes into
  /// `children` (see ``StreamFrame``). Closures must write only through the type `self` describes.
  public convenience init(
    shape: Shape,
    prepareRoot: @escaping @Sendable (UnsafeMutableRawPointer) -> Void = { _ in },
    matchField: (@Sendable (Span<UInt8>) -> Int32)? = nil,
    onFieldRecognized: (@Sendable (UnsafeMutableRawPointer, StreamFieldID) -> Void)? = nil,
    applyString: @escaping @Sendable (
      UnsafeMutableRawPointer, Int32, Span<UInt8>, StringInfo
    ) -> StreamApplyResult = { _, _, _, _ in .unsupported },
    applyNumber: @escaping @Sendable (
      UnsafeMutableRawPointer, Int32, Span<UInt8>, NumberInfo
    ) -> StreamApplyResult = { _, _, _, _ in .unsupported },
    applyBoolean: @escaping @Sendable (
      UnsafeMutableRawPointer, Int32, Bool
    ) -> StreamApplyResult = { _, _, _ in .unsupported },
    applyNull: @escaping @Sendable (UnsafeMutableRawPointer, Int32) -> StreamApplyResult = {
      _, _ in .unsupported
    },
    enterField: @escaping @Sendable (UnsafeMutableRawPointer, Int32) -> StreamFrame? = { _, _ in nil },
    children: [StreamSchema] = [],
    appendElement: @escaping @Sendable (UnsafeMutableRawPointer, Int32) -> UnsafeMutableRawPointer? = {
      _, _ in nil
    },
    enterKey: @escaping @Sendable (UnsafeMutableRawPointer, Span<UInt8>) -> UnsafeMutableRawPointer? = {
      _, _ in nil
    },
    elementSchema: StreamSchema? = nil,
    fields: [StreamField] = []
  ) {
    self.init(
      shape: shape,
      prepareRoot: prepareRoot,
      matchField: matchField,
      onFieldRecognized: onFieldRecognized,
      applyString: applyString,
      applyNumber: applyNumber,
      applyBoolean: applyBoolean,
      applyNull: applyNull,
      enterField: enterField,
      children: children,
      appendElement: appendElement,
      enterKey: enterKey,
      elementSchema: elementSchema,
      leafRoute: .generic,
      fixedElementCount: -1,
      fields: fields.isEmpty ? nil : StreamFieldTable(fields)
    )
  }

  @usableFromInline
  init(
    shape: Shape,
    prepareRoot: @escaping @Sendable (UnsafeMutableRawPointer) -> Void = { _ in },
    matchField: (@Sendable (Span<UInt8>) -> Int32)? = nil,
    onFieldRecognized: (@Sendable (UnsafeMutableRawPointer, StreamFieldID) -> Void)? = nil,
    applyString: @escaping @Sendable (
      UnsafeMutableRawPointer, Int32, Span<UInt8>, StringInfo
    ) -> StreamApplyResult = { _, _, _, _ in .unsupported },
    applyNumber: @escaping @Sendable (
      UnsafeMutableRawPointer, Int32, Span<UInt8>, NumberInfo
    ) -> StreamApplyResult = { _, _, _, _ in .unsupported },
    applyBoolean: @escaping @Sendable (
      UnsafeMutableRawPointer, Int32, Bool
    ) -> StreamApplyResult = { _, _, _ in .unsupported },
    applyNull: @escaping @Sendable (UnsafeMutableRawPointer, Int32) -> StreamApplyResult = {
      _, _ in .unsupported
    },
    enterField: @escaping @Sendable (UnsafeMutableRawPointer, Int32) -> StreamFrame? = { _, _ in nil },
    children: [StreamSchema] = [],
    enterFieldOwner: StreamSchema? = nil,
    appendElement: @escaping @Sendable (UnsafeMutableRawPointer, Int32) -> UnsafeMutableRawPointer? = {
      _, _ in nil
    },
    enterKey: @escaping @Sendable (UnsafeMutableRawPointer, Span<UInt8>) -> UnsafeMutableRawPointer? = {
      _, _ in nil
    },
    elementSchema: StreamSchema? = nil,
    elementStride: Int32 = 0,
    scalarKind: StreamFieldKind = .custom,
    scalarOptional: Bool = false,
    elementKind: StreamFieldKind? = nil,
    elementOptional: Bool? = nil,
    leafRoute: _StreamLeafRoute = .generic,
    fixedElementCount: Int32 = -1,
    fields: StreamFieldTable? = nil,
    templateOwner: _StreamTemplateStorage? = nil,
    completedValue: _StreamCompletedValueHooks? = nil,
    dynamicValue: Bool = false
  ) {
    self.isDynamicValue = dynamicValue
    self.completedValue = completedValue
    self.templateOwner = templateOwner
    self.shape = shape
    self.prepareRoot = prepareRoot
    self.fields = fields
    self.fieldEntries = fields.map { UnsafePointer($0.entries) }
    self.fieldCount = fields?.count ?? 0
    self.fieldKeyBytes = fields.map { UnsafePointer($0.keyBytes) }
    self.fieldPrepares = fields.map { UnsafePointer($0.prepares) }
    self.fieldIndex = fields?.index.map { UnsafePointer($0) }
    self.fieldIndexMask = fields?.indexMask ?? 0
    self.elementSchema = elementSchema
    self.elementSchemaBits = elementSchema.map {
      UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque())
    }
    self.elementStride = elementStride
    self.scalarKind = scalarKind
    self.scalarOptional = scalarOptional
    // A SIMD schema has lanes rather than an element schema, so it names its lane kind directly.
    self.elementKind = elementKind ?? elementSchema?.scalarKind ?? .custom
    self.elementOptional = elementOptional ?? elementSchema?.scalarOptional ?? false
    self.routeBits = StreamRouteBits.pack(
      leafRoute: leafRoute, elementKind: self.elementKind, elementOptional: self.elementOptional
    )
    self.ignoresKeys = matchField == nil && fields == nil
    // A table outranks a matcher, which then only serves a schema that wraps this one.
    self.keyRouting =
      shape == .dictionary
      ? .dictionary
      : (fields != nil ? .table : (matchField == nil ? .ignore : .match))
    self.keyDispatch = switch self.keyRouting {
    case .table: onFieldRecognized == nil ? .table : .observedTable
    case .match: onFieldRecognized == nil ? .match : .observedMatch
    case .dictionary: .dictionary
    case .ignore: .ignore
    }
    // Bridges table-only schemas (e.g. key decoding strategies) so wrappers forwarding
    // `matchField` still match.
    if let matchField {
      self.matchField = matchField
    } else if let fields {
      self.matchField = { key in fields.fieldIdentifier(for: key) }
    } else {
      self.matchField = { _ in -1 }
    }
    self.onFieldRecognized = onFieldRecognized
    self.applyString = applyString
    self.applyNumber = applyNumber
    self.applyBoolean = applyBoolean
    self.applyNull = applyNull
    self.enterField = enterField
    self.children = children
    self.enterFieldOwner = enterFieldOwner
    self.appendElement = appendElement
    self.enterKey = enterKey
    self.leafRoute = leafRoute
    self.fixedElementCount = fixedElementCount
  }

  // `children` and `enterFieldOwner` are the owners, so no reference is formed here.
  func childSchemaBits(_ frame: StreamFrame) -> UnsafeRawPointer {
    if frame.childIndex == StreamFrame.reentering {
      return UnsafeRawPointer(Unmanaged.passUnretained(self.enterFieldOwner ?? self).toOpaque())
    }
    precondition(
      frame.childIndex >= 0 && frame.childIndex < self.children.count,
      "StreamFrame.childIndex is not a position in the entering schema's children"
    )
    return UnsafeRawPointer(Unmanaged.passUnretained(self.children[frame.childIndex]).toOpaque())
  }
}

// A protocol requirement rather than a macro overload, because a function generic over the stored
// type -- `partials(of:from:)` -- cannot pick an overload on its behalf. Kept separate from
// `StreamParseableObject` so the constrained `_streamFieldRoute` cannot route a `String` field.

/// Partial storage that describes how a streaming parser routes tokens into it.
///
/// Every ``StreamParseable/Partial`` conforms to this protocol; most callers use ``StreamParseable``.
public protocol StreamPartial: StreamInitializable {
  static var streamSchema: StreamSchema { get }

  #if !hasFeature(Embedded)
    /// Direct stored key paths used to validate field observation (generated by `@StreamParseable`).
    ///
    /// Custom roots must list every stored member, excluding computed or nested paths; an empty
    /// list disables field observation.
    static var streamObservationFields: [PartialKeyPath<Self>] { get }
  #endif

  /// Schema used as an array element (``StreamSchema/Usage/arrayElement``); defaults to
  /// ``streamSchema``.
  static var streamArrayElementSchema: StreamSchema { get }

  /// Initial value for an array element slot; defaults to ``StreamInitializable/streamInitialValue()``.
  static func streamInitialArrayElement() -> Self

  /// Schema used as a dictionary value (``StreamSchema/Usage/dictionaryValue``); defaults to
  /// ``streamArrayElementSchema``.
  static var streamDictionaryValueSchema: StreamSchema { get }

  /// Initial value for a dictionary value slot; defaults to ``streamInitialArrayElement()``.
  static func streamInitialDictionaryValue() -> Self

  // Whole-value `null` for generic-parameter `Partial` members where `_streamApplyNull` overloads
  // cannot see the concrete type; defaults to `StreamNullable.streamNullValue()`, or `nil` to clear.
  static var _streamNullValue: Self? { get }

  // True for generic `Partial`s, `StreamArray`, and `StreamDictionary`, where inline `init` stores
  // beat a template value-witness copy (1.5%/element on matched Twitter).
  static var _streamOpensByConstruction: Bool { get }

  /// Borrowed view over this value for reading members without copying the whole value.
  ///
  /// Defaults to ``StreamPointerView``. With the `LifetimeView` trait, views are `~Escapable` and
  /// lifetime-checked; otherwise callers must ensure storage outlives every access.
#if LifetimeView
  associatedtype View: ~Copyable, ~Escapable
#else
  associatedtype View: ~Copyable
#endif

  /// Creates a borrowed view over an initialized value at `storage`; storage must outlive the view.
#if LifetimeView
  @_lifetime(borrow storage)
#else
  @unsafe
#endif
  static func streamView(_ storage: UnsafeMutableRawPointer) -> View
}

extension StreamPartial {
  @inlinable
  public static var streamArrayElementSchema: StreamSchema { Self.streamSchema }

  @inlinable
  public static func streamInitialArrayElement() -> Self { Self.streamInitialValue() }

  @inlinable
  public static var streamDictionaryValueSchema: StreamSchema { Self.streamArrayElementSchema }

  @inlinable
  public static func streamInitialDictionaryValue() -> Self { Self.streamInitialArrayElement() }

  @inlinable
  public static var _streamNullValue: Self? { nil }

  @inlinable
  public static var _streamOpensByConstruction: Bool { false }
}

extension StreamPartial where Self: StreamNullable {
  @inlinable
  public static var _streamNullValue: Self? { Self.streamNullValue() }
}

extension StreamPartial where View == StreamPointerView<Self> {
  // Copying `StreamPointerView.value` is snapshot-safe: sealed blocks are shared and open elements
  // diverge inline on write.
  @inlinable
#if LifetimeView
  @_lifetime(borrow storage)
#else
  @unsafe
#endif
  public static func streamView(_ storage: UnsafeMutableRawPointer) -> StreamPointerView<Self> {
    StreamPointerView(storage)
  }
}

/// A partial that can be entered as a nested container member of an object.
public protocol StreamContainerPartial: StreamPartial {
  /// Schema installed when entered as an object member (``StreamSchema/Usage/objectMember``);
  /// defaults to ``StreamPartial/streamSchema``.
  static var streamObjectMemberSchema: StreamSchema { get }

  // Prepares member storage before pushing `streamObjectMemberSchema` (nil except `Optional`,
  // which materialises its payload); stored as the field table's `prepare`.
  static var _streamObjectMemberPrepare: StreamFieldPrepare? { get }
}

extension StreamContainerPartial {
  @inlinable
  public static var streamObjectMemberSchema: StreamSchema {
    Self.streamSchema
  }

  @inlinable
  public static var _streamObjectMemberPrepare: StreamFieldPrepare? { nil }
}

// Refines `StreamContainerPartial` so parents hoist nested object schemas rather than rebuilding
// per occurrence (frames only borrow).
public protocol StreamParseableObject: StreamContainerPartial {}

// MARK: - Scalar schemas

// Shared by the root conformances below and by the macro's `_streamSchema(for:)` overloads, so
// the two cannot describe the same type differently.

@inlinable
public func _streamStringSchema<T: StreamStringConvertible>(_ type: T.Type) -> StreamSchema {
  StreamSchema(
    shape: .scalar,
    applyString: { storage, _, bytes, info in
      storage.assumingMemoryBound(to: T.self).pointee.streamAppend(utf8: bytes, info: info)
    },
    scalarKind: T.self == StreamString.self ? .streamString : .custom,
    leafRoute: T.self == StreamString.self ? .valueStreamString : .generic
  )
}

@inlinable
public func _streamNumberSchema<T: StreamNumberConvertible>(_ type: T.Type) -> StreamSchema {
  StreamSchema(
    shape: .scalar,
    applyNumber: { storage, _, bytes, info in
      guard let parsed = T(streamParsing: bytes, info: info) else { return .unsupported }
      storage.assumingMemoryBound(to: T.self).pointee = parsed
      return .applied
    },
    scalarKind: _streamNumberFieldKind(T.self),
    leafRoute: T.self == Double.self
      ? .valueDouble
      : (T.self == Int.self ? .valueInt : .generic)
  )
}

@inlinable
public func _streamBooleanSchema<T: StreamBooleanConvertible>(_ type: T.Type) -> StreamSchema {
  StreamSchema(
    shape: .scalar,
    applyBoolean: { storage, _, value in
      storage.assumingMemoryBound(to: T.self).pointee = T(streamParsingBoolean: value)
      return .applied
    },
    scalarKind: _streamBooleanFieldKind(T.self),
    leafRoute: T.self == Bool.self ? .valueBool : .generic
  )
}

// MARK: - Fixed-width SIMD schemas

// Fixed-arity SIMD tracks the next lane in `pendingField` and writes known scalars directly at
// `storage + i * stride`.
@inlinable
public func _streamSIMD2Schema<Scalar>(
  _ type: SIMD2<Scalar>.Type
) -> StreamSchema where Scalar: StreamNumberConvertible & StreamInitializable {
  if Scalar.self == Double.self { return _streamSIMD2DoubleSchema }
  return StreamSchema(
    shape: .array,
    applyNumber: { storage, field, bytes, info in
      guard field >= 0, field < 2, let value = Scalar(streamParsing: bytes, info: info) else {
        return .unsupported
      }
      storage.assumingMemoryBound(to: SIMD2<Scalar>.self).pointee[Int(field)] = value
      return .applied
    },
    elementStride: Int32(MemoryLayout<Scalar>.stride),
    elementKind: _streamNumberFieldKind(Scalar.self),
    elementOptional: false,
    leafRoute: .simd2Number,
    fixedElementCount: 2
  )
}

@inlinable
public func _streamSIMD3Schema<Scalar>(
  _ type: SIMD3<Scalar>.Type
) -> StreamSchema where Scalar: StreamNumberConvertible & StreamInitializable {
  if Scalar.self == Double.self { return _streamSIMD3DoubleSchema }
  return StreamSchema(
    shape: .array,
    applyNumber: { storage, field, bytes, info in
      guard field >= 0, field < 3, let value = Scalar(streamParsing: bytes, info: info) else {
        return .unsupported
      }
      storage.assumingMemoryBound(to: SIMD3<Scalar>.self).pointee[Int(field)] = value
      return .applied
    },
    elementStride: Int32(MemoryLayout<Scalar>.stride),
    elementKind: _streamNumberFieldKind(Scalar.self),
    elementOptional: false,
    leafRoute: .simd3Number,
    fixedElementCount: 3
  )
}

@inlinable
public func _streamSIMD4Schema<Scalar>(
  _ type: SIMD4<Scalar>.Type
) -> StreamSchema where Scalar: StreamNumberConvertible & StreamInitializable {
  if Scalar.self == Double.self { return _streamSIMD4DoubleSchema }
  return StreamSchema(
    shape: .array,
    applyNumber: { storage, field, bytes, info in
      guard field >= 0, field < 4, let value = Scalar(streamParsing: bytes, info: info) else {
        return .unsupported
      }
      storage.assumingMemoryBound(to: SIMD4<Scalar>.self).pointee[Int(field)] = value
      return .applied
    },
    elementStride: Int32(MemoryLayout<Scalar>.stride),
    elementKind: _streamNumberFieldKind(Scalar.self),
    elementOptional: false,
    leafRoute: .simd4Number,
    fixedElementCount: 4
  )
}

// Durable, so that a frame over a SIMD element is never its schema's only owner.
@usableFromInline
let _streamSIMD2DoubleSchema = StreamSchema(
  shape: .array,
  applyNumber: { storage, field, bytes, info in
    guard field >= 0, field < 2, let value = Double(streamParsing: bytes, info: info) else {
      return .unsupported
    }
    storage.assumingMemoryBound(to: SIMD2<Double>.self).pointee[Int(field)] = value
    return .applied
  },
  elementStride: Int32(MemoryLayout<Double>.stride),
  elementKind: .double,
  elementOptional: false,
  leafRoute: .simd2Double,
  fixedElementCount: 2
)

@usableFromInline
let _streamSIMD3DoubleSchema = StreamSchema(
  shape: .array,
  applyNumber: { storage, field, bytes, info in
    guard field >= 0, field < 3, let value = Double(streamParsing: bytes, info: info) else {
      return .unsupported
    }
    storage.assumingMemoryBound(to: SIMD3<Double>.self).pointee[Int(field)] = value
    return .applied
  },
  elementStride: Int32(MemoryLayout<Double>.stride),
  elementKind: .double,
  elementOptional: false,
  leafRoute: .simd3Double,
  fixedElementCount: 3
)

@usableFromInline
let _streamSIMD4DoubleSchema = StreamSchema(
  shape: .array,
  applyNumber: { storage, field, bytes, info in
    guard field >= 0, field < 4, let value = Double(streamParsing: bytes, info: info) else {
      return .unsupported
    }
    storage.assumingMemoryBound(to: SIMD4<Double>.self).pointee[Int(field)] = value
    return .applied
  },
  elementStride: Int32(MemoryLayout<Double>.stride),
  elementKind: .double,
  elementOptional: false,
  leafRoute: .simd4Double,
  fixedElementCount: 4
)

// MARK: - Container schemas

@inlinable
public func _streamArraySchema<Element: StreamPartial>(
  _ type: Element.Type,
  element: StreamSchema
) -> StreamSchema {
  let owner = _streamOwnedTemplate(Element.streamInitialArrayElement())
  nonisolated(unsafe) let template = owner.address(as: Element.self)
  // Chosen here, once, so a concrete element's closure is the template copy and nothing else.
  let appendElement: @Sendable (UnsafeMutableRawPointer, Int32) -> UnsafeMutableRawPointer?
  if Element._streamOpensByConstruction {
    appendElement = { storage, _ in
      storage.assumingMemoryBound(to: StreamArray<Element>.self).pointee
        ._openElement(constructing: Element.streamInitialArrayElement())
    }
  } else {
    appendElement = { storage, _ in
      storage.assumingMemoryBound(to: StreamArray<Element>.self).pointee
        ._openElement(copying: template)
    }
  }
  return StreamSchema(
    shape: .array,
    appendElement: appendElement,
    elementSchema: element,
    // Deliberately unguarded on `element.shape == .scalar` so `.array` SIMD routes (`.arraySIMD*`)
    // survive; `_StreamLeafRoute.array(_)` maps unrecognised routes to `.generic`.
    leafRoute: .array(element.leafRoute),
    templateOwner: owner
  )
}

// Forwards directly to `base` without `nil` checks because containers open optional slots
// pre-materialised (2.2x faster).
@inlinable
public func _streamOptionalElementSchema<Wrapped: StreamInitializable>(
  _ type: Wrapped.Type,
  base: StreamSchema
) -> StreamSchema {
  StreamSchema(
    shape: base.shape,
    // Handing over the matcher of a base that matches no keys would route every key through the
    // closure that the `ignore` case exists to skip.
    matchField: base.ignoresKeys ? nil : base.matchField,
    onFieldRecognized: base.onFieldRecognized,
    applyString: base.applyString,
    applyNumber: base.applyNumber,
    applyBoolean: base.applyBoolean,
    applyNull: { storage, field in
      guard field == StreamSchema.wholeValueField else { return base.applyNull(storage, field) }
      storage.assumingMemoryBound(to: Wrapped?.self).pointee = nil
      return .applied
    },
    enterField: base.enterField,
    // `base`'s frames, so a reentering one names `base`: see `enterFieldOwner`.
    children: base.children,
    enterFieldOwner: base.enterFieldOwner ?? base,
    appendElement: base.appendElement,
    enterKey: base.enterKey,
    elementSchema: base.elementSchema,
    elementStride: base.elementStride,
    scalarKind: base.scalarKind,
    scalarOptional: true,
    elementKind: base.elementKind,
    elementOptional: base.elementOptional,
    // Nested `T??` cannot use `T?` optional routes (too shallow, breaks `SIMD2<Double>??`); falls
    // back to `closureLaneRoute`.
    leafRoute: base.leafRoute == .inlineArray
      ? .inlineArray
      : Wrapped.self is any _StreamOptionalMarker.Type
        ? base.leafRoute.closureLaneRoute
        : (base.shape == .scalar || base.leafRoute.fixedSIMDLaneCount != 0
          ? .optionalValue(base.leafRoute)
          : .generic),
    fixedElementCount: base.fixedElementCount,
    fields: base.fields,
    // `appendElement` and `enterKey` above dereference a raw template pointer this box owns, so it
    // is carried with them. Not carried: `prepareRoot`, since an element schema is never a root.
    templateOwner: base.templateOwner,
    completedValue: base.completedValue,
    // The slot was opened `.some`, so a `StreamValue?` element is entered at its payload's address.
    dynamicValue: base.isDynamicValue
  )
}

// Referenced by macro string interpolation (`containerSchemaExpression`), along with
// `_streamOptionalDictionarySchema`. Opens elements `.some` so the element schema writes directly.
@inlinable
public func _streamOptionalArraySchema<Wrapped: StreamPartial>(
  _ type: Wrapped.Type,
  element base: StreamSchema
) -> StreamSchema {
  let element = _streamOptionalElementSchema(Wrapped.self, base: base)
  // Not `streamInitialValue`: for an optional `Wrapped` this opens `T??` as `.some(.some(...))`.
  // See `Optional.streamInitialArrayElement`.
  let owner = _streamOwnedTemplate(Wrapped?.some(Wrapped.streamInitialArrayElement()))
  nonisolated(unsafe) let template = owner.address(as: Wrapped?.self)
  let appendElement: @Sendable (UnsafeMutableRawPointer, Int32) -> UnsafeMutableRawPointer?
  if Wrapped._streamOpensByConstruction {
    appendElement = { storage, _ in
      storage.assumingMemoryBound(to: StreamArray<Wrapped?>.self).pointee
        ._openElement(constructing: .some(Wrapped.streamInitialArrayElement()))
    }
  } else {
    appendElement = { storage, _ in
      storage.assumingMemoryBound(to: StreamArray<Wrapped?>.self).pointee
        ._openElement(copying: template)
    }
  }
  return StreamSchema(
    shape: .array,
    appendElement: appendElement,
    elementSchema: element,
    // Unguarded like `_streamArraySchema` so SIMD element routes survive.
    leafRoute: .array(element.leafRoute),
    templateOwner: owner
  )
}

@inlinable
public func _streamOptionalDictionarySchema<Wrapped: StreamPartial>(
  _ type: Wrapped.Type,
  value base: StreamSchema
) -> StreamSchema {
  let value = _streamOptionalElementSchema(Wrapped.self, base: base)
  // The template is the `.some` the dictionary's own `pendingValue` must end up holding, one
  // optional deeper than the element templates above: see `_openValue(forKey:copyingSome:)`.
  let owner = _streamOwnedTemplate(Wrapped??.some(.some(Wrapped.streamInitialArrayElement())))
  nonisolated(unsafe) let template = owner.address(as: Wrapped??.self)
  let enterKey: @Sendable (UnsafeMutableRawPointer, Span<UInt8>) -> UnsafeMutableRawPointer?
  if Wrapped._streamOpensByConstruction {
    enterKey = { storage, key in
      let initial: Wrapped?? = .some(.some(Wrapped.streamInitialArrayElement()))
      return storage.assumingMemoryBound(to: StreamDictionary<Wrapped?>.self).pointee
        ._openValue(forKey: key, constructingSome: initial)
    }
  } else {
    enterKey = { storage, key in
      storage.assumingMemoryBound(to: StreamDictionary<Wrapped?>.self).pointee
        ._openValue(forKey: key, copyingSome: template)
    }
  }
  return StreamSchema(
    shape: .dictionary,
    enterKey: enterKey,
    elementSchema: value,
    leafRoute: value.shape == .scalar ? .dictionary(value.leafRoute) : .generic,
    templateOwner: owner
  )
}

@inlinable
public func _streamDictionarySchema<Value: StreamPartial>(
  _ type: Value.Type,
  value valueSchema: StreamSchema
) -> StreamSchema {
  let owner = _streamOwnedTemplate(Value?.some(Value.streamInitialDictionaryValue()))
  nonisolated(unsafe) let template = owner.address(as: Value?.self)
  let enterKey: @Sendable (UnsafeMutableRawPointer, Span<UInt8>) -> UnsafeMutableRawPointer?
  if Value._streamOpensByConstruction {
    enterKey = { storage, key in
      let initial: Value? = .some(Value.streamInitialDictionaryValue())
      return storage.assumingMemoryBound(to: StreamDictionary<Value>.self).pointee
        ._openValue(forKey: key, constructingSome: initial)
    }
  } else {
    enterKey = { storage, key in
      storage.assumingMemoryBound(to: StreamDictionary<Value>.self).pointee
        ._openValue(forKey: key, copyingSome: template)
    }
  }
  return StreamSchema(
    shape: .dictionary,
    enterKey: enterKey,
    elementSchema: valueSchema,
    leafRoute: valueSchema.shape == .scalar ? .dictionary(valueSchema.leafRoute) : .generic,
    templateOwner: owner
  )
}

// MARK: - Root conformances

extension StreamPartial where Self: StreamStringConvertible {
  public static var streamSchema: StreamSchema { _streamStringSchema(Self.self) }
}

extension StreamPartial where Self: StreamNumberConvertible {
  public static var streamSchema: StreamSchema { _streamNumberSchema(Self.self) }
}

extension StreamPartial where Self: StreamBooleanConvertible {
  public static var streamSchema: StreamSchema { _streamBooleanSchema(Self.self) }
}

#if !hasFeature(Embedded)
  extension StreamPartial {
    public static var streamObservationFields: [PartialKeyPath<Self>] { [] }
  }
#endif

// Kept separate from KeyRouting so instrumentation does not add cases to scalar hot paths.
@usableFromInline
enum _StreamKeyDispatch: UInt8, Sendable {
  case match
  case dictionary
  case ignore
  case table
  case observedTable
  case observedMatch
}
