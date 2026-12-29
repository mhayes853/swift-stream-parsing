// Flat entry array (blocking entries cost 2x on discarding parses, and pairing key+hash beat
// separate heads/next arrays).
@usableFromInline
struct StreamDictionaryEntry: Sendable {
  @usableFromInline var hash: UInt64
  @usableFromInline var key: String

  @usableFromInline
  init(hash: UInt64, key: consuming String) {
    self.hash = hash
    self.key = key
  }
}

/// An insertion-ordered dictionary with `String` keys, shaped for a parser to write into.
///
/// Entries are appended and never removed, and a snapshot shares everything the parser has already
/// sealed, so reading it after every byte is cheap. The differences from `Dictionary` follow from
/// that:
///
/// - **Order matters.** Iteration is in insertion order, and `==` and `hash(into:)` are order
///   sensitive: `["a": 1, "b": 2]` does not equal `["b": 2, "a": 1]`.
/// - **Keys are bytes.** Keys are matched and compared by their UTF-8 bytes, as they arrive in the
///   document, not by `String`'s canonical equivalence. `"é"` and `"e\u{301}"` are two keys.
/// - **There is no removal.** Assigning `nil` through the subscript does nothing.
/// - **`keys` and `values` copy.** They are arrays built on each access, not views; iterate the
///   dictionary instead when that matters.
/// - **A literal repeats last.** A dictionary literal with a repeated key keeps the last value,
///   where `Dictionary` traps. `Decodable` inserts keys sorted, since a keyed container promises
///   no order.
public struct StreamDictionary<Value> {
  @usableFromInline var entries: ContiguousArray<StreamDictionaryEntry>
  // Blocked so a snapshot shares the blocks: a flat `[Value]` was copied whole per snapshot, -58%
  // on the dictionary snapshot rows.
  @usableFromInline var storedValues: StreamArray<Value>

  // Open-addressed table (-1 empty, <=50% load); empty (not `nil`) below `indexThreshold` because
  // unwrapping `Optional<ContiguousArray>` retains the buffer and breaks uniqueness on the next
  // write.
  @usableFromInline var table: ContiguousArray<Int32>

  // Held outside `storedValues` so a repeated key can diverge from an existing slot without
  // mutating snapshots. `pendingSlot` is -1 when idle, an existing slot on repeat, or
  // `storedValues.count` when new.
  @usableFromInline var pendingValue: Value?
  @usableFromInline var pendingSlot: Int32

  // Live prefix of `entries`; anything past it is predicted keys from an adopted shape. Kept here
  // rather than in padding after `storedValues`; see PROGRESSION.md, "Rejected:
  // `StreamDictionary.entryCount` in the padding in front of `table`".
  @usableFromInline var entryCount: Int32

  @usableFromInline static var indexThreshold: Int { 8 }

  @inlinable
  public init() {
    self.entries = ContiguousArray<StreamDictionaryEntry>()
    self.storedValues = StreamArray<Value>()
    self.table = []
    self.pendingValue = nil
    self.pendingSlot = -1
    self.entryCount = 0
  }

  /// Creates an empty streaming dictionary with storage reserved for at least the expected number
  /// of unique keys. Small dictionaries retain the table-free linear scan representation.
  public init(initialCapacity: Int) {
    self.init()
    self.reserveCapacity(initialCapacity)
  }

  public init(_ elements: some Sequence<(key: String, value: Value)>) {
    self.init()
    for element in elements { self.updateValue(element.value, forKey: element.key) }
  }

  public init(_ dictionary: [String: Value]) {
    self.init()
    for key in dictionary.keys.sorted() { self.updateValue(dictionary[key]!, forKey: key) }
  }

  @inlinable
  var pendingEntryKey: String? {
    guard self.pendingSlot >= 0 else { return nil }
    return self.entries[Int(self.pendingSlot)].key
  }

  @inlinable public var count: Int { Int(self.entryCount) }
  @inlinable public var isEmpty: Bool { self.count == 0 }

  public var keys: [String] { self.map(\.key) }
  public var values: [Value] { self.map(\.value) }

  /// Reserves storage for at least the expected total number of unique keys.
  public mutating func reserveCapacity(_ minimumCapacity: Int) {
    precondition(minimumCapacity >= 0, "StreamDictionary capacity must not be negative")
    if Int(self.entryCount) != self.entries.count { self.detachShape() }
    self.entries.reserveCapacity(minimumCapacity)
    self.storedValues.reserveCapacity(minimumCapacity)
    if minimumCapacity > Self.indexThreshold {
      self.rebuildTable(minimumEntryCapacity: minimumCapacity)
    }
  }

  /// The value stored under `key`, or `nil` when there is none.
  ///
  /// - Important: Assigning `nil` is a no-op. The storage is append only -- entries, their keys
  ///   and their values are three parallel runs indexed by slot, and nothing in the type can take
  ///   an entry out of the middle of them -- so there is no removal to perform. Use the
  ///   non-optional ``updateValue(_:forKey:)`` when a write must be total.
  public subscript(key: String) -> Value? {
    get {
      // By slot, not by comparing `pendingEntryKey`: `String ==` is canonical equivalence, where
      // the table is byte-keyed.
      guard let slot = self.slot(forKey: key) else { return nil }
      if slot == self.pendingSlot { return self.pendingValue }
      return self.storedValues[Int(slot)]
    }
    set {
      guard let newValue else { return }
      self.updateValue(newValue, forKey: key)
    }
  }

