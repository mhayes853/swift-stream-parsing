// Concrete types cache an `Entry` in `static let` to skip key hashing (85 ns/stream on flat
// struct). One global lock guards all cache tables and entries so entries need no back-reference.

#if hasFeature(Embedded)
  import Synchronization
#endif

/// Thread-safe cache of ``StreamSchema`` instances keyed by type and ``StreamSchema/Usage``.
///
/// ```swift
/// extension Pair: StreamPartial where A: StreamPartial, B: StreamPartial {
///   static var streamSchema: StreamSchema {
///     StreamSchemaCache.shared.schema(for: Self.self) {
///       StreamSchema(shape: .object, ...)
///     }
///   }
/// }
///
/// extension Point: StreamPartial {
///   private static let schemaEntry = StreamSchemaCache.shared.entry(for: Point.self) {
///     StreamSchema(shape: .object, ...)
///   }
///   static var streamSchema: StreamSchema { Self.schemaEntry.schema }
/// }
/// ```
///
/// Always pass `Self.self`: caching under another type applies its closures to the wrong layout.
/// Eviction never affects in-flight parses; use ``removeAll()`` to release parent-held graphs.
/// On Embedded Swift, type lookups rebuild each call, ``Entry`` caches once, and removal is a no-op.
public final class StreamSchemaCache: @unchecked Sendable {
  /// Process-wide cache used by `@StreamParseable` and built-in conformances.
  public static let shared = StreamSchemaCache()

  #if !hasFeature(Embedded)
    @usableFromInline
    struct Key: Hashable, Sendable {
      let type: ObjectIdentifier
      let usage: StreamSchema.Usage

      @usableFromInline
      init(type: ObjectIdentifier, usage: StreamSchema.Usage) {
        self.type = type
        self.usage = usage
      }
    }

    // Guarded by `lock` (`@exclusivity(unchecked)` saves ~40 ns/read on `StreamArray<Int>`).
    // Handed-out entries are emptied rather than removed so `static let` holders stay visible to
    // `removeAll()`.
    @exclusivity(unchecked) private var entries: [Key: Entry] = [:]
    // Held so a read does not call `swift_once` to reach the global.
    private let lock = _streamSchemaCacheLock
  #endif

  public init() {}

  /// Returns the cached schema for `type` and `usage`, building and storing it on a miss.
  ///
  /// `build` runs outside the lock and may run concurrently or repeatedly (always on Embedded
  /// Swift); it must be side-effect-free and must not re-enter the schema it is building.
  @inlinable
  public func schema<T: StreamPartial>(
    for type: T.Type,
    usage: StreamSchema.Usage = .root,
    build: () -> StreamSchema
  ) -> StreamSchema {
    #if hasFeature(Embedded)
      build()
    #else
      self.schema(for: Key(type: ObjectIdentifier(type), usage: usage), build: build)
    #endif
  }

  /// Returns a cache ``Entry`` for `type` and `usage` suitable for storing in a `static let`.
  ///
  /// Retains the first `build` closure registered for the key (same contract as
  /// ``schema(for:usage:build:)``) and stays visible to ``count``, ``contains(_:usage:)``, and removal.
  public func entry<T: StreamPartial>(
    for type: T.Type,
    usage: StreamSchema.Usage = .root,
    build: @escaping @Sendable () -> StreamSchema
  ) -> Entry {
    #if hasFeature(Embedded)
      Entry(build: build)
    #else
      let key = Key(type: ObjectIdentifier(type), usage: usage)
      return self.lock.withLock { _ in
        if let existing = self.entries[key], existing.build != nil { return existing }
        let entry = Entry(build: build)
        entry.cached = self.entries[key]?.cached
        self.entries[key] = entry
        return entry
      }
    #endif
  }

  /// Whether a schema is cached for `type` in `usage`.
  public func contains<T: StreamPartial>(
    _ type: T.Type,
    usage: StreamSchema.Usage = .root
  ) -> Bool {
    #if hasFeature(Embedded)
      false
    #else
      let key = Key(type: ObjectIdentifier(type), usage: usage)
      return self.lock.withLock { _ in self.entries[key]?.cached != nil }
    #endif
  }

