#if SwiftCollections
  import OrderedCollections
  import HashTreeCollections
  import DequeModule
  import BitCollections

  // MARK: - Conversion protocols

  // Conversion targets only (not `StreamParseable`), so using them as parsed members fails to
  // compile.

  extension Deque: StreamInitializable {
    public static func streamInitialValue() -> Self { [] }
  }

  extension BitArray: StreamInitializable {
    public static func streamInitialValue() -> Self { [] }
  }

  extension OrderedDictionary: StreamInitializable {
    public static func streamInitialValue() -> Self { [:] }
  }

  extension TreeDictionary: StreamInitializable {
    public static func streamInitialValue() -> Self { [:] }
  }

  // MARK: - Bridging

  // StreamDictionary keeps insertion order, so this conversion is lossless in both directions.
  extension OrderedDictionary where Key == String {
    public init(_ streamDictionary: StreamDictionary<Value>) {
      self.init(minimumCapacity: streamDictionary.count)
      for element in streamDictionary { self[element.key] = element.value }
    }
  }

  extension StreamDictionary {
    public init(_ orderedDictionary: OrderedDictionary<String, Value>) {
      self.init()
      for (key, value) in orderedDictionary { self.updateValue(value, forKey: key) }
    }
  }

  extension TreeDictionary where Key == String {
    public init(_ streamDictionary: StreamDictionary<Value>) {
      self.init()
      for element in streamDictionary { self[element.key] = element.value }
    }
  }
#endif
