// Dictionary storage the parser can hold a pointer into, and that a snapshot can copy without
// copying the entries. `Dictionary` rehashes and relocates on insertion, so it offers no address to
// write a nested value through; entries here are append only and insertion ordered, and lookups go
// through a byte keyed slot table rather than a `[String: Int]`.
// Measured: blocking the *entry* storage the way `StreamArray` blocks elements cost 2x on the
// discarding path, and key-with-hash in one array beat a heads/next pair; keep both forms.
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
  // The key and the hash that guards it, kept in one buffer so a probe reads one cache line and a
  // retained state copies one thing.
  @usableFromInline var entries: ContiguousArray<StreamDictionaryEntry>
  // Blocked like an array's elements and for the same reason: a snapshot shares the blocks instead
  // of copying them, and the open value is the array's own inline `pending` slot, so a repeated key
  // resumes in the slot it already has. Measured: a flat `[Value]` copied the whole value array per
  // byte on a snapshot-per-byte parse, -58% on the dictionary snapshot rows.
  @usableFromInline var storedValues: StreamArray<Value>

  // Open addressed slot table, -1 where empty, held at half load since linear probing degrades
  // sharply past that. Empty below `indexThreshold`, where a scan over `entries` measures the same,
  // rather than `nil`: an `Optional<ContiguousArray>` cannot be handed to a borrowing probe without
  // unwrapping, and every unwrap is a retain that makes the buffer non-unique for the next write.
  @usableFromInline var table: ContiguousArray<Int32>

  // The entry being parsed, held inline so the parser's frame points at a slot no other value can
  // see. It cannot borrow the values array's open element, because a repeated key's open value is
  // an element the array already holds and a kept state can see. `pendingSlot` is -1 when nothing
  // is open, an existing slot when the key repeats, and `storedValues.count` when it is new.
  @usableFromInline var pendingValue: Value?
  @usableFromInline var pendingSlot: Int32

  // The entries that are this dictionary's: a prefix of `entries`. The two counts are equal except
  // while the buffer is a *shape* -- the key list of an earlier dictionary in the same document,
  // adopted by reference because objects beside each other mostly repeat their keys in the same
  // order (`_openValue(forKey:shapes:knownUniqueTail:)`). The entries past the prefix are then the
  // keys predicted to arrive next: nothing reads them but that prediction, and the first key that
  // breaks it copies the prefix out (`detachShape`).
  //
  // Following `pendingSlot` it makes a `StreamDictionary<StreamValue>` 84 bytes where it was 80,
  // and its box a 112-byte allocation where it was 96. Declared after `storedValues` it would take
  // four bytes of padding instead; that was built and not taken. See PROGRESSION.md.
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
      // the table is byte-keyed, so `"é"` found the pending `"e\u{301}"`'s value.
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

  // Writes the open entry into storage: an appended value moves into the slot it will live in, a
  // repeated key's value is assigned into the element it already occupies, that block made unique
  // first. Both happen inside this call, so no state can be taken between the uniqueness check and
  // the write -- the whole reason the open value is held here.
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
      // Moved out bitwise, not unwrapped: `unsafelyUnwrapped` is a read accessor, so it copies -- a
      // retain per reference field and a release when the optional dies, once per key. The payload
      // is at offset zero in a single-payload enum; the slot is re-marked nil after.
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

  // Same drain, using the sink's remembered unique tail to skip `swift_isUniquelyReferenced_native`
  // per key when appending into the same block within a parse call. For `StreamValue`, trivial
  // scalar cases preserve `allTrivial` on `storedValues`'s blocks so scalar-only objects skip
  // `swift_arrayDestroy` on deinit.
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
    // A shape with predicted keys left over: this key is not the next of them, so the dictionary
    // takes its own copy of the keys it has. The table is rebuilt with it, which is what makes the
    // caller's bucket stale.
    if _slowPath(Int(slot) != self.entries.count) {
      self.detachShape()
      vacantBucket = -1
    }
    // Start at capacity 4 on the first key so small objects skip the 1 -> 2 -> 4 reallocations and
    // entry copies; an empty object never allocates.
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
      // Positional promise: `vacantBucket` was found by the caller's own probe, so it is only
      // valid while the table has not changed since. It holds because the entry above is appended
      // before the load factor test and every arm that can rebuild the table has already returned.
      assert(self.table[vacantBucket] < 0)
      self.table[vacantBucket] = slot
      return slot
    }
    self.claim(slot: slot, hash: hash)
    return slot
  }

  // Leaves a shared shape for a buffer of this dictionary's own, holding the keys it has. Only
  // `appendEntry` and `reserveCapacity` need it: every reader stops at `entryCount`.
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

  // Takes the first free probe for a key already known to be absent, which is what lets it stop at
  // the first empty rather than comparing anything.
  @inlinable
  mutating func claim(slot: Int32, hash: UInt64) {
    let mask = self.table.count - 1
    var probe = Int(hash & UInt64(mask))
    while self.table[probe] >= 0 { probe = (probe &+ 1) & mask }
    self.table[probe] = slot
  }

  // Rebuilt from the entries' stored hashes, so growth hashes nothing and never looks at a key.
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
  // Collided keys degrade to the scan the table replaces, since every step compares a `UInt64`
  // before bytes. `streamHashBytes` replaced FNV-1a, whose per byte multiply chain was the cost.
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

  // On an indexed miss, hands the empty bucket back so insertion does not walk the same probe chain
  // again. Forced inline, which is worth more than the code it costs: this is a *non-mutating*
  // method called from inside `_openValue`'s `inout self`, and `Self` is loadable but large.
  // Measured: out of line the caller stages the whole struct, `memcpy(sp, self, 2164)` per key.
  @inlinable
  @inline(__always)
  static func slot(
    entries: UnsafeBufferPointer<StreamDictionaryEntry>,
    table: UnsafeBufferPointer<Int32>,
    forKey key: UnsafeBufferPointer<UInt8>,
    hash: UInt64,
    vacantBucket: inout Int
  ) -> Int32? {
    // Tested on the counts, not the base addresses: an empty `ContiguousArray` still yields a
    // non-nil base (the empty singleton's first element address), so a `baseAddress == nil` test
    // sends an unindexed dictionary down the table path with `mask == -1`.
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

  // The instance spelling, for the callers that are not on the parse path.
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
  //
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
        // Resolve the address of the live slot in fully escapable terms first, then form the one
        // `~Escapable` view at a single exit. A view per branch is equivalent but leaves several
        // `Optional<Value.View>` stack slots for the optimizer to merge, which crashes
        // PredictableDeadAllocationElimination on Swift 6.3 (fixed in 6.4).
        // The pending entry is found by slot, byte-wise, like every other (see `subscript(key:)`).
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
      // The pending entry is found by slot, byte-wise, like every other (see `subscript(key:)`).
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
  /// Opens the entry for `key`, returning the address of its value slot, copy-initialised from
  /// `template` -- already the `.some` the slot must end up holding -- when the key is new. A
  /// repeated key resumes from the value stored under it rather than resetting, never materialises
  /// a `String`, and only the frame entry helpers call it.
  ///
  /// Three shapes are measured: do not fuse `drainPending()` into the open (-32%, and the same rule
  /// puts the projections below on mutually exclusive returns); do not fold the two overloads into
  /// one helper (loses every `Value` specialisation, GSoC -20%); keep the template `Value?`.
  @inlinable
  public mutating func _openValue(
    forKey key: Span<UInt8>,
    copyingSome template: UnsafePointer<Value?>
  ) -> UnsafeMutableRawPointer {
    self.drainPending()
    // `pendingSlot < 0` and `pendingValue == nil` are the same state; `drainPending()` has just
    // established it, and the copy-initialise below depends on it.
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

  /// The same open, initialising a new key's slot with `initial` -- again already the `.some` --
  /// rather than a copy of a template: for a value whose copy costs more than its construction
  /// (`StreamPartial._streamOpensByConstruction`). A separate method rather than a flag on
  /// the one above, for the reason given there.
  @inlinable
  public mutating func _openValue(
    forKey key: Span<UInt8>,
    constructingSome initial: @autoclosure () -> Value?
  ) -> UnsafeMutableRawPointer {
    self.drainPending()
    // `pendingSlot < 0` and `pendingValue == nil` are the same state; `drainPending()` has just
    // established it, and the initialise below depends on it.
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
    // Hash, probe and key-string construction are kept in separate read-only `Span` borrows so
    // none of them capture `inout self`: the ARM64 CRC32 hash and the hash-only probe loop both
    // inline directly into `_openValue` with zero ARC traffic on `entries`/`table`, and the
    // newly constructed key string is consumed directly into `appendEntry` without a retain/release
    // pair.
    let hash = key.withUnsafeBufferPointer { buffer in
      guard let base = buffer.baseAddress else { return streamHashBytes(base: emptyKeyAddress, count: 0) }
      return streamHashBytes(base: UnsafeRawPointer(base), count: buffer.count)
    }
    var vacantBucket = -1
    var existing: Int32? = nil
    let count = Int(self.entryCount)
    if count != 0 {
      // Borrow `entries`/`table` outside `key.withUnsafeBufferPointer` so the inner closure only
      // touches raw pointers and never retains `ContiguousArray` buffers.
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

  // The same open, for a dictionary whose keys are likely to repeat an earlier dictionary's: the
  // objects of a `StreamValue` tree, where an array's elements mostly share one key list. `shapes`
  // is the sink's cache of those lists (`StreamDictionaryShape`), two per first key.
  //
  // An empty dictionary whose first key opens a cached shape adopts it: `entries` and `table`
  // become that shape's buffers, by reference, and `entryCount` says how many of the keys have
  // arrived. Each later key is then compared with the one predicted at its position, and a match
  // costs that comparison -- no hash, no probe, no `String` and no append. A key that breaks the
  // prediction first tries the other shape under the same first key (`switchShape`), which is what
  // carries objects that come in two variants; failing that it takes the ordinary open below,
  // whose append copies the prefix out.
  //
  // Measured on the corpora this was built against: 98.8% of the LLM message's object keys arrive
  // as predicted, 98.7% of CITM's, 96.6% of Twitter's, 93.3% of GSoC's (the rest are its root
  // map's unique keys) and 73.3% of GitHub events'. See PROGRESSION.md.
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
      // Nothing here yet, so `entries` is empty and there is no key this one could repeat.
      let shape = key.withUnsafeBufferPointer { buffer -> UnsafeMutablePointer<StreamDictionaryShape>? in
        let hash =
          buffer.baseAddress.map { streamHashBytes(base: UnsafeRawPointer($0), count: buffer.count) }
          ?? streamHashBytes(base: emptyKeyAddress, count: 0)
        let set = StreamDictionaryShape.set(shapes, forFirstKeyHash: hash)
        var way = 0
        while way < StreamDictionaryShape.ways {
          let matches = (set + way).pointee.entries.withUnsafeBufferPointer { entries in
            // Tested on the count: an empty `ContiguousArray` still yields a base address.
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

  // The adopted shape predicted a different key at `index`. Another shape cached under the same
  // first key continues from here if it holds this key at `index` and the same keys before it;
  // the dictionary then moves to that one, with nothing copied. True when it did. Out of line:
  // once per object at most, where the prediction above runs per key.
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

  // Offers a closed dictionary's key list to the ones after it, most recent first. A dictionary
  // that adopted a shape still holds that shape's buffer, so it only moves it to the front; a key
  // list is cached when the dictionary owns it whole, which a prefix of an adopted shape does not.
  //
  // `mutating` only to be passed by address: a non-mutating method on a struct this size is handed
  // a copy, which is a retain of every buffer it holds.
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

  /// The same, for a value passed in by value: the scalar kinds the sink opens directly.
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

// Inlinable so iterating specialises in the client: out of line, every step of a `for (key, value)`
// over a `StreamDictionary<V>` fetched its generic metadata (see `StreamArray`'s Collection).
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
  // Order sensitive, because the whole point of this type is that it has one. Keys compare
  // byte-wise, as the table stores them: under `String ==`, `["é": 1] == ["e\u{301}": 1]` held
  // while a lookup of `"é"` found a value in only one of them.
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

// Checked rather than `@unchecked`: every stored property is a value type that is itself `Sendable`
// when `Value` is, which is what dropping `Dictionary` for the flat index preserved.
extension StreamDictionary: Sendable where Value: Sendable {}

#if !hasFeature(Embedded)
  // Reflection, which is outside the embedded subset. Keys and values print as `Dictionary`
  // prints them, debug form, and the empty dictionary is `[:]`.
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

// One dictionary's key list, kept for the dictionaries that follow it: the entries and the slot
// table built over them, both shared by reference with every dictionary that adopts them and so
// never written again (a write copies, as for any shared array). The sink holds `cacheCount` of
// them: `setCount` sets indexed by the first key's hash, each holding the two lists most recently
// used under that first key, the more recent first. Two because objects under one first key often
// come in two variants -- a content block that is text or a tool call, a record with or without
// its optional members -- and one shape then mispredicts every time the variant changes.
// Simulated over the corpora, predicted keys with one / two / four per set: Twitter 90.1 / 96.6 /
// 98.9%, GitHub events 56.5 / 73.3 / 77.6%, the LLM message 79.3 / 98.8 / 98.8%.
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

  // Past this a key list is not kept: the cache outlives the dictionaries it was read from, and a
  // large object with a repeated shape is rare where a large map with unique keys is not.
  @usableFromInline static var maximumCount: Int { 128 }

  @inlinable
  @inline(__always)
  static func set(
    _ shapes: UnsafeMutablePointer<StreamDictionaryShape>, forFirstKeyHash hash: UInt64
  ) -> UnsafeMutablePointer<StreamDictionaryShape> {
    shapes + Int(hash & UInt64(Self.setCount &- 1)) &* Self.ways
  }
}

// Whether two stored keys are the same bytes. Identical representations settle nearly all of
// them -- a key copied from one shape to another is the same small string or the same storage
// object -- and say nothing about `String`'s layout beyond that equal bits are an equal value. Not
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

// Compares a stored entry's key against a key span, reached through the entry's address so that
// nothing copies the `ContiguousArray` the entry lives in. Outlined so the hash-only probe loops
// stay tiny and inline directly into `_openValue`; it only runs on a 64-bit hash match (repeated
// keys or collisions).
@usableFromInline
@inline(never)
func _streamEntryKeyMatches(
  _ entry: UnsafePointer<StreamDictionaryEntry>,
  _ key: UnsafeBufferPointer<UInt8>
) -> Bool {
  _streamPredictedKeyMatches(entry, key)
}

// The same comparison, inlined: for the one call per key that checks a shape's predicted key,
// where the answer is nearly always yes and the call would be most of the cost.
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

// A stored key with no contiguous UTF-8 -- a bridged or otherwise foreign `String`. Out of line
// and at file scope so `slot(forKey:hash:vacantBucket:)`, which is force-inlined into
// `_openValue`, does not carry `Sequence.elementsEqual`'s generic body into every caller.
@inline(never)
@usableFromInline
func _streamForeignKeyMatches(_ stored: String, _ key: UnsafeBufferPointer<UInt8>) -> Bool {
  stored.utf8.elementsEqual(key)
}

// Constructs a dictionary key `String` from borrowed UTF-8 bytes. On arm64 (non-Embedded), short
// pure-ASCII keys (<= 15 bytes — 96.5% of CITM, 93.3% of GSoC, 69.5% of Twitter) are verified
// ASCII via overlapping word loads and copied straight into `String(unsafeUninitializedCapacity:)`,
// bypassing `String(decoding:as:)`'s UTF-8 repair path.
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

// Underscored shims so the benchmark package, which is a separate package and cannot see
// `package` or `@usableFromInline` symbols, can time the pieces of `_openValue` against the whole.
// Remove with the measurement they support.
extension StreamDictionary {
  @_spi(Benchmarking)
  public var _benchmarkStoredHashes: [UInt64] {
    self.entries.prefix(Int(self.entryCount)).map(\.hash)
  }

}
