/// Schema-local identity for a declared field (shared across its key aliases; compare only within
/// the same schema).
public struct StreamFieldID: Hashable, Sendable {
  fileprivate let value: Int32
}

// Generator/runtime SPI; callers use generated `StreamFieldID` references.
public func _streamFieldID(_ schemaLocalIndex: Int32) -> StreamFieldID {
  precondition(schemaLocalIndex >= 0)
  return StreamFieldID(value: schemaLocalIndex)
}
