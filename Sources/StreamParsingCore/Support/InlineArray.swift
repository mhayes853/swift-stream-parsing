// Fixed-size inline storage: the sink frame tracks element count and checks exact arity at `]`.
// Gated to OS 26 matching the standard library.

@available(macOS 26.0, iOS 26.0, tvOS 26.0, watchOS 26.0, visionOS 26.0, *)
extension InlineArray: StreamInitializable where Element: StreamInitializable {
  public static func streamInitialValue() -> Self {
    // Per-element closure avoids shared CoW storage or reference identity.
    Self { _ in Element.streamInitialValue() }
  }
}

@available(macOS 26.0, iOS 26.0, tvOS 26.0, watchOS 26.0, visionOS 26.0, *)
extension InlineArray: StreamPartial, StreamContainerPartial
where Element: StreamPartial {
  // Uses `Element.streamSchema` (not `streamArrayElementSchema`): `InlineArray` does not open
  // slots, so optional elements must materialize on write.
  public static var streamSchema: StreamSchema {
    StreamSchemaCache.shared.schema(for: Self.self) {
      _streamInlineArraySchema(Self.self, element: Element.streamSchema)
    }
  }
}

@available(macOS 26.0, iOS 26.0, tvOS 26.0, watchOS 26.0, visionOS 26.0, *)
extension InlineArray: StreamParseable where Element: StreamParseable {
  public typealias Partial = InlineArray<count, Element.Partial>

  @inlinable
  public var streamPartialValue: Partial {
    InlineArray<count, Element.Partial> { index in
      self[index].streamPartialValue
    }
  }

  // `InlineArray.init` cannot fail, so validate every element before building.
  @inlinable
  public init?(streamPartial: Partial) {
    for index in 0..<count where Element(streamPartial: streamPartial[index]) == nil {
      return nil
    }
    self.init { index in
      Element(streamPartial: streamPartial[index]).unsafelyUnwrapped
    }
  }

  @inlinable
  @_disfavoredOverload
  public init(orInitial partial: Partial) {
    self.init { index in
      Element(orInitial: partial[index])
    }
  }
}

@available(macOS 26.0, iOS 26.0, tvOS 26.0, watchOS 26.0, visionOS 26.0, *)
@inlinable
public func _streamInlineArraySchema<let count: Int, Element: StreamPartial>(
  _ type: InlineArray<count, Element>.Type,
  element: StreamSchema
) -> StreamSchema {
  precondition(count <= Int(Int32.max), "InlineArray count exceeds the stream frame cursor")
  precondition(
    MemoryLayout<Element>.stride <= Int(Int32.max)
      && MemoryLayout<InlineArray<count, Element>>.size == count * MemoryLayout<Element>.stride,
    "InlineArray storage does not match the stride the parser addresses elements through"
  )
  let stride = MemoryLayout<Element>.stride
  // Optional elements start `nil`, so `elementStride == 0` routes them through `appendElement` to
  // run `prepareRoot` before fast table or SIMD writes.
  let optionalElement = Element.self is any _StreamOptionalMarker.Type
  let appendElement: @Sendable (UnsafeMutableRawPointer, Int32) -> UnsafeMutableRawPointer?
  if optionalElement {
    appendElement = { storage, index in
      let slot = storage + Int(index) &* stride
      element.prepareRoot(slot)
      return slot
    }
  } else {
    appendElement = { _, _ in nil }
  }
  return StreamSchema(
    shape: .array,
    appendElement: appendElement,
    elementSchema: element,
    elementStride: optionalElement ? 0 : Int32(stride),
    leafRoute: .inlineArray,
    fixedElementCount: Int32(count)
  )
}