  @discardableResult
  public mutating func updateValue(_ value: Value, forKey key: String) -> Value? {
    self.drainPending()
    if let slot = self.slot(forKey: key) {
      let previous = self.storedValues[Int(slot)]
      self.storedValues[Int(slot)] = value
      return previous
    }
    self.append(value, forKey: key, hash: Self.hash(key))
    return nil
  }

  @inlinable
  mutating func drainPending() {
    guard self.pendingSlot >= 0 else { return }
    let slot = Int(self.pendingSlot)
    self.pendingSlot = -1
    let isAppend = slot >= self.storedValues.closedCount
    // Resolved before the payload is projected: both of these mutate `storedValues`.
    let destination =
      isAppend
      ? UnsafeMutableRawPointer(self.storedValues.nextSlot())
      : self.storedValues.uniqueSlotAddress(slot)
    withUnsafeMutablePointer(to: &self.pendingValue) { box in
      // Bitwise move out of offset 0 (single-payload enum) avoids `unsafelyUnwrapped`'s copying
      // retain/release.
      let payload = UnsafeMutableRawPointer(box).assumingMemoryBound(to: Value.self)
      let typed = destination.assumingMemoryBound(to: Value.self)
      if isAppend {
        typed.moveInitialize(from: payload, count: 1)
      } else {
        typed.pointee = payload.move()
      }
      box.initialize(to: nil)
    }
    if isAppend { self.storedValues.advance() }
  }

  // Skips a `swift_isUniquelyReferenced_native` per key with the sink's remembered unique tail. A
  // scalar `StreamValue` keeps `allTrivial` on its block, so a scalar-only object's `deinit`
  // destroys nothing.
  @inlinable
  mutating func drainPending(knownUniqueTail known: inout UInt) {
    guard self.pendingSlot >= 0 else { return }
    let slot = Int(self.pendingSlot)
    self.pendingSlot = -1
    let isAppend = slot >= self.storedValues.closedCount
    let destination: UnsafeMutableRawPointer
    if isAppend {
      if Value.self == StreamValue.self {
        let trivial = withUnsafePointer(to: &self.pendingValue) { box in
          UnsafeRawPointer(box).assumingMemoryBound(to: StreamValue.self).pointee.isTrivial
        }
        let slotPtr = self.storedValues.nextTrivialSlot(knownUniqueTail: &known)
        if !trivial {
          self.storedValues.tail.unsafelyUnwrapped.headerPointer.pointee.allTrivial = 0
        }
        destination = UnsafeMutableRawPointer(slotPtr)
      } else {
        destination = UnsafeMutableRawPointer(self.storedValues.nextSlot(knownUniqueTail: &known))
      }
    } else {
      destination = self.storedValues.uniqueSlotAddress(slot)
    }
    withUnsafeMutablePointer(to: &self.pendingValue) { box in
      let payload = UnsafeMutableRawPointer(box).assumingMemoryBound(to: Value.self)
      let typed = destination.assumingMemoryBound(to: Value.self)
      if isAppend {
        typed.moveInitialize(from: payload, count: 1)
      } else {
        typed.pointee = payload.move()
      }
      box.initialize(to: nil)
    }
    if isAppend { self.storedValues.advance() }
  }

  @inlinable
  mutating func append(_ value: Value, forKey key: String, hash: UInt64) {
    self.appendEntry(forKey: key, hash: hash)
    self.storedValues.append(value)
  }

  @discardableResult
  @inlinable
  mutating func appendEntry(
    forKey key: consuming String,
    hash: UInt64,
    vacantBucket: Int = -1
  ) -> Int32 {
    var vacantBucket = vacantBucket
    let slot = self.entryCount
    // This key is not the one the adopted shape predicted. Detaching rebuilds the table, which
    // makes the caller's bucket stale.
    if _slowPath(Int(slot) != self.entries.count) {
      self.detachShape()
      vacantBucket = -1
    }
    // Skips the 1 -> 2 -> 4 reallocations for small objects; an empty object never allocates.
    if _slowPath(slot == 0 && self.entries.capacity == 0) {
      self.entries.reserveCapacity(4)
    }
    self.entries.append(StreamDictionaryEntry(hash: hash, key: consume key))
    self.entryCount = slot &+ 1
    guard !self.table.isEmpty else {
      if self.entries.count > Self.indexThreshold { self.rebuildTable() }
      return slot
    }
    guard self.entries.count * 2 <= self.table.count else {
      self.rebuildTable()
      return slot
    }
    if vacantBucket >= 0 {
      // `vacantBucket` came from the caller's own probe, so it is only valid while the table has
      // not changed: every arm that can rebuild it has already returned.
      assert(self.table[vacantBucket] < 0)
      self.table[vacantBucket] = slot
      return slot
    }
    self.claim(slot: slot, hash: hash)
    return slot
  }

  // Only `appendEntry` and `reserveCapacity` need this: every reader stops at `entryCount`.
  @inlinable
  @inline(never)
  mutating func detachShape() {
    let count = Int(self.entryCount)
    var owned = ContiguousArray<StreamDictionaryEntry>()
    owned.reserveCapacity(Swift.max(count &* 2, 4))
    self.entries.withUnsafeBufferPointer { shared in
      owned.append(contentsOf: UnsafeBufferPointer(start: shared.baseAddress, count: count))
    }
    self.entries = owned
    self.table = []
    if count > Self.indexThreshold { self.rebuildTable() }
  }

