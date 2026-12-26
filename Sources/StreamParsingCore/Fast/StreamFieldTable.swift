// The field table: each object member as data -- key, destination kind, byte offset. The sink
// matches the key and, for every kind with a known layout, does a typed store at `storage +
// offset` with no call; closures remain only for `custom` and container entry. Replaced two
// generated `switch`es behind closures, 21 ns and a retain/release pair per integer member
// (PROGRESSION.md, "The field table").

// MARK: - StreamFieldKind

/// How a value arriving at a field is written.
public enum StreamFieldKind: UInt8, Sendable {
  /// A conforming type the library has no layout for, applied through the schema's closures with
  /// the entry's `index`.
  case custom = 0
  case int
  case int8
  case int16
  case int32
  case int64
  case uint
  case uint8
  case uint16
  case uint32
  case uint64
  case double
  case float
  case bool
  /// `StreamString`, appended in place; `capacity` is the reservation to make at the opening
  /// quote when the member carries one.
  case streamString
  /// An object, array, dictionary or fixed-width vector. Entered from the entry when it carries the
  /// child's `schema` (after its `prepare`, if any), through the schema's `enterField` closure with
  /// the entry's `index` when it does not. A scalar arriving here is a type mismatch.
  case container
  /// A scalar member whose type the macro could not see -- a generic parameter's `Partial` -- and
  /// whose schema has no kind the table writes. Applied through the entry's own `schema` at the
  /// member's address with `wholeValueField`, never through the parent's closures, so a generic
  /// `Partial` needs no stored static to reach its child's schema from. Last, so `isNumber`'s range
  /// is untouched.
  case delegated

  @inlinable
  public var isNumber: Bool {
    self.rawValue >= StreamFieldKind.int.rawValue && self.rawValue <= StreamFieldKind.float.rawValue
  }
}

// MARK: - StreamField

/// What runs over a container member's storage before a frame is pushed over it: materialising
/// an optional, reserving a declared capacity. `nil` for a member that needs neither. The second
/// argument is the entry's `capacity`, passed in so the closure need not capture it.
public typealias StreamFieldPrepare = @Sendable (UnsafeMutableRawPointer, Int32) -> Void

/// One member of an object schema, as declared. The schema packs these into the fixed-size entries
/// the sink matches; this form keeps the key and the strong references.
///
/// Build one with an initializer and hand it to a ``StreamSchema``. The initializers derive
/// `keyWord`, `keyLength` and `flags` from the key and the options, and the schema trusts them as
/// derived, so they are read-only. ``schema`` and ``prepare`` are the properties to set.
public struct StreamField: Sendable {
  // Set only by `init`: a `keyLength` longer than the key sends the long-key match past the key's
  // bytes in the schema's blob, and the last key's past the blob itself.
  /// The key's first eight bytes, little-endian, zero padded. Derived from the key.
  public private(set) var keyWord: UInt64
  /// The key's length in UTF-8 bytes. Derived from the key.
  public private(set) var keyLength: UInt16
  /// How the member is stored and routed.
  public var kind: StreamFieldKind
  /// ``Flags/optional``, from the initializer's `optional`.
  public private(set) var flags: Flags
  /// Byte offset of the member inside the object's storage.
  public var offset: UInt32
  /// The field identifier the schema's closures take, for `custom` and `container` entries. A
  /// property with several key names has one entry per name, all carrying the same index.
  public var index: Int32
  /// Kind-specific: a string member's reservation hint.
  public var capacity: Int32
  /// Where the whole key starts in the schema's key blob; read only for keys longer than a word.
  @usableFromInline var keyStart: UInt32

  public struct Flags: OptionSet, Sendable {
    public var rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// The member is `Optional`; a write must materialise it and a null clears it.
    @inlinable public static var optional: Flags { Flags(rawValue: 1) }
    // The packed entry has a `prepare` closure to run before a frame is pushed over the member.
    // Derived when the table packs the field, from whether the closure is there, so it is never
    // set on a `StreamField`: a flag without a closure would call a nil one. Internal rather than
    // private because the sink's inlinable `hasPrepare` reads it.
    @inlinable static var prepare: Flags { Flags(rawValue: 2) }
  }

  /// The key as declared, kept until the schema packs every entry's key into one blob.
  @usableFromInline var key: [UInt8]

