struct Person {
  var name: String
  var age: Int

  // A finished value in its partial form.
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
    // A partial's partial is itself.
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

    // The value a parse starts from:
    // every member nil.
    private static let _streamInitialValueTemplate: Self = Self()

    static func streamInitialValue() -> Self {
      Self._streamInitialValueTemplate
    }

    // The stored members. Observing one
    // field is validated against this
    // list.
    #if !hasFeature(Embedded)
    static var streamObservationFields: [PartialKeyPath<Self>] {
      [\.name, \.age]
    }
    #endif

    // The partial, read where the parser
    // holds it. A view is a typed pointer
    // that can be neither copied nor
    // kept, so reading through it copies
    // nothing.
    struct View: ~Copyable, ~Escapable {
      let _streamStorage: UnsafeMutablePointer<Partial>

      @_lifetime(borrow storage)
      init(_ storage: UnsafeMutableRawPointer) {
        self._streamStorage = storage.assumingMemoryBound(to: Partial.self)
      }

      var name: String.Partial.View? {
        @_lifetime(borrow self)
        get {
          // nil until the member has been
          // written.
          guard
            let address = StreamParsingCore._streamMemberAddress(
              &self._streamStorage.pointee.name
            )
          else {
            return nil
          }
          // A raw pointer carries no
          // lifetime, so the member's
          // view is given this view's.
          return _overrideLifetime(
            String.Partial.streamView(address), borrowing: self
          )
        }
      }

      var age: Int.Partial.View? {
        @_lifetime(borrow self)
        get {
          guard
            let address = StreamParsingCore._streamMemberAddress(
              &self._streamStorage.pointee.age
            )
          else {
            return nil
          }
          return _overrideLifetime(
            Int.Partial.streamView(address), borrowing: self
          )
        }
      }
    }

    @_lifetime(borrow storage)
    static func streamView(_ storage: UnsafeMutableRawPointer) -> View {
      View(storage)
    }

    // One index per member.
    private enum StreamField {
      static let name: Int32 = 0
      static let age: Int32 = 1
    }

    // A key's bytes to its member's
    // index, or -1. The first eight
    // bytes, zero padded, are compared as
    // one integer: 0x656D_616E is "name"
    // with its first byte lowest. A key
    // can contain a zero byte, so the
    // count is compared too.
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

    // The next four write a value into
    // the member with index `field`, one
    // function per kind of value. Every
    // member is in every switch:
    // `_streamApply` is overloaded on
    // what a type can take, and a member
    // of any other type gets
    // `.unsupported`.

    // String content arrives in runs.
    // Each call appends one.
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

    // The schema: the functions above and
    // a table of the fields. Built on
    // first use and cached by type.
    private static let streamSchemaEntry =
      StreamParsingCore.StreamSchemaCache.shared.entry(for: Self.self) {
        // The schema of a member that is
        // itself a container, or nil.
        let streamObjectMemberSchema_name =
          _streamObjectMemberSchema(for: (String.Partial).self)
        let streamObjectMemberSchema_age =
          _streamObjectMemberSchema(for: (Int.Partial).self)
        // One entry per member: its key,
        // its index, how a value is
        // written to it, and its byte
        // offset in the partial. The
        // offsets are measured on a
        // prototype instance.
        let streamFields = StreamParsingCore._streamFields(
          of: Self.self, prototype: Self()
        ) { p in
          [
            StreamParsingCore.StreamField(
              key: "name", index: Self.StreamField.name,
              route: _streamFieldRoute(
                &p.pointee.name, schema: streamObjectMemberSchema_name
              ),
              offset: StreamParsingCore._streamFieldOffset(
                &p.pointee.name, in: p
              )
            ),
            StreamParsingCore.StreamField(
              key: "age", index: Self.StreamField.age,
              route: _streamFieldRoute(
                &p.pointee.age, schema: streamObjectMemberSchema_age
              ),
              offset: StreamParsingCore._streamFieldOffset(
                &p.pointee.age, in: p
              )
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

  // Strict: nil unless every member is
  // present. The closure is never called.
  // It gives the compiler the member's
  // type.
  init?(streamPartial partial: Partial) {
    guard
      let streamValue_name = Self._streamValue({ $0.name }, partial.name),
      let streamValue_age = Self._streamValue({ $0.age }, partial.age)
    else {
      return nil
    }
    self.name = streamValue_name
    self.age = streamValue_age
  }

  // Total: a missing member takes its
  // type's initial value.
  init(orInitial partial: Partial) {
    self.name = Self._streamValueOrInitial({ $0.name }, partial.name)
    self.age = Self._streamValueOrInitial({ $0.age }, partial.age)
  }
}