  // The key must be known to be absent, so the first empty bucket is the answer.
  @inlinable
  mutating func claim(slot: Int32, hash: UInt64) {
    let mask = self.table.count - 1
    var probe = Int(hash & UInt64(mask))
    while self.table[probe] >= 0 { probe = (probe &+ 1) & mask }
    self.table[probe] = slot
  }

  @inlinable
  mutating func rebuildTable(minimumEntryCapacity: Int = 0) {
    var capacity = 16
    let entryCapacity = Swift.max(self.entries.count, minimumEntryCapacity)
    while capacity < entryCapacity * 2 { capacity &*= 2 }
    if self.table.count >= capacity { return }
    var built = ContiguousArray<Int32>(repeating: -1, count: capacity)
    let mask = capacity - 1
    var slot = 0
    while slot < self.entries.count {
      var probe = Int(self.entries[slot].hash & UInt64(mask))
      while built[probe] >= 0 { probe = (probe &+ 1) & mask }
      built[probe] = Int32(slot)
      slot &+= 1
    }
    self.table = built
  }
}

// MARK: - Lookup

extension StreamDictionary {
  // A fixed basis rather than a seeded `Hasher`, which keeps this inside the Embedded subset.
  // Collided keys only degrade to the scan the table replaces.
  @inlinable
  static func hash(_ key: UnsafeBufferPointer<UInt8>) -> UInt64 {
    guard let base = key.baseAddress else { return streamHashBytes(base: emptyKeyAddress, count: 0) }
    return streamHashBytes(base: UnsafeRawPointer(base), count: key.count)
  }

  @usableFromInline
  static func hash(_ key: String) -> UInt64 {
    var key = key
    return key.withUTF8 { Self.hash($0) }
  }

  @inlinable
  @inline(__always)
  static func slotLinear(
    entries: UnsafeBufferPointer<StreamDictionaryEntry>,
    keyBase: UnsafeRawPointer,
    keyCount: Int,
    hash: UInt64
  ) -> Int32? {
    guard let base = entries.baseAddress else { return nil }
    let count = entries.count
    var slot = 0
    while slot < count {
      if base[slot].hash == hash,
        _streamEntryKeyMatches(
          base + slot,
          UnsafeBufferPointer(
            start: keyCount == 0 ? nil : keyBase.assumingMemoryBound(to: UInt8.self),
            count: keyCount
          )
        )
      {
        return Int32(slot)
      }
      slot &+= 1
    }
    return nil
  }

  // Outlined so borrowing `entries` and `table` outside this call keeps both `withUnsafeBufferPointer`
  // closures tiny enough to inline into `_openValue` with zero retains on `entries` or `table`.
  @inlinable
  @inline(never)
  static func slotIndexed(
    entries: UnsafeBufferPointer<StreamDictionaryEntry>,
    table: UnsafeBufferPointer<Int32>,
    forKey key: UnsafeBufferPointer<UInt8>,
    hash: UInt64,
    vacantBucket: inout Int
  ) -> Int32? {
    guard let base = entries.baseAddress, !entries.isEmpty else { return nil }
    let index = table.baseAddress.unsafelyUnwrapped
    let mask = table.count - 1
    var probe = Int(hash & UInt64(mask))
    while true {
      let slot = index[probe]
      guard slot >= 0 else {
        vacantBucket = probe
        return nil
      }
      // `entries` is the dictionary's prefix of the buffer the table indexes: a slot past it is a
      // shape's predicted key, which is not an entry yet.
      let position = Int(slot)
      if position < entries.count, base[position].hash == hash,
        _streamEntryKeyMatches(base + position, key)
      {
        return slot
      }
      probe = (probe &+ 1) & mask
    }
  }

  // Static + forced inline: an out-of-line method on `self` staged the whole struct (`memcpy` per
  // key). Writes `vacantBucket` on indexed miss.
  @inlinable
  @inline(__always)
  static func slot(
    entries: UnsafeBufferPointer<StreamDictionaryEntry>,
    table: UnsafeBufferPointer<Int32>,
    forKey key: UnsafeBufferPointer<UInt8>,
    hash: UInt64,
    vacantBucket: inout Int
  ) -> Int32? {
    // Tested on the counts: an empty `ContiguousArray` still yields a non-nil base address, which
    // would send an unindexed dictionary down the table path with `mask == -1`.
    guard !entries.isEmpty else { return nil }
    guard !table.isEmpty else {
      return Self.slotLinear(
        entries: entries,
        keyBase: key.baseAddress.map(UnsafeRawPointer.init) ?? emptyKeyAddress,
        keyCount: key.count,
        hash: hash
      )
    }
    return Self.slotIndexed(
      entries: entries, table: table, forKey: key, hash: hash, vacantBucket: &vacantBucket
    )
  }

  @inlinable
  func slot(
    forKey key: UnsafeBufferPointer<UInt8>,
    hash: UInt64,
    vacantBucket: inout Int
  ) -> Int32? {
    let count = Int(self.entryCount)
    return self.entries.withUnsafeBufferPointer { entries in
      self.table.withUnsafeBufferPointer { table in
        Self.slot(
          entries: UnsafeBufferPointer(start: entries.baseAddress, count: count),
          table: table, forKey: key, hash: hash, vacantBucket: &vacantBucket
        )
      }
    }
  }

  @inlinable
  func slot(forKey key: UnsafeBufferPointer<UInt8>, hash: UInt64) -> Int32? {
    var vacantBucket = -1
    return self.slot(forKey: key, hash: hash, vacantBucket: &vacantBucket)
  }

