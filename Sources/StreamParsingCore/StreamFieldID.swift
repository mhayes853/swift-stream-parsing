/// The identity of a declared field within one stream schema.
///
/// All aliases for a field have the same identity. Obtain identifiers from generated
/// references or recognition callbacks. They are not array positions, table indices,
/// or persistent identifiers, and must only be compared within the same schema.
public struct StreamFieldID: Hashable, Sendable {
  fileprivate let value: Int32
}

// Generator/runtime SPI; callers use generated `StreamFieldID` references.
public func _streamFieldID(_ schemaLocalIndex: Int32) -> StreamFieldID {
  precondition(schemaLocalIndex >= 0)
  return StreamFieldID(value: schemaLocalIndex)
}