  /// For a `container` or `delegated` member, the child schema, which the enclosing schema's
  /// table owns. The packed entry keeps only an unowned copy.
  public var schema: StreamSchema?

  /// See ``StreamFieldPrepare``. Only a `container` member has one.
  public var prepare: StreamFieldPrepare?

  public init(
    key: String,
    index: Int32,
    kind: StreamFieldKind,
    optional: Bool,
    offset: Int,
    capacity: Int = 0
  ) {
    let bytes = Array(key.utf8)
    precondition(bytes.count <= Int(UInt16.max), "stream field key exceeds 65535 bytes")
    // Unsigned: `Int(UInt32.max)` overflows wherever `Int` is 32 bits (wasm32, embedded targets).
    precondition(offset >= 0 && UInt(offset) <= UInt(UInt32.max), "stream field offset out of range")
    precondition(capacity <= Int(Int32.max), "stream field capacity exceeds Int32")
    self.key = bytes
    self.keyWord = bytes.withUnsafeBufferPointer { buffer in
      guard let base = buffer.baseAddress, !buffer.isEmpty else { return 0 }
      return streamPaddedWord(base: UnsafeRawPointer(base), from: 0, to: buffer.count)
    }
    self.keyLength = UInt16(bytes.count)
    self.kind = kind
    self.flags = optional ? .optional : []
    self.offset = UInt32(offset)
    self.index = index
    self.capacity = Int32(capacity)
    self.keyStart = 0
    self.schema = nil
    self.prepare = nil
  }

  @inlinable public var isOptional: Bool { self.flags.contains(.optional) }

  // The form the macro emits: the route the member's type resolved to, and the capacity hint the
  // declaration carried, which a route with its own capacity overrides. Hidden from the docs: a
  // hand-written table uses `init(key:index:kind:optional:offset:capacity:)`.
  @_documentation(visibility: private)
  public init(
    key: String, index: Int32, route: _StreamFieldRoute, offset: Int, capacity: Int = 0
  ) {
    self.init(
      key: key, index: index, kind: route.kind, optional: route.optional, offset: offset,
      capacity: route.capacity != 0 ? route.capacity : capacity
    )
    self.schema = route.schema
    self.prepare = route.prepare
  }
}

/// The packed form of a ``StreamField``: what the sink reads.
///
/// Forty bytes; the match reads the first sixteen (the key's first word and length) and the rest
/// only on a hit. The child schema is raw bits, not a reference. Measured: forming any reference on
/// the way into the frame, even `unowned(unsafe)` bound with `if let`, is a retain/release per
/// container open the optimizer will not remove. The table owns every schema an entry names.
@usableFromInline
struct StreamFieldEntry {
  @usableFromInline var keyWord: UInt64
  @usableFromInline var keyLength: UInt16
  @usableFromInline var kind: StreamFieldKind
  @usableFromInline var flags: StreamField.Flags
  @usableFromInline var offset: UInt32
  @usableFromInline var index: Int32
  @usableFromInline var capacity: Int32
  @usableFromInline var keyStart: UInt32
  // Padding the layout already had; a later kind may claim it.
  @usableFromInline var reserved: UInt32
  @usableFromInline var schemaBits: UnsafeRawPointer?

  @inlinable var isOptional: Bool { self.flags.contains(.optional) }
  // Whether the entry has a `prepare` closure in the table's parallel array.
  @inlinable var hasPrepare: Bool { self.flags.contains(.prepare) }

  @usableFromInline
  init(_ field: StreamField, keyStart: Int) {
    self.keyWord = field.keyWord
    self.keyLength = field.keyLength
    self.kind = field.kind
    self.flags = field.flags.subtracting(.prepare)
    if field.prepare != nil { self.flags.insert(.prepare) }
    self.offset = field.offset
    self.index = field.index
    self.capacity = field.capacity
    self.keyStart = UInt32(keyStart)
    self.reserved = 0
    self.schemaBits = field.schema.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) }
  }
}