  @inlinable
  func slot(forKey key: String) -> Int32? {
    var key = key
    return key.withUTF8 { buffer in self.slot(forKey: buffer, hash: Self.hash(buffer)) }
  }

}

// MARK: - View

extension StreamDictionary where Value: StreamPartial {
  /// A borrowed window onto the dictionary, for reading a value by key without copying the
  /// dictionary or the value.
  ///
  /// Unlike ``StreamArray``, the values are not exposed as a bulk `Span`: a repeated key resumes
  /// the slot it already has, so that position can briefly hold a stale value while the live one is
  /// still being written. `subscript(key:)` reads around that, which a raw span could not.
  // `@inlinable` throughout for the reason given on `StreamArray.View`.
#if LifetimeView
  public struct View: ~Copyable, ~Escapable {
    @usableFromInline let storage: UnsafeMutablePointer<StreamDictionary<Value>>

    @inlinable
    @_lifetime(borrow storage)
    init(_ storage: UnsafeMutableRawPointer) {
      self.storage = storage.assumingMemoryBound(to: StreamDictionary<Value>.self)
    }

    /// The number of entries.
    @inlinable
    public var count: Int { self.storage.pointee.count }

    /// A copy of the whole dictionary, for callers that want an escaping snapshot rather than a
    /// single value read by key. The blocks are retained, not copied; the open value is copied,
    /// which is what makes the copy stable while parsing continues.
    @inlinable
    public var value: StreamDictionary<Value> { self.storage.pointee }

    /// A view onto the value stored under `key`, or `nil` when there is no such entry.
    @inlinable
    public subscript(key: String) -> Value.View? {
      @_lifetime(borrow self)
      get {
        // Address first, view once, for the compiler crash noted on `StreamArray.View`'s subscript.
        let address: UnsafeMutableRawPointer?
        if let slot = self.storage.pointee.slot(forKey: key) {
          if slot == self.storage.pointee.pendingSlot {
            address =
              self.storage.pointee.pendingValue == nil
              ? nil
              : withUnsafeMutablePointer(to: &self.storage.pointee.pendingValue) {
                UnsafeMutableRawPointer($0)
              }
          } else {
            address = self.storage.pointee.storedValues.elementAddress(Int(slot))
          }
        } else {
          address = nil
        }
        guard let address else { return nil }
        return _overrideLifetime(Value.streamView(address), borrowing: self)
      }
    }
  }

  @inlinable
  @_lifetime(borrow storage)
  public static func streamView(_ storage: UnsafeMutableRawPointer) -> View {
    View(storage)
  }
#else
  /// An unsafe zero-copy window onto the dictionary.
  ///
  /// The view may escape, so every access requires the caller to ensure that its originating
  /// stream is still alive and that parsing has not invalidated the addressed storage.
  @unsafe
  public struct View: ~Copyable {
    @usableFromInline let storage: UnsafeMutablePointer<StreamDictionary<Value>>

    @inlinable
    init(_ storage: UnsafeMutableRawPointer) {
      self.storage = storage.assumingMemoryBound(to: StreamDictionary<Value>.self)
    }

    /// The number of entries.
    @inlinable
    public var count: Int { self.storage.pointee.count }

    /// A copy of the whole dictionary, for callers that want an escaping snapshot.
    @inlinable
    public var value: StreamDictionary<Value> { self.storage.pointee }

    /// A view onto the value stored under `key`, or `nil` when there is no such entry.
    @inlinable
    public subscript(key: String) -> Value.View? {
      let address: UnsafeMutableRawPointer?
      if let slot = self.storage.pointee.slot(forKey: key) {
        if slot == self.storage.pointee.pendingSlot {
          address =
            self.storage.pointee.pendingValue == nil
            ? nil
            : withUnsafeMutablePointer(to: &self.storage.pointee.pendingValue) {
              UnsafeMutableRawPointer($0)
            }
        } else {
          address = self.storage.pointee.storedValues.elementAddress(Int(slot))
        }
      } else {
        address = nil
      }
      guard let address else { return nil }
      return Value.streamView(address)
    }
  }

  @inlinable
  @unsafe
  public static func streamView(_ storage: UnsafeMutableRawPointer) -> View {
    View(storage)
  }
#endif
}

// MARK: - Parsing support

extension StreamDictionary {
  // Precondition: `template` is `.some`. Do not fuse `drainPending()` into the open (-32%) or fold
  // the overloads into one helper (loses `Value` specialisation); see PROGRESSION.md,
  // "`StreamDictionary._openValue`: three shapes, each measured".
  @inlinable
  public mutating func _openValue(
    forKey key: Span<UInt8>,
    copyingSome template: UnsafePointer<Value?>
  ) -> UnsafeMutableRawPointer {
    self.drainPending()
    assert(self.pendingValue == nil)
    var isNew = false
    key.withUnsafeBufferPointer { buffer in
      let hash = Self.hash(buffer)
      var vacantBucket = -1
      // Probed through the two buffers rather than through `self`: see `slot(entries:table:...)`.
      let count = Int(self.entryCount)
      let existing = self.entries.withUnsafeBufferPointer { entries in
        self.table.withUnsafeBufferPointer { table in
          Self.slot(
            entries: UnsafeBufferPointer(start: entries.baseAddress, count: count),
            table: table, forKey: buffer, hash: hash, vacantBucket: &vacantBucket
          )
        }
      }
      if let existing {
        self.pendingSlot = existing
        self.pendingValue = self.storedValues[Int(existing)]
      } else {
        self.pendingSlot = self.appendEntry(
          forKey: _streamMakeKeyString(buffer),
          hash: hash,
          vacantBucket: vacantBucket
        )
        isNew = true
      }
    }
    guard isNew else {
      return withUnsafeMutablePointer(to: &self.pendingValue) { UnsafeMutableRawPointer($0) }
    }
    return withUnsafeMutablePointer(to: &self.pendingValue) { box in
      _streamCopyInitializeSome(box, from: template)
      return UnsafeMutableRawPointer(box)
    }
  }

