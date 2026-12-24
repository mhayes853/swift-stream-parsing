struct Person {
  var name: String
  var age: Int

  var streamPartialValue: Partial {
    Partial(
      name: self.name.streamPartialValue,
      age: self.age.streamPartialValue
    )
  }
}

extension Person: StreamParsingCore.StreamParseable {
  struct Partial: StreamParsingCore.StreamParseable,
    StreamParsingCore.StreamParseableObject, Sendable {
    typealias Partial = Self

    var name: String.Partial?
    var age: Int.Partial?

    init(
      name: String.Partial? = nil,
      age: Int.Partial? = nil
    ) {
      self.name = name
      self.age = age
    }

    private static let _streamInitialValueTemplate: Self = Self()

    static func streamInitialValue() -> Self {
      Self._streamInitialValueTemplate
    }

    #if !hasFeature(Embedded)
    static var streamObservationFields: [PartialKeyPath<Self>] {
      [\.name, \.age]
    }
    #endif

    struct View: ~Copyable, ~Escapable {
      let _streamStorage: UnsafeMutablePointer<Partial>

      @_lifetime(borrow storage)
      init(_ storage: UnsafeMutableRawPointer) {
        self._streamStorage = storage.assumingMemoryBound(to: Partial.self)
      }

      var name: String.Partial.View? {
        @_lifetime(borrow self)
        get {
          guard let address = StreamParsingCore._streamMemberAddress(&self._streamStorage.pointee.name) else {
            return nil
          }
          return _overrideLifetime(String.Partial.streamView(address), borrowing: self)
        }
      }

      var age: Int.Partial.View? {
        @_lifetime(borrow self)
        get {
          guard let address = StreamParsingCore._streamMemberAddress(&self._streamStorage.pointee.age) else {
            return nil
          }
          return _overrideLifetime(Int.Partial.streamView(address), borrowing: self)
        }
      }
    }

    @_lifetime(borrow storage)
    static func streamView(_ storage: UnsafeMutableRawPointer) -> View {
      View(storage)
    }

    private enum StreamField {
      static let name: Int32 = 0
      static let age: Int32 = 1
    }

    static func streamMatchField(_ key: Span<UInt8>) -> Int32 {
      switch key._streamPaddedLeadingWord() {
      case 0x0000_0000_656D_616E where key.count == 4:
        return Self.StreamField.name
      case 0x0000_0000_0065_6761 where key.count == 3:
        return Self.StreamField.age
      default:
        return -1
      }
    }

    static func streamApplyString(
      _ storage: UnsafeMutableRawPointer, _ field: Int32,
      _ bytes: Span<UInt8>, _ info: StreamParsingCore.StringInfo
    ) -> StreamParsingCore.StreamApplyResult {
      let p = storage.assumingMemoryBound(to: Self.self)
      switch field {
      case Self.StreamField.name:
        return _streamApply(&p.pointee.name, utf8: bytes, info: info)
      case Self.StreamField.age:
        return _streamApply(&p.pointee.age, utf8: bytes, info: info)
      default:
        return .unsupported
      }
    }

    static func streamApplyNumber(
      _ storage: UnsafeMutableRawPointer, _ field: Int32,
      _ bytes: Span<UInt8>, _ info: StreamParsingCore.NumberInfo
    ) -> StreamParsingCore.StreamApplyResult {
      let p = storage.assumingMemoryBound(to: Self.self)
      switch field {
      case Self.StreamField.name:
        return _streamApply(&p.pointee.name, bytes: bytes, info: info)
      case Self.StreamField.age:
        return _streamApply(&p.pointee.age, bytes: bytes, info: info)
      default:
        return .unsupported
      }
    }

    static func streamApplyBoolean(
      _ storage: UnsafeMutableRawPointer, _ field: Int32, _ value: Bool
    ) -> StreamParsingCore.StreamApplyResult {
      let p = storage.assumingMemoryBound(to: Self.self)
      switch field {
      case Self.StreamField.name:
        return _streamApply(&p.pointee.name, boolean: value)
      case Self.StreamField.age:
        return _streamApply(&p.pointee.age, boolean: value)
      default:
        return .unsupported
      }
    }

    static func streamApplyNull(
      _ storage: UnsafeMutableRawPointer, _ field: Int32
    ) -> StreamParsingCore.StreamApplyResult {
      let p = storage.assumingMemoryBound(to: Self.self)
      switch field {
      case Self.StreamField.name:
        return StreamParsing._streamApplyNull(&p.pointee.name)
      case Self.StreamField.age:
        return StreamParsing._streamApplyNull(&p.pointee.age)
      default:
        return .unsupported
      }
    }

    private static let streamSchemaEntry = StreamParsingCore.StreamSchemaCache.shared.entry(for: Self.self) {
      let streamObjectMemberSchema_name = _streamObjectMemberSchema(for: (String.Partial).self)
      let streamObjectMemberSchema_age = _streamObjectMemberSchema(for: (Int.Partial).self)
      let streamFields = StreamParsingCore._streamFields(of: Self.self, prototype: Self()) { p in
        [
          StreamParsingCore.StreamField(
            key: "name", index: Self.StreamField.name,
            route: _streamFieldRoute(&p.pointee.name, schema: streamObjectMemberSchema_name),
            offset: StreamParsingCore._streamFieldOffset(&p.pointee.name, in: p)
          ),
          StreamParsingCore.StreamField(
            key: "age", index: Self.StreamField.age,
            route: _streamFieldRoute(&p.pointee.age, schema: streamObjectMemberSchema_age),
            offset: StreamParsingCore._streamFieldOffset(&p.pointee.age, in: p)
          ),
        ]
      }
      return StreamParsingCore.StreamSchema(
        shape: .object,
        matchField: Self.streamMatchField,
        applyString: Self.streamApplyString,
        applyNumber: Self.streamApplyNumber,
        applyBoolean: Self.streamApplyBoolean,
        applyNull: Self.streamApplyNull,
        fields: streamFields
      )
    }

    static var streamSchema: StreamParsingCore.StreamSchema {
      Self.streamSchemaEntry.schema
    }

  }

  init?(streamPartial partial: Partial) {
    guard
      let streamValue_name = Self._streamValue({ $0.name
      }, partial.name),
      let streamValue_age = Self._streamValue({ $0.age
      }, partial.age)
    else {
      return nil
    }
    self.name = streamValue_name
    self.age = streamValue_age
  }

  init(orInitial partial: Partial) {
    self.name = Self._streamValueOrInitial({
        $0.name
      }, partial.name)
    self.age = Self._streamValueOrInitial({
        $0.age
      }, partial.age)
  }
}