// The classification a field's declared type resolves to: the kind, and whether the member is
// wrapped in an `Optional`. Produced by the overloads in `StreamParsing`, which see the member's
// concrete type; the macro only sees its spelling. Underscored: macro plumbing, public only
// because those overloads return it into generated code.
public struct _StreamFieldRoute: Sendable {
  public var kind: StreamFieldKind
  public var optional: Bool
  /// A capacity the kind dictates (a string member's reservation), or zero.
  public var capacity: Int
  /// A container member's child schema. See ``StreamField/schema``.
  public var schema: StreamSchema?
  /// See ``StreamFieldPrepare``.
  public var prepare: StreamFieldPrepare?

  public init(
    _ kind: StreamFieldKind,
    optional: Bool,
    capacity: Int = 0,
    schema: StreamSchema? = nil,
    prepare: StreamFieldPrepare? = nil
  ) {
    self.kind = kind
    self.optional = optional
    self.capacity = capacity
    self.schema = schema
    self.prepare = prepare
  }
}

// MARK: - Kinds for the types the library knows

// Metatype compare chains on a concrete type: one constant after specialisation.

@inlinable
public func _streamNumberFieldKind<T: StreamNumberConvertible>(_ type: T.Type) -> StreamFieldKind {
  if T.self == Int.self { return .int }
  if T.self == Double.self { return .double }
  if T.self == Int64.self { return .int64 }
  if T.self == UInt64.self { return .uint64 }
  if T.self == UInt.self { return .uint }
  if T.self == Int32.self { return .int32 }
  if T.self == UInt32.self { return .uint32 }
  if T.self == Int16.self { return .int16 }
  if T.self == UInt16.self { return .uint16 }
  if T.self == Int8.self { return .int8 }
  if T.self == UInt8.self { return .uint8 }
  if T.self == Float.self { return .float }
  return .custom
}

@inlinable
public func _streamStringFieldRoute<T: StreamStringConvertible>(
  _ type: T.Type, optional: Bool
) -> _StreamFieldRoute {
  T.self == StreamString.self
    ? _StreamFieldRoute(.streamString, optional: optional)
    : _StreamFieldRoute(.custom, optional: optional)
}

@inlinable
public func _streamBooleanFieldKind<T: StreamBooleanConvertible>(_ type: T.Type) -> StreamFieldKind {
  T.self == Bool.self ? .bool : .custom
}

// MARK: - Routes classified from a schema

// Overloads resolve where a generic is written, so for a member typed by a generic parameter's
// `Partial` every `_streamFieldRoute` overload is inapplicable but the unconstrained one. These
// classify from the member's schema instead, once, when the table is built: a kind the table
// writes stays on the table (`Page<Int>` stores its `Int` exactly as a concrete type would), an
// object or container is entered from the entry, and anything else is `delegated`.

/// The route for an optional member of a type only known to be a `StreamPartial`.
@inlinable
public func _streamDelegatedFieldRoute<T: StreamPartial>(
  _ value: inout T?
) -> _StreamFieldRoute {
  let schema = T.streamSchema
  switch schema.shape {
  case .scalar where schema.scalarKind != .custom:
    return _StreamFieldRoute(schema.scalarKind, optional: true)
  case .scalar:
    return _StreamFieldRoute(
      .delegated, optional: true, schema: _streamDelegatedMemberSchema(T.self)
    )
  default:
    return _StreamFieldRoute(
      .container, optional: true, schema: schema,
      prepare: _streamOptionalPrepare(T.self, then: { storage, _ in schema.prepareRoot(storage) })
    )
  }
}

/// The route for an initialised member of a type only known to be a `StreamPartial`.
@inlinable
public func _streamDelegatedFieldRoute<T: StreamPartial>(
  _ value: inout T
) -> _StreamFieldRoute {
  let schema = T.streamSchema
  switch schema.shape {
  case .scalar where schema.scalarKind != .custom:
    return _StreamFieldRoute(schema.scalarKind, optional: false)
  case .scalar:
    return _StreamFieldRoute(.delegated, optional: false, schema: schema)
  default:
    // An `Optional` root materialises itself here, as `_streamObjectMemberPrepare` would.
    return _StreamFieldRoute(
      .container, optional: false, schema: schema,
      prepare: { storage, _ in schema.prepareRoot(storage) }
    )
  }
}