  // Precondition: `initial` is `.some`. Used when construction beats copying
  // (`_streamOpensByConstruction`).
  @inlinable
  public mutating func _openValue(
    forKey key: Span<UInt8>,
    constructingSome initial: @autoclosure () -> Value?
  ) -> UnsafeMutableRawPointer {
    self.drainPending()
    assert(self.pendingValue == nil)
    var isNew = false
    key.withUnsafeBufferPointer { buffer in
      let hash = Self.hash(buffer)
      var vacantBucket = -1
      let count = Int(self.entryCount)
      let existing = self.entries.withUnsafeBufferPointer { entries in
        self.table.withUnsafeBufferPointer { table in
          Self.slot(
            entries: UnsafeBufferPointer(start: entries.baseAddress, count: count),
            table: table, forKey: buffer, hash: hash, vacantBucket: &vacantBucket
          )
        }
      }
      if let existing {
        self.pendingSlot = existing
        self.pendingValue = self.storedValues[Int(existing)]
      } else {
        self.pendingSlot = self.appendEntry(
          forKey: _streamMakeKeyString(buffer),
          hash: hash,
          vacantBucket: vacantBucket
        )
        isNew = true
      }
    }
    guard isNew else {
      return withUnsafeMutablePointer(to: &self.pendingValue) { UnsafeMutableRawPointer($0) }
    }
    return withUnsafeMutablePointer(to: &self.pendingValue) { box in
      box.initialize(to: initial())
      return UnsafeMutableRawPointer(box)
    }
  }

  @inlinable
  mutating func _openValue(
    forKey key: Span<UInt8>,
    constructingSome initial: @autoclosure () -> Value?,
    knownUniqueTail known: inout UInt
  ) -> UnsafeMutableRawPointer {
    if self.pendingSlot >= 0 { self.drainPending(knownUniqueTail: &known) }
    assert(self.pendingValue == nil)
    // Separate `Span` borrows keep `inout self` out of closures, eliminating ARC traffic on
    // `entries`/`table` and the key string.
    let hash = key.withUnsafeBufferPointer { buffer in
      guard let base = buffer.baseAddress else { return streamHashBytes(base: emptyKeyAddress, count: 0) }
      return streamHashBytes(base: UnsafeRawPointer(base), count: buffer.count)
    }
    var vacantBucket = -1
    var existing: Int32? = nil
    let count = Int(self.entryCount)
    if count != 0 {
      if self.table.isEmpty {
        existing = self.entries.withUnsafeBufferPointer { entries in
          key.withUnsafeBufferPointer { buffer in
            Self.slotLinear(
              entries: UnsafeBufferPointer(start: entries.baseAddress, count: count),
              keyBase: buffer.baseAddress.map(UnsafeRawPointer.init) ?? emptyKeyAddress,
              keyCount: buffer.count,
              hash: hash
            )
          }
        }
      } else {
        existing = self.entries.withUnsafeBufferPointer { entries in
          self.table.withUnsafeBufferPointer { table in
            key.withUnsafeBufferPointer { buffer in
              Self.slotIndexed(
                entries: UnsafeBufferPointer(start: entries.baseAddress, count: count),
                table: table, forKey: buffer, hash: hash, vacantBucket: &vacantBucket
              )
            }
          }
        }
      }
    }
    if let existing {
      self.pendingSlot = existing
      self.pendingValue = self.storedValues[Int(existing)]
      return withUnsafeMutablePointer(to: &self.pendingValue) { UnsafeMutableRawPointer($0) }
    }
    let keyString = key.withUnsafeBufferPointer { _streamMakeKeyString($0) }
    self.pendingSlot = self.appendEntry(
      forKey: consume keyString,
      hash: hash,
      vacantBucket: vacantBucket
    )
    return withUnsafeMutablePointer(to: &self.pendingValue) { box in
      box.initialize(to: initial())
      return UnsafeMutableRawPointer(box)
    }
  }