  /// Removes and returns the cached schema for `type` in `usage`; in-flight streams keep theirs.
  @discardableResult
  public func removeSchema<T: StreamPartial>(
    for type: T.Type,
    usage: StreamSchema.Usage = .root
  ) -> StreamSchema? {
    #if hasFeature(Embedded)
      nil
    #else
      let key = Key(type: ObjectIdentifier(type), usage: usage)
      return self.lock.withLock { _ in
        guard let entry = self.entries[key] else { return nil }
        defer { entry.cached = nil }
        return entry.cached
      }
    #endif
  }

  /// Removes all cached schemas; in-flight streams keep theirs.
  public func removeAll() {
    #if !hasFeature(Embedded)
      // Released after the lock is dropped: a schema's deinit runs its children's and templates'.
      _ = self.lock.withLock { _ in
        var removed: [StreamSchema] = []
        for entry in self.entries.values {
          if let schema = entry.cached { removed.append(schema) }
          entry.cached = nil
        }
        return removed
      }
    #endif
  }

  public var count: Int {
    #if hasFeature(Embedded)
      0
    #else
      self.lock.withLock { _ in
        self.entries.values.reduce(0) { $0 + ($1.cached == nil ? 0 : 1) }
      }
    #endif
  }

  #if !hasFeature(Embedded)
    // Caller holds the lock.
    private func entry(for key: Key) -> Entry {
      if let entry = self.entries[key] { return entry }
      let entry = Entry(build: nil)
      self.entries[key] = entry
      return entry
    }

    // A hit touches only the schema: handing the entry out too cost a retain and release, 50 ns a
    // read on `StreamArray<Int>`.
    @usableFromInline
    func schema(for key: Key, build: () -> StreamSchema) -> StreamSchema {
      if let cached = self.lock.withLock({ _ in self.entries[key]?.cached }) {
        return cached
      }
      let owned = self.lock.withLock { _ in self.entries[key]?.build }
      let built = owned?() ?? build()
      return self.lock.withLock { _ in self.entry(for: key).storeLocked(built) }
    }
  #endif
}

extension StreamSchemaCache {
  /// Handle to one cached `(type, usage)` slot in a ``StreamSchemaCache`` for `static let` storage.
  public final class Entry: @unchecked Sendable {
    // Nil only for an entry a read by type made, which is never handed out.
    let build: (@Sendable () -> StreamSchema)?

    #if hasFeature(Embedded)
      // Published once and never released: removal does nothing on Embedded.
      private let published = Atomic<UnsafeRawPointer?>(nil)
    #else
      // Guarded by `lock`, so unchecked for the reason `entries` is.
      @exclusivity(unchecked) var cached: StreamSchema?
      // See `StreamSchemaCache.lock`.
      private let lock = _streamSchemaCacheLock
    #endif

    init(build: (@Sendable () -> StreamSchema)?) {
      self.build = build
    }

    /// Returns the cached schema, rebuilding via the entry's closure on first read or after removal.
    public var schema: StreamSchema {
      #if hasFeature(Embedded)
        if let pointer = self.published.load(ordering: .acquiring) {
          return Unmanaged<StreamSchema>.fromOpaque(pointer).takeUnretainedValue()
        }
      #else
        if let cached = self.lock.withLock({ _ in self.cached }) { return cached }
      #endif
      return self.store(self.build.unsafelyUnwrapped())
    }

    // The first schema stored wins; a racing build's is dropped.
    func store(_ built: StreamSchema) -> StreamSchema {
      #if hasFeature(Embedded)
        let retained = UnsafeRawPointer(Unmanaged.passRetained(built).toOpaque())
        let (exchanged, original) = self.published.compareExchange(
          expected: nil, desired: retained, ordering: .acquiringAndReleasing
        )
        if exchanged { return built }
        Unmanaged<StreamSchema>.fromOpaque(retained).release()
        return Unmanaged<StreamSchema>.fromOpaque(original.unsafelyUnwrapped).takeUnretainedValue()
      #else
        self.lock.withLock { _ in self.storeLocked(built) }
      #endif
    }

    #if !hasFeature(Embedded)
      // Caller holds the lock.
      func storeLocked(_ built: StreamSchema) -> StreamSchema {
        if let existing = self.cached { return existing }
        self.cached = built
        return built
      }
    #endif
  }
}

#if !hasFeature(Embedded)
  // Held only to read or swap references; schema builds run outside it.
  let _streamSchemaCacheLock = _StreamLock(())
#endif
