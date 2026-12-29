/// Stream lifecycle and completion errors.
public struct StreamParsingError: Error, Hashable {
  private enum Kind: Hashable {
    case multipleSubscribers
    case parserFinished
    case parserFailed
    case incompleteValue
  }

  /// Thrown when more than one iterator consumes an async partials sequence.
  public static let multipleSubscribers = StreamParsingError(.multipleSubscribers)

  // Internal-only: public finishes consume or reset the stream, so only internal iterators can hold
  // a finished one.
  @usableFromInline static let parserFinished = StreamParsingError(.parserFinished)

  /// Thrown on subsequent calls after a parser failure, until ``PartialsStream/reset(to:)``.
  public static let parserFailed = StreamParsingError(.parserFailed)

  /// Thrown by ``PartialsStream/finish()`` when ``StreamParseable/init(streamPartial:)`` returns
  /// `nil`. Use ``PartialsStream/finishPartial()`` with ``StreamParseable/init(orInitial:)`` to
  /// default missing members instead.
  public static let incompleteValue = StreamParsingError(.incompleteValue)

  private let kind: Kind

  private init(_ kind: Kind) {
    self.kind = kind
  }
}