  // Shape-predicted open for `StreamValue` objects: a predicted key skips hashing, probing, and
  // `String` creation (96.6% hit rate on Twitter). See PROGRESSION.md, "Landed: `StreamValue`
  // objects adopt the key list of an earlier object".
  @inlinable
  mutating func _openValue(
    forKey key: Span<UInt8>,
    constructingSome initial: @autoclosure () -> Value?,
    shapes: UnsafeMutablePointer<StreamDictionaryShape>,
    knownUniqueTail known: inout UInt
  ) -> UnsafeMutableRawPointer {
    if self.pendingSlot >= 0 { self.drainPending(knownUniqueTail: &known) }
    assert(self.pendingValue == nil)
    let index = Int(self.entryCount)
    if index < self.entries.count {
      let predicted = self.entries.withUnsafeBufferPointer { entries in
        key.withUnsafeBufferPointer { buffer in
          _streamPredictedKeyMatches(entries.baseAddress.unsafelyUnwrapped + index, buffer)
        }
      }
      if predicted || self.switchShape(at: index, forKey: key, shapes: shapes) {
        self.entryCount = Int32(truncatingIfNeeded: index &+ 1)
        self.pendingSlot = Int32(truncatingIfNeeded: index)
        return withUnsafeMutablePointer(to: &self.pendingValue) { box in
          box.initialize(to: initial())
          return UnsafeMutableRawPointer(box)
        }
      }
    } else if index == 0 {
      let shape = key.withUnsafeBufferPointer { buffer -> UnsafeMutablePointer<StreamDictionaryShape>? in
        let hash =
          buffer.baseAddress.map { streamHashBytes(base: UnsafeRawPointer($0), count: buffer.count) }
          ?? streamHashBytes(base: emptyKeyAddress, count: 0)
        let set = StreamDictionaryShape.set(shapes, forFirstKeyHash: hash)
        var way = 0
        while way < StreamDictionaryShape.ways {
          let matches = (set + way).pointee.entries.withUnsafeBufferPointer { entries in
            entries.count != 0 && entries.baseAddress.unsafelyUnwrapped.pointee.hash == hash
              && _streamPredictedKeyMatches(entries.baseAddress.unsafelyUnwrapped, buffer)
          }
          if matches { return set + way }
          way &+= 1
        }
        return nil
      }
      if let shape {
        self.entries = shape.pointee.entries
        self.table = shape.pointee.table
        self.storedValues.reserveFirstTail(self.entries.count)
        self.entryCount = 1
        self.pendingSlot = 0
        return withUnsafeMutablePointer(to: &self.pendingValue) { box in
          box.initialize(to: initial())
          return UnsafeMutableRawPointer(box)
        }
      }
    }
    return self._openValue(forKey: key, constructingSome: initial(), knownUniqueTail: &known)
  }

  // Outlined: runs at most once per object to switch to a cached shape matching keys `0...index`.
  @inlinable
  @inline(never)
  mutating func switchShape(
    at index: Int, forKey key: Span<UInt8>, shapes: UnsafeMutablePointer<StreamDictionaryShape>
  ) -> Bool {
    let found = self.entries.withUnsafeBufferPointer { mine -> UnsafeMutablePointer<StreamDictionaryShape>? in
      let first = mine.baseAddress.unsafelyUnwrapped
      let set = StreamDictionaryShape.set(shapes, forFirstKeyHash: first.pointee.hash)
      var way = 0
      while way < StreamDictionaryShape.ways {
        let continues = (set + way).pointee.entries.withUnsafeBufferPointer { other -> Bool in
          guard let base = other.baseAddress, base != first, other.count > index else { return false }
          let matches = key.withUnsafeBufferPointer { _streamPredictedKeyMatches(base + index, $0) }
          guard matches else { return false }
          var position = 0
          while position < index {
            guard _streamStoredKeysEqual(first + position, base + position) else { return false }
            position &+= 1
          }
          return true
        }
        if continues { return set + way }
        way &+= 1
      }
      return nil
    }
    guard let found else { return false }
    self.entries = found.pointee.entries
    self.table = found.pointee.table
    return true
  }

  // Caches an owned key list in `shapes` (MRU first); partial shape prefixes are skipped.
  // `mutating` only for pass-by-address, avoiding a copying retain of every buffer.
  @inlinable
  mutating func _installShape(into shapes: UnsafeMutablePointer<StreamDictionaryShape>) {
    let count = Int(self.entryCount)
    guard count != 0 else { return }
    let cached = self.entries.withUnsafeBufferPointer { mine -> Bool in
      let first = mine.baseAddress.unsafelyUnwrapped
      let set = StreamDictionaryShape.set(shapes, forFirstKeyHash: first.pointee.hash)
      if set.pointee.entries.withUnsafeBufferPointer({ $0.baseAddress == first }) { return true }
      if (set + 1).pointee.entries.withUnsafeBufferPointer({ $0.baseAddress == first }) {
        // Bitwise: the two shapes trade places and no reference count changes.
        let front = set.move()
        set.moveInitialize(from: set + 1, count: 1)
        (set + 1).initialize(to: front)
        return true
      }
      return false
    }
    guard !cached, count == self.entries.count, count <= StreamDictionaryShape.maximumCount
    else { return }
    let set = StreamDictionaryShape.set(shapes, forFirstKeyHash: self.entries[0].hash)
    (set + 1).pointee = set.move()
    set.initialize(to: StreamDictionaryShape(entries: self.entries, table: self.table))
  }

  @inlinable
  public mutating func _openValue(
    forKey key: Span<UInt8>,
    initial: @autoclosure () -> Value
  ) -> UnsafeMutableRawPointer {
    self.drainPending()
    key.withUnsafeBufferPointer { buffer in
      let hash = Self.hash(buffer)
      var vacantBucket = -1
      if let existing = self.slot(forKey: buffer, hash: hash, vacantBucket: &vacantBucket) {
        self.pendingSlot = existing
        self.pendingValue = self.storedValues[Int(existing)]
      } else {
        self.pendingSlot = self.appendEntry(
          forKey: _streamMakeKeyString(buffer),
          hash: hash,
          vacantBucket: vacantBucket
        )
        self.pendingValue = initial()
      }
    }
    return withUnsafeMutablePointer(to: &self.pendingValue) { UnsafeMutableRawPointer($0) }
  }

