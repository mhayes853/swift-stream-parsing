#if Tagged
  import Tagged

  // MARK: - Conversion protocols

  extension Tagged: StreamInitializable where RawValue: StreamInitializable {
    public static func streamInitialValue() -> Self {
      Tagged(rawValue: RawValue.streamInitialValue())
    }
  }

  // Single stored property, so `RawValue`'s schema applies at the `Tagged` address.
  extension Tagged: StreamPartial where RawValue: StreamPartial {
    public static var streamSchema: StreamSchema {
      _streamWrapperSchema(Self.self, wrapping: RawValue.self)
    }
  }

  extension Tagged: StreamStringConvertible where RawValue: StreamStringConvertible {
    @discardableResult
    public mutating func streamAppend(utf8 bytes: Span<UInt8>, info: StringInfo) -> StreamApplyResult {
      self.rawValue.streamAppend(utf8: bytes, info: info)
    }
  }

  extension Tagged: StreamNumberConvertible where RawValue: StreamNumberConvertible {
    public init?(streamParsing bytes: Span<UInt8>, info: NumberInfo) {
      guard let rawValue = RawValue(streamParsing: bytes, info: info) else { return nil }
      self.init(rawValue: rawValue)
    }
  }

  extension Tagged: StreamBooleanConvertible where RawValue: StreamBooleanConvertible {
    public init(streamParsingBoolean value: Bool) {
      self.init(rawValue: RawValue(streamParsingBoolean: value))
    }
  }

  extension Tagged: StreamNullable where RawValue: StreamNullable {
    public static func streamNullValue() -> Self {
      Tagged(rawValue: RawValue.streamNullValue())
    }
  }

  // Explicit: conditional conformance to `StreamParseableObject` does not imply its parent.
  extension Tagged: StreamContainerPartial where RawValue: StreamContainerPartial {}

  extension Tagged: StreamParseableObject where RawValue: StreamParseableObject {}

  // MARK: - StreamParseable

  extension Tagged: StreamParseable where RawValue: StreamParseable {
    public typealias Partial = Tagged<Tag, RawValue.Partial>

    @inlinable
    public var streamPartialValue: Tagged<Tag, RawValue.Partial> {
      Tagged<Tag, RawValue.Partial>(rawValue: self.rawValue.streamPartialValue)
    }

    @inlinable
    public init?(streamPartial: Tagged<Tag, RawValue.Partial>) {
      guard let rawValue = RawValue(streamPartial: streamPartial.rawValue) else { return nil }
      self.init(rawValue: rawValue)
    }

    @inlinable
    @_disfavoredOverload
    public init(orInitial partial: Tagged<Tag, RawValue.Partial>) {
      self.init(rawValue: RawValue(orInitial: partial.rawValue))
    }
  }

#endif