/// The schema a `delegated` optional member is written through: `T`'s own, over the optional's
/// offset-zero payload, materialised before each write. A whole-value null is `T`'s to resolve
/// (`_streamNullValue`), not simply a clear as it is for `Optional`'s root schema, so a nullable
/// `T` keeps a present null apart from an absent member.
///
/// A `StreamValue` base stays one through the wrapper: the sink enters its containers at the same
/// address, after `prepareRoot` materialises the optional, which is the only case that reads it.
@inlinable
public func _streamDelegatedMemberSchema<T: StreamPartial>(_ type: T.Type) -> StreamSchema {
  let base = T.streamSchema
  return StreamSchema(
    shape: .scalar,
    prepareRoot: { storage in _streamMaterializeOptional(storage, as: T.self) },
    applyString: { storage, field, bytes, info in
      _streamMaterializeOptional(storage, as: T.self)
      return base.applyString(storage, field, bytes, info)
    },
    applyNumber: { storage, field, bytes, info in
      _streamMaterializeOptional(storage, as: T.self)
      return base.applyNumber(storage, field, bytes, info)
    },
    applyBoolean: { storage, field, value in
      _streamMaterializeOptional(storage, as: T.self)
      return base.applyBoolean(storage, field, value)
    },
    applyNull: { storage, _ in
      _streamDelegatedApplyNull(&storage.assumingMemoryBound(to: T?.self).pointee)
    },
    dynamicValue: base.isDynamicValue
  )
}

/// A whole-value null for an optional member of a type only known to be a `StreamPartial`:
/// its own null where it has one, otherwise a clear.
@inlinable
public func _streamDelegatedApplyNull<T: StreamPartial>(_ value: inout T?) -> StreamApplyResult {
  value = T._streamNullValue
  return .applied
}

/// A whole-value null for an initialised member: its own null, or a mismatch.
@inlinable
public func _streamDelegatedApplyNull<T: StreamPartial>(_ value: inout T) -> StreamApplyResult {
  guard let null = T._streamNullValue else { return .unsupported }
  value = null
  return .applied
}

/// Materialises an optional member, then runs `inner` over the payload: a container's own prepare
/// (`nil` for every type but `Optional`), or a delegated member's `prepareRoot`. Runs once per
/// schema, so the template and inner prepare are resolved here, not per occurrence (measured: CITM
/// +39.6%, see PROGRESSION.md). The template is already `.some` and is copy-initialised over
/// the `nil`, which owns nothing, rather than assigned.
@inlinable
public func _streamOptionalPrepare<T: StreamPartial>(
  _ type: T.Type, then inner: StreamFieldPrepare?
) -> StreamFieldPrepare {
  let owner = _streamOwnedTemplate(T?.some(T.streamInitialValue()))
  nonisolated(unsafe) let template = owner.address(as: T?.self)
  return { [owner] storage, _ in
    // Named so the capture is real: the box must die with the closure, not before it.
    _ = owner
    let pointer = storage.assumingMemoryBound(to: T?.self)
    if pointer.pointee == nil {
      // A constant after specialisation. See `_streamOpensByConstruction`.
      if T._streamOpensByConstruction {
        pointer.initialize(to: T.streamInitialValue())
      } else {
        _streamCopyInitializeSome(pointer, from: template)
      }
    }
    inner?(storage, 0)
  }
}

// MARK: - The packed table

/// The entries of one object schema, in one allocation, with their keys packed behind them.
///
/// A class so the entries pointer the sink holds outlives every frame the schema outlives, as
/// `BorrowedFrame` already requires of the schema.
@usableFromInline
final class StreamFieldTable: @unchecked Sendable {
  @usableFromInline let entries: UnsafeMutablePointer<StreamFieldEntry>
  @usableFromInline let count: Int
  @usableFromInline let keyBytes: UnsafeMutablePointer<UInt8>
  // Parallel to `entries`, off the entry so the match's stride stays forty bytes: each a +1
  // `_StreamFieldPrepareBox` address, or nil. See `_StreamFieldPrepareBox`.
  @usableFromInline let prepares: UnsafeMutablePointer<UnsafeRawPointer?>
  // The members as declared: the owners of every schema an entry points at unowned, and what
  // tests read a generated table back from.
  @usableFromInline let declared: [StreamField]