  @inlinable
  mutating func _openValue(
    forKey key: Span<UInt8>,
    initial: @autoclosure () -> Value,
    knownUniqueTail known: inout UInt
  ) -> UnsafeMutableRawPointer {
    self.drainPending(knownUniqueTail: &known)
    key.withUnsafeBufferPointer { buffer in
      let hash = Self.hash(buffer)
      var vacantBucket = -1
      let count = Int(self.entryCount)
      let existing = self.entries.withUnsafeBufferPointer { entries in
        self.table.withUnsafeBufferPointer { table in
          Self.slot(
            entries: UnsafeBufferPointer(start: entries.baseAddress, count: count),
            table: table, forKey: buffer, hash: hash, vacantBucket: &vacantBucket
          )
        }
      }
      if let existing {
        self.pendingSlot = existing
        self.pendingValue = self.storedValues[Int(existing)]
      } else {
        self.pendingSlot = self.appendEntry(
          forKey: _streamMakeKeyString(buffer),
          hash: hash,
          vacantBucket: vacantBucket
        )
        self.pendingValue = initial()
      }
    }
    return withUnsafeMutablePointer(to: &self.pendingValue) { UnsafeMutableRawPointer($0) }
  }
}

// MARK: - Collection

// `@inlinable` so client loops specialise instead of fetching generic metadata per step.
extension StreamDictionary: Sequence, Collection {
  public typealias Element = (key: String, value: Value)

  @inlinable public var startIndex: Int { 0 }
  @inlinable public var endIndex: Int { self.count }
  @inlinable public func index(after position: Int) -> Int { position + 1 }

  @inlinable
  public subscript(position: Int) -> Element {
    if self.pendingSlot >= 0, position == Int(self.pendingSlot) {
      return (
        key: self.pendingEntryKey.unsafelyUnwrapped,
        value: self.pendingValue.unsafelyUnwrapped
      )
    }
    return (key: self.entries[position].key, value: self.storedValues[position])
  }
}

extension StreamDictionary: Equatable where Value: Equatable {
  // Keys compare byte-wise, as the table stores them: under `String ==`, dictionaries keyed `"é"`
  // and `"e\u{301}"` were equal while a lookup of `"é"` found a value in only one of them.
  public static func == (lhs: Self, rhs: Self) -> Bool {
    guard lhs.count == rhs.count else { return false }
    for position in lhs.startIndex..<lhs.endIndex {
      let (left, right) = (lhs[position], rhs[position])
      guard left.value == right.value, left.key.utf8.elementsEqual(right.key.utf8) else {
        return false
      }
    }
    return true
  }
}

extension StreamDictionary: Sendable where Value: Sendable {}

#if !hasFeature(Embedded)
  extension StreamDictionary: CustomStringConvertible {
    public var description: String {
      guard !self.isEmpty else { return "[:]" }
      return "["
        + self.map { "\(String(reflecting: $0.key)): \(String(reflecting: $0.value))" }
          .joined(separator: ", ")
        + "]"
    }
  }

#endif

extension StreamDictionary: ExpressibleByDictionaryLiteral {
  public init(dictionaryLiteral elements: (String, Value)...) {
    self.init()
    for (key, value) in elements { self.updateValue(value, forKey: key) }
  }
}

// MARK: - Bridging

extension Dictionary where Key == String {
  public init(_ streamDictionary: StreamDictionary<Value>) {
    self.init(minimumCapacity: streamDictionary.count)
    for element in streamDictionary { self[element.key] = element.value }
  }
}

extension StreamDictionary: StreamInitializable {
  @inlinable
  public static func streamInitialValue() -> Self { Self() }
}

extension StreamDictionary: StreamParseable where Value: StreamPartial {
  public typealias Partial = Self
}

// Shared immutable key list cached in a 2-way set-associative table indexed by the first key's
// hash (1-way dropped Twitter's prediction hit rate to 90.1%).
@usableFromInline
struct StreamDictionaryShape {
  @usableFromInline var entries: ContiguousArray<StreamDictionaryEntry>
  @usableFromInline var table: ContiguousArray<Int32>

  @usableFromInline
  init() {
    self.entries = []
    self.table = []
  }

  @usableFromInline
  init(entries: ContiguousArray<StreamDictionaryEntry>, table: ContiguousArray<Int32>) {
    self.entries = entries
    self.table = table
  }

  // A power of two: the sets are direct mapped.
  @usableFromInline static var setCount: Int { 32 }
  @usableFromInline static var ways: Int { 2 }
  @usableFromInline static var cacheCount: Int { Self.setCount &* Self.ways }

  // Caps retained shape memory so large unique-key maps are not kept in the cache.
  @usableFromInline static var maximumCount: Int { 128 }

  @inlinable
  @inline(__always)
  static func set(
    _ shapes: UnsafeMutablePointer<StreamDictionaryShape>, forFirstKeyHash hash: UInt64
  ) -> UnsafeMutablePointer<StreamDictionaryShape> {
    shapes + Int(hash & UInt64(Self.setCount &- 1)) &* Self.ways
  }
}

// Equal bits are an equal value whatever `String`'s layout, which settles nearly all of them. Not
// `==`, which is canonical equivalence where keys here are bytes.
@usableFromInline
func _streamStoredKeysEqual(
  _ lhs: UnsafePointer<StreamDictionaryEntry>, _ rhs: UnsafePointer<StreamDictionaryEntry>
) -> Bool {
  guard lhs.pointee.hash == rhs.pointee.hash else { return false }
  let identical = withUnsafeBytes(of: lhs.pointee.key) { left in
    withUnsafeBytes(of: rhs.pointee.key) { right in
      var byte = 0
      while byte < left.count {
        if left[byte] != right[byte] { return false }
        byte &+= 1
      }
      return true
    }
  }
  return identical || lhs.pointee.key.utf8.elementsEqual(rhs.pointee.key.utf8)
}

