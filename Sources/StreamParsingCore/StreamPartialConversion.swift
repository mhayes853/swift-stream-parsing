// MARK: - Generated conversion helpers

// `typeOf` binds `T` from the property so mismatched partial spellings fail to compile (a closure,
// not `KeyPath`, for Embedded).
extension StreamParseable {
  @inlinable @inline(__always)
  public static func _streamValue<T: StreamParseable>(
    _ typeOf: (Self) -> T,
    _ partial: T.Partial?
  ) -> T? {
    guard let partial else { return nil }
    return T(streamPartial: partial)
  }

  // Falls back via `T.Partial.streamInitialValue()` so every `StreamParseable` member has a default.
  @inlinable @inline(__always)
  public static func _streamValueOrInitial<T: StreamParseable>(
    _ typeOf: (Self) -> T,
    _ partial: T.Partial?
  ) -> T {
    T(orInitial: partial ?? T.Partial.streamInitialValue())
  }

  // For `partialStrings: .string` members stored as the model type.
  @inlinable @inline(__always)
  public static func _streamStoredValue<T>(_ typeOf: (Self) -> T, _ stored: T?) -> T? {
    stored
  }

  @inlinable @inline(__always)
  public static func _streamStoredValue<T>(
    _ typeOf: (Self) -> T,
    _ stored: T?,
    orInitial initial: @autoclosure () -> T
  ) -> T {
    stored ?? initial()
  }
}