  // Open-addressed slot table over `entries`, -1 where empty, built once (a field table never
  // grows). `nil` at or below `indexThreshold`, where a scan measures the same as a probe.
  @usableFromInline let index: UnsafeMutablePointer<Int32>?
  @usableFromInline let indexMask: Int

  /// Field counts at or below this scan for free; the index only pays for itself past it.
  @usableFromInline static var indexThreshold: Int { 16 }

  @usableFromInline
  init(_ fields: [StreamField]) {
    Self.requireDistinctKeys(fields)
    self.count = fields.count
    self.entries = .allocate(capacity: Swift.max(fields.count, 1))
    self.prepares = .allocate(capacity: Swift.max(fields.count, 1))
    self.declared = fields
    if fields.count > Self.indexThreshold {
      // Half load, same as `StreamDictionary`'s table: linear probing degrades sharply past it.
      var capacity = 16
      while capacity < fields.count &* 2 { capacity <<= 1 }
      let table = UnsafeMutablePointer<Int32>.allocate(capacity: capacity)
      table.initialize(repeating: -1, count: capacity)
      let mask = capacity - 1
      for (entryIndex, field) in fields.enumerated() {
        let hash = streamFieldHash(word: field.keyWord, length: field.keyLength)
        var probe = Int(truncatingIfNeeded: hash) & mask
        while table[probe] >= 0 { probe = (probe &+ 1) & mask }
        table[probe] = Int32(entryIndex)
      }
      self.index = table
      self.indexMask = mask
    } else {
      self.index = nil
      self.indexMask = 0
    }

    let keyByteCount = fields.reduce(0) { $0 + $1.key.count }
    self.keyBytes = .allocate(capacity: Swift.max(keyByteCount, 1))
    var keyStart = 0
    for (index, field) in fields.enumerated() {
      field.key.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else { return }
        (self.keyBytes + keyStart).update(from: base, count: buffer.count)
      }
      (self.entries + index).initialize(to: StreamFieldEntry(field, keyStart: keyStart))
      (self.prepares + index).initialize(to: field.prepare.map(_StreamFieldPrepareBox.retained))
      keyStart &+= field.key.count
    }
  }

  // A second entry under a key is unreachable: both matches return the first. Keys a macro
  // writes are diagnosed as it expands, but a custom key decoding strategy's exist only here.
  // Quadratic in the field count, once per schema build, and never per key.
  private static func requireDistinctKeys(_ fields: [StreamField]) {
    for later in fields.indices {
      for earlier in 0..<later where fields[earlier].key == fields[later].key {
        #if hasFeature(Embedded)
          preconditionFailure("stream field key is claimed by more than one field")
        #else
          let key = String(decoding: fields[later].key, as: UTF8.self)
          preconditionFailure("stream field key '\(key)' is claimed by more than one field")
        #endif
      }
    }
  }

  /// The field identifier `key` selects, or -1: what a schema's `matchField` answers.
  @usableFromInline
  func fieldIdentifier(for key: Span<UInt8>) -> Int32 {
    let entry =
      if let index = self.index {
        streamMatchFieldIndexed(
          self.entries, index: index, mask: self.indexMask, keyBytes: self.keyBytes, key
        )
      } else {
        streamMatchField(self.entries, count: self.count, keyBytes: self.keyBytes, key)
      }
    return entry < 0 ? -1 : self.entries[Int(entry)].index
  }

  deinit {
    self.entries.deinitialize(count: self.count)
    self.entries.deallocate()
    for index in 0..<self.count {
      if let box = self.prepares[index] { _StreamFieldPrepareBox.release(box) }
    }
    self.prepares.deallocate()
    self.keyBytes.deallocate()
    self.index?.deallocate()
  }
}

/// The entry index for `key` in a table, or -1.
///
/// A linear scan over first word and length: a few compares against forty-byte strides the
/// prefetcher already has. Longer keys verify their tail on a first-word hit. Takes raw views
/// rather than the table so nothing is retained on the way in.
@inlinable
@inline(__always)
func streamMatchField(
  _ entries: UnsafePointer<StreamFieldEntry>,
  count: Int,
  keyBytes: UnsafePointer<UInt8>,
  _ key: Span<UInt8>
) -> Int32 {
  let length = key.count
  guard length <= Int(UInt16.max) else { return -1 }
  let word = key._streamPaddedLeadingWord()
  let keyLength = UInt16(truncatingIfNeeded: length)
  var index = 0
  while index < count {
    let entry = entries + index
    if entry.pointee.keyWord == word && entry.pointee.keyLength == keyLength {
      if length <= 8 || streamFieldTailMatches(entry, keyBytes: keyBytes, key) {
        return Int32(truncatingIfNeeded: index)
      }
    }
    index &+= 1
  }
  return -1
}