// Outlined (only runs on 64-bit hash match) so probe loops stay small enough to inline; pointer
// parameter avoids copying `entries`.
@usableFromInline
@inline(never)
func _streamEntryKeyMatches(
  _ entry: UnsafePointer<StreamDictionaryEntry>,
  _ key: UnsafeBufferPointer<UInt8>
) -> Bool {
  _streamPredictedKeyMatches(entry, key)
}

// Inlined for shape prediction, where the check runs every key and almost always matches.
@inlinable
@inline(__always)
func _streamPredictedKeyMatches(
  _ entry: UnsafePointer<StreamDictionaryEntry>,
  _ key: UnsafeBufferPointer<UInt8>
) -> Bool {
  let equal = entry.pointee.key.utf8.withContiguousStorageIfAvailable { storage in
    storage.count == key.count
      && (storage.baseAddress == nil || key.baseAddress == nil
        || streamKeyBytesEqual(
          UnsafeRawPointer(storage.baseAddress.unsafelyUnwrapped),
          UnsafeRawPointer(key.baseAddress.unsafelyUnwrapped),
          count: storage.count
        ))
  }
  guard let equal else { return _streamForeignKeyMatches(entry.pointee.key, key) }
  return equal
}

// Outlined slow path for non-contiguous `String`s so force-inlined `slot` doesn't pull
// `Sequence.elementsEqual` into callers.
@inline(never)
@usableFromInline
func _streamForeignKeyMatches(_ stored: String, _ key: UnsafeBufferPointer<UInt8>) -> Bool {
  stored.utf8.elementsEqual(key)
}

// On arm64 a short ASCII key skips `String(decoding:as:)`'s UTF-8 repair path; 69.5% of Twitter's
// keys qualify. Not taken on x86-64: see PROGRESSION.md, "Rejected: the short-ASCII dictionary key
// path on x86-64".
@inline(never)
@usableFromInline
func _streamMakeKeyString(_ buffer: UnsafeBufferPointer<UInt8>) -> String {
  #if arch(arm64) && !hasFeature(Embedded)
    if #available(macOS 11.0, iOS 14.0, tvOS 14.0, watchOS 7.0, *) {
      let count = buffer.count
      guard count > 0, let base = buffer.baseAddress else { return "" }
      if count <= 15 {
        let source = UnsafeRawPointer(base)
        let highBits: UInt64
        if count >= 8 {
          highBits =
            source.loadUnaligned(as: UInt64.self)
            | source.loadUnaligned(fromByteOffset: count &- 8, as: UInt64.self)
        } else if count >= 4 {
          highBits = UInt64(
            source.loadUnaligned(as: UInt32.self)
              | source.loadUnaligned(fromByteOffset: count &- 4, as: UInt32.self)
          )
        } else {
          highBits = UInt64(
            source.load(as: UInt8.self)
              | source.load(fromByteOffset: count &>> 1, as: UInt8.self)
              | source.load(fromByteOffset: count &- 1, as: UInt8.self)
          )
        }
        if (highBits & 0x8080_8080_8080_8080) == 0 {
          return String(unsafeUninitializedCapacity: count) { dst in
            let target = UnsafeMutableRawPointer(dst.baseAddress.unsafelyUnwrapped)
            if count >= 8 {
              target.storeBytes(of: source.loadUnaligned(as: UInt64.self), as: UInt64.self)
              target.storeBytes(
                of: source.loadUnaligned(fromByteOffset: count &- 8, as: UInt64.self),
                toByteOffset: count &- 8, as: UInt64.self
              )
            } else if count >= 4 {
              target.storeBytes(of: source.loadUnaligned(as: UInt32.self), as: UInt32.self)
              target.storeBytes(
                of: source.loadUnaligned(fromByteOffset: count &- 4, as: UInt32.self),
                toByteOffset: count &- 4, as: UInt32.self
              )
            } else {
              target.storeBytes(of: source.load(as: UInt8.self), as: UInt8.self)
              if count > 1 {
                target.storeBytes(
                  of: source.load(fromByteOffset: count &>> 1, as: UInt8.self),
                  toByteOffset: count &>> 1, as: UInt8.self
                )
              }
              if count > 2 {
                target.storeBytes(
                  of: source.load(fromByteOffset: count &- 1, as: UInt8.self),
                  toByteOffset: count &- 1, as: UInt8.self
                )
              }
            }
            return count
          }
        }
      }
    }
  #endif
  return String(decoding: buffer, as: UTF8.self)
}

// An empty buffer has no base address, and hashing zero bytes never reads one; this gives the
// hash a non-null address to be handed rather than a branch inside it.
@usableFromInline
nonisolated(unsafe) let emptyKeyAddress = UnsafeRawPointer(bitPattern: 0x1000).unsafelyUnwrapped

// MARK: - Breakdown hooks (temporary)

// For the benchmark package, which cannot see `package` or `@usableFromInline` symbols. Remove with
// the measurement it supports.
extension StreamDictionary {
  @_spi(Benchmarking)
  public var _benchmarkStoredHashes: [UInt64] {
    self.entries.prefix(Int(self.entryCount)).map(\.hash)
  }

}