/// Murmur3's `fmix64`: the input is already a dense 64-bit word, so there is nothing for a wider
/// mix to fold in, only avalanche to add so nearby keys don't cluster.
@inlinable
@inline(__always)
func streamFieldHash(word: UInt64, length: UInt16) -> UInt64 {
  var z = word ^ (UInt64(length) &<< 56)
  z = (z ^ (z >> 33)) &* 0xff51afd7ed558ccd
  z = (z ^ (z >> 33)) &* 0xc4ceb9fe1a85ec53
  z = z ^ (z >> 33)
  return z
}

/// The entry index for `key` in an indexed table, or -1: the same match as
/// ``streamMatchField(_:count:keyBytes:_:)``, with a probe instead of a walk.
@inlinable
@inline(__always)
func streamMatchFieldIndexed(
  _ entries: UnsafePointer<StreamFieldEntry>,
  index: UnsafePointer<Int32>,
  mask: Int,
  keyBytes: UnsafePointer<UInt8>,
  _ key: Span<UInt8>
) -> Int32 {
  let length = key.count
  guard length <= Int(UInt16.max) else { return -1 }
  let word = key._streamPaddedLeadingWord()
  let keyLength = UInt16(truncatingIfNeeded: length)
  let hash = streamFieldHash(word: word, length: keyLength)
  var probe = Int(truncatingIfNeeded: hash) & mask
  while true {
    let slot = index[probe]
    guard slot >= 0 else { return -1 }
    let entry = entries + Int(slot)
    if entry.pointee.keyWord == word && entry.pointee.keyLength == keyLength {
      if length <= 8 || streamFieldTailMatches(entry, keyBytes: keyBytes, key) {
        return slot
      }
    }
    probe = (probe &+ 1) & mask
  }
}

// Outlined on purpose. Measured inlined (`@inline(__always)`): `PartialSink.key` dropped from 12
// callee-saved registers to 6, but the linear scan then stayed out of line as a call to
// `streamMatchField`, and typed Twitter / Twitter escaped lost 5-6%. `PartialSink.key`'s table arm
// no longer calls this: its scan stops at the first candidate and `matchTableKeyTail` carries the
// same compare inline, which is what took the call out of `key`'s loop.
@usableFromInline
@inline(never)
func streamFieldTailMatches(
  _ entry: UnsafePointer<StreamFieldEntry>, keyBytes: UnsafePointer<UInt8>, _ key: Span<UInt8>
) -> Bool {
  key.withUnsafeBufferPointer { buffer in
    // The first word already matched, and the key is longer than a word, so `count - 8` is a
    // byte offset of both keys (the stored one has the same length) and the last word read from
    // it ends exactly at their ends: words from 8 while one fits short of it, then that last
    // word, overlapping what came before. No byte loop and no read past either key.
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

// MARK: - Offsets

/// The byte offset of `member` inside the value at `base`.
///
/// Pointer arithmetic, not `MemoryLayout.offset(of:)`, which needs a key path Embedded Swift
/// rejects. `StreamFieldTableTests` pins the two against each other where key paths exist.
@inlinable
@inline(__always)
public func _streamFieldOffset<Root, Member>(
  _ member: inout Member,
  in base: UnsafeMutablePointer<Root>
) -> Int {
  withUnsafeMutablePointer(to: &member) { pointer in
    UnsafeRawPointer(pointer) - UnsafeRawPointer(base)
  }
}

/// Runs `build` over a prototype instance so the field offsets can be taken from live storage.
@inlinable
public func _streamFields<Root>(
  of type: Root.Type,
  prototype: Root,
  _ build: (UnsafeMutablePointer<Root>) -> [StreamField]
) -> [StreamField] {
  var prototype = prototype
  return withUnsafeMutablePointer(to: &prototype) { build($0) }
}
