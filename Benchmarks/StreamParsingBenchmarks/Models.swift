// Snake_case fields are deliberate: a model's member names must byte-match the JSON keys in the
// real payloads, or the benchmark measures the discard path instead of the write path.
import StreamParsing

// MARK: - Flat

@StreamParseable
struct BenchmarkProfile: Equatable {
  var id: Int = 0
  var name: String = ""
  var email: String = ""
  var age: Int = 0
  var score: Double = 0
  var isActive: Bool = false
}

// MARK: - Arrays

@StreamParseable
struct BenchmarkUser: Equatable {
  var id: Int = 0
  var name: String = ""
  var email: String = ""
}

@StreamParseable
struct BenchmarkUserList: Equatable {
  var users: [BenchmarkUser] = []
  var total: Int = 0
}

// MARK: - Schema width

// Forty-eight members, past `StreamFieldTable.indexThreshold`, so keys are matched through the hash
// index rather than the scan.
@StreamParseable
struct BenchmarkWide: Equatable {
  var field0: Int = 0
  var field1: Int = 0
  var field2: Int = 0
  var field3: Int = 0
  var field4: Int = 0
  var field5: Int = 0
  var field6: Int = 0
  var field7: Int = 0
  var field8: Int = 0
  var field9: Int = 0
  var field10: Int = 0
  var field11: Int = 0
  var field12: Int = 0
  var field13: Int = 0
  var field14: Int = 0
  var field15: Int = 0
  var field16: Int = 0
  var field17: Int = 0
  var field18: Int = 0
  var field19: Int = 0
  var field20: Int = 0
  var field21: Int = 0
  var field22: Int = 0
  var field23: Int = 0
  var field24: Int = 0
  var field25: Int = 0
  var field26: Int = 0
  var field27: Int = 0
  var field28: Int = 0
  var field29: Int = 0
  var field30: Int = 0
  var field31: Int = 0
  var field32: Int = 0
  var field33: Int = 0
  var field34: Int = 0
  var field35: Int = 0
  var field36: Int = 0
  var field37: Int = 0
  var field38: Int = 0
  var field39: Int = 0
  var field40: Int = 0
  var field41: Int = 0
  var field42: Int = 0
  var field43: Int = 0
  var field44: Int = 0
  var field45: Int = 0
  var field46: Int = 0
  var field47: Int = 0
}

@StreamParseable
struct BenchmarkWideRows: Equatable {
  var rows: [BenchmarkWide] = []
}

// MARK: - Repeated container fields

// `enterField` runs once per container *occurrence*. Models that declare their containers on the
// root enter each one once per document, while real responses (twitter's `entities`) do it once per
// element. An array of a macro-generated type resolves its element schema differently from an array
// of a scalar, so both are here.

@StreamParseable
struct BenchmarkEntities: Equatable {
  var hashtags: [String] = []
  var mentions: [Int] = []
  var sizes: [String: Int] = [:]
}

@StreamParseable
struct BenchmarkEntry: Equatable {
  var id: Int = 0
  var entities: BenchmarkEntities = BenchmarkEntities()
}

@StreamParseable
struct BenchmarkEntryList: Equatable {
  var entries: [BenchmarkEntry] = []
}

// `BenchmarkEntryList` with every container field spelled through an alias the macro cannot see
// through, which routes container entry through `StreamContainerPartial` instead of the hoisted
// syntax path.
typealias BenchmarkAliasedTags = [String]
typealias BenchmarkAliasedMentions = [Int]
typealias BenchmarkAliasedSizes = [String: Int]

@StreamParseable
struct BenchmarkAliasedEntities: Equatable {
  var hashtags: BenchmarkAliasedTags = []
  var mentions: BenchmarkAliasedMentions = []
  var sizes: BenchmarkAliasedSizes = [:]
}

@StreamParseable
struct BenchmarkAliasedEntry: Equatable {
  var id: Int = 0
  var entities: BenchmarkAliasedEntities = BenchmarkAliasedEntities()
}

@StreamParseable
struct BenchmarkAliasedEntryList: Equatable {
  var entries: [BenchmarkAliasedEntry] = []
}

// MARK: - Numbers

@StreamParseable
struct BenchmarkIntegers: Equatable {
  var values: [UInt64] = []
}

@StreamParseable
struct BenchmarkFloats: Equatable {
  var values: [Double] = []
}

// MARK: - Dictionaries

@StreamParseable
struct BenchmarkCounts: Equatable {
  var counts: [String: Int] = [:]
}

// MARK: - Canada

@StreamParseable
struct BenchmarkCanada: Hashable, Sendable, Codable {
  var type: String = ""
  var features: [BenchmarkCanadaFeature] = []
}

@StreamParseable
struct BenchmarkCanadaFeature: Hashable, Sendable, Codable {
  var type: String = ""
  var properties: BenchmarkCanadaProperties = BenchmarkCanadaProperties()
  var geometry: BenchmarkCanadaGeometry = BenchmarkCanadaGeometry()
}

@StreamParseable
struct BenchmarkCanadaProperties: Hashable, Sendable, Codable {
  var name: String = ""
}

@StreamParseable
struct BenchmarkCanadaGeometry: Hashable, Sendable, Codable {
  var type: String = ""
  var coordinates: [[SIMD2<Double>]] = []
}

// The control for `BenchmarkCanada`: every coordinate pair is another independently allocated
// `StreamArray`, so changes to the generic nested-array path stay measurable.
@StreamParseable
struct BenchmarkCanadaDynamic: Hashable, Sendable {
  var type: String = ""
  var features: [BenchmarkCanadaDynamicFeature] = []
}

@StreamParseable
struct BenchmarkCanadaDynamicFeature: Hashable, Sendable {
  var type: String = ""
  var properties: BenchmarkCanadaProperties = BenchmarkCanadaProperties()
  var geometry: BenchmarkCanadaDynamicGeometry = BenchmarkCanadaDynamicGeometry()
}

@StreamParseable
struct BenchmarkCanadaDynamicGeometry: Hashable, Sendable {
  var type: String = ""
  var coordinates: [[[Double]]] = []
}

// Cardinality hints taken from canada.json. A separate model, so the unhinted one stays its
// control.
@StreamParseable
struct BenchmarkCanadaCapacityHint: Hashable, Sendable {
  var type: String = ""

  @StreamParseableMember(initialCapacity: 1)
  var features: [BenchmarkCanadaCapacityHintFeature] = []
}

@StreamParseable
struct BenchmarkCanadaCapacityHintFeature: Hashable, Sendable {
  var type: String = ""
  var properties: BenchmarkCanadaProperties = BenchmarkCanadaProperties()
  var geometry: BenchmarkCanadaCapacityHintGeometry = BenchmarkCanadaCapacityHintGeometry()
}

@StreamParseable
struct BenchmarkCanadaCapacityHintGeometry: Hashable, Sendable {
  var type: String = ""

  @StreamParseableMember(initialCapacity: 480)
  var coordinates: [[[Double]]] = []
}

// A control that keeps the two `partialMembers` modes comparable on a real dataset.
@StreamParseable(partialMembers: .initialValue)
struct BenchmarkCanadaStreamInitialValue: Hashable, Sendable {
  var type: String = ""
  var features: [BenchmarkCanadaStreamInitialValueFeature] = []
}

@StreamParseable(partialMembers: .initialValue)
struct BenchmarkCanadaStreamInitialValueFeature: Hashable, Sendable {
  var type: String = ""
  var properties: BenchmarkCanadaStreamInitialValueProperties =
    BenchmarkCanadaStreamInitialValueProperties()
  var geometry: BenchmarkCanadaStreamInitialValueGeometry =
    BenchmarkCanadaStreamInitialValueGeometry()
}

@StreamParseable(partialMembers: .initialValue)
struct BenchmarkCanadaStreamInitialValueProperties: Hashable, Sendable {
  var name: String = ""
}

@StreamParseable(partialMembers: .initialValue)
struct BenchmarkCanadaStreamInitialValueGeometry: Hashable, Sendable {
  var type: String = ""
  var coordinates: [[SIMD2<Double>]] = []
}

// MARK: - Mesh

// A three.js mesh export. Every numeric array is kept, because the point of the payload is its
// number mix: decimals and integers interleave down the document rather than sitting in separate
// regions. `colors` holds packed ARGB words above `Int32.max`, so it is `Int`.
//
// `influences` is `[SIMD2<Double>]` because its pairs are written `[1.0,0]`: an `Int` lane rejects
// the decimal on its `.fraction` flag.
//
// `morphTargets`, an empty object, is deliberately left out so that the skip path is exercised.
@StreamParseable
struct BenchmarkMesh: Hashable, Sendable, Codable {
  var batches: [BenchmarkMeshBatch] = []
  var positions: [Double] = []
  var tex0: [Double] = []
  var colors: [Int] = []
  var influences: [SIMD2<Double>] = []
  var normals: [Double] = []
  var indices: [Int] = []
}

// The nested representation of `influences`, kept as the control for the same reason as
// `BenchmarkCanadaDynamic`.
@StreamParseable
struct BenchmarkMeshDynamic: Hashable, Sendable {
  var batches: [BenchmarkMeshBatch] = []
  var positions: [Double] = []
  var tex0: [Double] = []
  var colors: [Int] = []
  var influences: [[Double]] = []
  var normals: [Double] = []
  var indices: [Int] = []
}

@StreamParseable
struct BenchmarkMeshBatch: Hashable, Sendable, Codable {
  var indexRange: [Int] = []
  var vertexRange: [Int] = []
  var usedBones: [Int] = []
}

// Exact cardinalities from mesh.json, whose long flat arrays are the corpus's clearest case for a
// capacity hint. `BenchmarkMesh` is the control.
@StreamParseable
struct BenchmarkMeshCapacityHint: Hashable, Sendable {
  @StreamParseableMember(initialCapacity: 1)
  var batches: [BenchmarkMeshCapacityHintBatch] = []

  @StreamParseableMember(initialCapacity: 10_800)
  var positions: [Double] = []

  @StreamParseableMember(initialCapacity: 7_200)
  var tex0: [Double] = []

  @StreamParseableMember(initialCapacity: 3_600)
  var colors: [Int] = []

  @StreamParseableMember(initialCapacity: 3_600)
  var influences: [[Double]] = []

  @StreamParseableMember(initialCapacity: 10_800)
  var normals: [Double] = []

  @StreamParseableMember(initialCapacity: 33_408)
  var indices: [Int] = []
}

@StreamParseable
struct BenchmarkMeshCapacityHintBatch: Hashable, Sendable {
  @StreamParseableMember(initialCapacity: 2)
  var indexRange: [Int] = []

  @StreamParseableMember(initialCapacity: 2)
  var vertexRange: [Int] = []

  @StreamParseableMember(initialCapacity: 1)
  var usedBones: [Int] = []
}

// MARK: - GSoC 2018

// The document is a dictionary keyed by numeric project identifiers. Keys beginning with `@` cannot
// be Swift member names and are left to the skip path.
@StreamParseable
struct BenchmarkGSoCProject: Hashable, Sendable, Codable {
  var name: String = ""
  var description: String = ""
  var sponsor: BenchmarkGSoCOrganization = BenchmarkGSoCOrganization()
  var author: BenchmarkGSoCOrganization = BenchmarkGSoCOrganization()
}

@StreamParseable
struct BenchmarkGSoCOrganization: Hashable, Sendable, Codable {
  var name: String = ""
  var disambiguatingDescription: String = ""
  var description: String = ""
  var url: String = ""
  var logo: String = ""
}

@StreamParseable
struct BenchmarkGSoCProjectStringCapacity: Hashable, Sendable {
  var name: String = ""

  @StreamParseableMember(initialCapacity: 1_200)
  var description: String = ""

  var sponsor: BenchmarkGSoCOrganizationStringCapacity = BenchmarkGSoCOrganizationStringCapacity()
  var author: BenchmarkGSoCOrganizationStringCapacity = BenchmarkGSoCOrganizationStringCapacity()
}

@StreamParseable
struct BenchmarkGSoCOrganizationStringCapacity: Hashable, Sendable {
  var name: String = ""
  var disambiguatingDescription: String = ""

  @StreamParseableMember(initialCapacity: 2_750)
  var description: String = ""

  var url: String = ""
  var logo: String = ""
}

// MARK: - GitHub events

// swiftlint:disable identifier_name
@StreamParseable
struct BenchmarkGitHubEvent: Hashable, Sendable, Codable {
  var type: String = ""
  var created_at: String = ""
  var actor: BenchmarkGitHubActor = BenchmarkGitHubActor()
  var repo: BenchmarkGitHubRepository = BenchmarkGitHubRepository()
  var payload: BenchmarkGitHubPayload = BenchmarkGitHubPayload()
  var id: String = ""
}

@StreamParseable
struct BenchmarkGitHubActor: Hashable, Sendable, Codable {
  var gravatar_id: String = ""
  var login: String = ""
  var avatar_url: String = ""
  var url: String = ""
  var id: Int = 0
}

@StreamParseable
struct BenchmarkGitHubRepository: Hashable, Sendable, Codable {
  var url: String = ""
  var id: Int = 0
  var name: String = ""
}

@StreamParseable
struct BenchmarkGitHubPayload: Hashable, Sendable, Codable {
  var commits: [BenchmarkGitHubCommit] = []
  var distinct_size: Int = 0
  var ref: String = ""
  var push_id: Int = 0
  var head: String = ""
  var before: String = ""
  var size: Int = 0
}

@StreamParseable
struct BenchmarkGitHubCommit: Hashable, Sendable, Codable {
  var url: String = ""
  var message: String = ""
  var distinct: Bool = false
  var sha: String = ""
  var author: BenchmarkGitHubCommitAuthor = BenchmarkGitHubCommitAuthor()
}

@StreamParseable
struct BenchmarkGitHubCommitAuthor: Hashable, Sendable, Codable {
  var email: String = ""
  var name: String = ""
}
// swiftlint:enable identifier_name

// MARK: - CITM catalog

// `events` alone is 184 dynamic keys, so this routes real data through
// `StreamDictionary._openValue`.
@StreamParseable
struct BenchmarkCITM: Equatable, Codable {
  var areaNames: [String: String] = [:]
  var seatCategoryNames: [String: String] = [:]
  var events: [String: BenchmarkCITMEvent] = [:]
  var performances: [BenchmarkCITMPerformance] = []
}

@StreamParseable
struct BenchmarkCITMEvent: Equatable, Codable {
  var id: Int = 0
  var name: String = ""
  var subTopicIds: [Int] = []
  var topicIds: [Int] = []
}

@StreamParseable
struct BenchmarkCITMPerformance: Equatable, Codable {
  var eventId: Int = 0
  var id: Int = 0
  var start: Int = 0
  var venueCode: String = ""
  var prices: [BenchmarkCITMPrice] = []
  var seatCategories: [BenchmarkCITMSeatCategory] = []
}

@StreamParseable
struct BenchmarkCITMPrice: Equatable, Codable {
  var amount: Int = 0
  var audienceSubCategoryId: Int = 0
  var seatCategoryId: Int = 0
}

@StreamParseable
struct BenchmarkCITMSeatCategory: Equatable, Codable {
  var seatCategoryId: Int = 0
  var areas: [BenchmarkCITMArea] = []
}

@StreamParseable
struct BenchmarkCITMArea: Equatable, Codable {
  var areaId: Int = 0
  var blockIds: [Int] = []
}

// MARK: - Twitter

@StreamParseable
struct BenchmarkTwitterMatched: Equatable, Codable {
  var statuses: [BenchmarkTweetMatched] = []
}

@StreamParseable
struct BenchmarkTweetMatched: Equatable, Codable {
  var id: Int = 0
  var text: String = ""
  var user: BenchmarkTwitterUserMatched = BenchmarkTwitterUserMatched()
}

// swiftlint:disable identifier_name
@StreamParseable
struct BenchmarkTwitterUserMatched: Equatable, Codable {
  var name: String = ""
  var screen_name: String = ""
  var followers_count: Int = 0
}

// Either form of key decoding strategy resolves to the same field tables as
// `BenchmarkTwitterMatched`, so all three must parse at parity.
@StreamParseable(keyDecodingStrategy: .convertFromSnakeCase)
struct BenchmarkTwitterSnakeStrategy: Equatable {
  var statuses: [BenchmarkTweetSnakeStrategy] = []
}

@StreamParseable(keyDecodingStrategy: .convertFromSnakeCase)
struct BenchmarkTweetSnakeStrategy: Equatable {
  var id: Int = 0
  var text: String = ""
  var user: BenchmarkTwitterUserSnakeStrategy = BenchmarkTwitterUserSnakeStrategy()
}

@StreamParseable(keyDecodingStrategy: .convertFromSnakeCase)
struct BenchmarkTwitterUserSnakeStrategy: Equatable {
  var name: String = ""
  var screenName: String = ""
  var followersCount: Int = 0
}

@StreamParseable(
  keyDecodingStrategy: .custom { StreamKeyDecodingStrategy.convertFromSnakeCase.key(for: $0) }
)
struct BenchmarkTwitterCustomStrategy: Equatable {
  var statuses: [BenchmarkTweetCustomStrategy] = []
}

@StreamParseable(
  keyDecodingStrategy: .custom { StreamKeyDecodingStrategy.convertFromSnakeCase.key(for: $0) }
)
struct BenchmarkTweetCustomStrategy: Equatable {
  var id: Int = 0
  var text: String = ""
  var user: BenchmarkTwitterUserCustomStrategy = BenchmarkTwitterUserCustomStrategy()
}

@StreamParseable(
  keyDecodingStrategy: .custom { StreamKeyDecodingStrategy.convertFromSnakeCase.key(for: $0) }
)
struct BenchmarkTwitterUserCustomStrategy: Equatable {
  var name: String = ""
  var screenName: String = ""
  var followersCount: Int = 0
}

// The control for the generic lowering: it must parse as fast as `BenchmarkTwitterMatched`, since
// each leaf still classifies to the kind the concrete overloads pick.
@StreamParseable
struct BenchmarkGenericTwitter<Tweet: StreamParseable & Equatable>: Equatable {
  var statuses: [Tweet]
}

@StreamParseable
struct BenchmarkGenericTweet<
  ID: StreamParseable & Equatable, Text: StreamParseable & Equatable,
  User: StreamParseable & Equatable
>: Equatable {
  var id: ID
  var text: Text
  var user: User
}

@StreamParseable
struct BenchmarkGenericTwitterUser<
  Text: StreamParseable & Equatable, Count: StreamParseable & Equatable
>: Equatable {
  var name: Text
  var screen_name: Text
  var followers_count: Count
}

typealias BenchmarkTwitterGeneric = BenchmarkGenericTwitter<
  BenchmarkGenericTweet<Int, String, BenchmarkGenericTwitterUser<String, Int>>
>

// A string the table has no layout for: a concrete member of it is `custom` (the parent's apply
// closures), a generic one `delegated` (its own schema). The pair below prices one against the
// other.
struct BenchmarkText: StreamStringConvertible, StreamParseable, StreamPartial, Equatable {
  typealias Partial = Self
  var storage = StreamString()
  static func streamInitialValue() -> Self { Self() }
  mutating func streamAppend(utf8 bytes: Span<UInt8>, info: StringInfo) -> StreamApplyResult {
    self.storage.streamAppend(utf8: bytes, info: info)
  }
}

@StreamParseable
struct BenchmarkTwitterCustomText: Equatable {
  var statuses: [BenchmarkTweetCustomText] = []
}

@StreamParseable
struct BenchmarkTweetCustomText: Equatable {
  var id: Int = 0
  var text: BenchmarkText = BenchmarkText()
  var user: BenchmarkTwitterUserCustomText = BenchmarkTwitterUserCustomText()
}

@StreamParseable
struct BenchmarkTwitterUserCustomText: Equatable {
  var name: BenchmarkText = BenchmarkText()
  var screen_name: BenchmarkText = BenchmarkText()
  var followers_count: Int = 0
}

typealias BenchmarkTwitterGenericCustomText = BenchmarkGenericTwitter<
  BenchmarkGenericTweet<Int, BenchmarkText, BenchmarkGenericTwitterUser<BenchmarkText, Int>>
>

// Every key the corpus contains, at every depth, so that this is the fair comparator for the
// typed/raw ratio: `BenchmarkTwitterMatched` reads 5 of a tweet's 76 nested keys. `place`,
// `coordinates`, `geo` and `contributors` are always `null` here, so their type is arbitrary.
@StreamParseable
struct BenchmarkTwitterFull: Equatable, Codable {
  var statuses: [BenchmarkTweetFull] = []
}

@StreamParseable
struct BenchmarkTweetFull: Equatable, Codable {
  var metadata: BenchmarkTwitterMetadata = BenchmarkTwitterMetadata()
  var created_at: String = ""
  var id: Int = 0
  var id_str: String = ""
  var text: String = ""
  var source: String = ""
  var truncated: Bool = false
  var in_reply_to_status_id: Int? = nil
  var in_reply_to_status_id_str: String? = nil
  var in_reply_to_user_id: Int? = nil
  var in_reply_to_user_id_str: String? = nil
  var in_reply_to_screen_name: String? = nil
  var user: BenchmarkTwitterUserFull = BenchmarkTwitterUserFull()
  var geo: String? = nil
  var coordinates: String? = nil
  var place: String? = nil
  var contributors: String? = nil
  var retweet_count: Int = 0
  var favorite_count: Int = 0
  var entities: BenchmarkTwitterEntities = BenchmarkTwitterEntities()
  var favorited: Bool = false
  var retweeted: Bool = false
  var possibly_sensitive: Bool? = nil
  var lang: String = ""
  var retweeted_status: BenchmarkRetweetedStatusFull? = nil
}

// The corpus never nests a second `retweeted_status`, so the member is left out.
@StreamParseable
struct BenchmarkRetweetedStatusFull: Equatable, Codable {
  var metadata: BenchmarkTwitterMetadata = BenchmarkTwitterMetadata()
  var created_at: String = ""
  var id: Int = 0
  var id_str: String = ""
  var text: String = ""
  var source: String = ""
  var truncated: Bool = false
  var in_reply_to_status_id: Int? = nil
  var in_reply_to_status_id_str: String? = nil
  var in_reply_to_user_id: Int? = nil
  var in_reply_to_user_id_str: String? = nil
  var in_reply_to_screen_name: String? = nil
  var user: BenchmarkTwitterUserFull = BenchmarkTwitterUserFull()
  var geo: String? = nil
  var coordinates: String? = nil
  var place: String? = nil
  var contributors: String? = nil
  var retweet_count: Int = 0
  var favorite_count: Int = 0
  var entities: BenchmarkTwitterEntities = BenchmarkTwitterEntities()
  var favorited: Bool = false
  var retweeted: Bool = false
  var possibly_sensitive: Bool? = nil
  var lang: String = ""
}

@StreamParseable
struct BenchmarkTwitterMetadata: Equatable, Codable {
  var result_type: String = ""
  var iso_language_code: String = ""
}

@StreamParseable
struct BenchmarkTwitterUserFull: Equatable, Codable {
  var id: Int = 0
  var id_str: String = ""
  var name: String = ""
  var screen_name: String = ""
  var location: String = ""
  var description: String = ""
  var url: String? = nil
  var entities: BenchmarkTwitterUserEntities = BenchmarkTwitterUserEntities()
  var protected: Bool = false
  var followers_count: Int = 0
  var friends_count: Int = 0
  var listed_count: Int = 0
  var created_at: String = ""
  var favourites_count: Int = 0
  var utc_offset: Int? = nil
  var time_zone: String? = nil
  var geo_enabled: Bool = false
  var verified: Bool = false
  var statuses_count: Int = 0
  var lang: String = ""
  var contributors_enabled: Bool = false
  var is_translator: Bool = false
  var is_translation_enabled: Bool = false
  var profile_background_color: String = ""
  var profile_background_image_url: String = ""
  var profile_background_image_url_https: String = ""
  var profile_background_tile: Bool = false
  var profile_image_url: String = ""
  var profile_image_url_https: String = ""
  var profile_banner_url: String? = nil
  var profile_link_color: String = ""
  var profile_sidebar_border_color: String = ""
  var profile_sidebar_fill_color: String = ""
  var profile_text_color: String = ""
  var profile_use_background_image: Bool = false
  var default_profile: Bool = false
  var default_profile_image: Bool = false
  var following: Bool = false
  var follow_request_sent: Bool = false
  var notifications: Bool = false
}

@StreamParseable
struct BenchmarkTwitterUserEntities: Equatable, Codable {
  var description: BenchmarkTwitterURLList = BenchmarkTwitterURLList()
  var url: BenchmarkTwitterURLList? = nil
}

@StreamParseable
struct BenchmarkTwitterURLList: Equatable, Codable {
  var urls: [BenchmarkTwitterURLEntity] = []
}

@StreamParseable
struct BenchmarkTwitterURLEntity: Equatable, Codable {
  var url: String = ""
  var expanded_url: String = ""
  var display_url: String = ""
  var indices: [Int] = []
}

@StreamParseable
struct BenchmarkTwitterEntities: Equatable, Codable {
  var hashtags: [BenchmarkTwitterHashtag] = []
  var symbols: [BenchmarkTwitterHashtag] = []
  var urls: [BenchmarkTwitterURLEntity] = []
  var user_mentions: [BenchmarkTwitterUserMention] = []
  var media: [BenchmarkTwitterMedia] = []
}

@StreamParseable
struct BenchmarkTwitterHashtag: Equatable, Codable {
  var text: String = ""
  var indices: [Int] = []
}

@StreamParseable
struct BenchmarkTwitterUserMention: Equatable, Codable {
  var screen_name: String = ""
  var name: String = ""
  var id: Int = 0
  var id_str: String = ""
  var indices: [Int] = []
}

@StreamParseable
struct BenchmarkTwitterMedia: Equatable, Codable {
  var id: Int = 0
  var id_str: String = ""
  var indices: [Int] = []
  var media_url: String = ""
  var media_url_https: String = ""
  var url: String = ""
  var display_url: String = ""
  var expanded_url: String = ""
  var type: String = ""
  var sizes: BenchmarkTwitterMediaSizes = BenchmarkTwitterMediaSizes()
  var source_status_id: Int? = nil
  var source_status_id_str: String? = nil
}

@StreamParseable
struct BenchmarkTwitterMediaSizes: Equatable, Codable {
  var thumb: BenchmarkTwitterMediaSize = BenchmarkTwitterMediaSize()
  var small: BenchmarkTwitterMediaSize = BenchmarkTwitterMediaSize()
  var medium: BenchmarkTwitterMediaSize = BenchmarkTwitterMediaSize()
  var large: BenchmarkTwitterMediaSize = BenchmarkTwitterMediaSize()
}

@StreamParseable
struct BenchmarkTwitterMediaSize: Equatable, Codable {
  var w: Int = 0
  var h: Int = 0
  var resize: String = ""
}

// `BenchmarkTwitterMatched`'s containers with every scalar key renamed so that none matches. The
// difference against the matched model is the cost of materializing values, with routing held
// constant.
@StreamParseable
struct BenchmarkTwitterStructure: Equatable {
  var statuses: [BenchmarkTweetStructure] = []
}

@StreamParseable
struct BenchmarkTweetStructure: Equatable {
  var absent_scalar: Int = 0
  var user: BenchmarkTwitterUserStructure = BenchmarkTwitterUserStructure()
}

@StreamParseable
struct BenchmarkTwitterUserStructure: Equatable {
  var absent_scalar: Int = 0
}

// MARK: - LLM message

@StreamParseable
struct BenchmarkLLMMessage: Equatable, Codable {
  var id: String = ""
  var role: String = ""
  var model: String = ""
  var content: [BenchmarkContentBlock] = []
  var stop_reason: String = ""
  var usage: BenchmarkUsage = BenchmarkUsage()
}

@StreamParseable
struct BenchmarkContentBlock: Equatable, Codable {
  var type: String = ""
  var text: String = ""
  var name: String = ""
}

@StreamParseable
struct BenchmarkLLMMessageStringCapacity: Equatable {
  var id: String = ""
  var role: String = ""
  var model: String = ""
  var content: [BenchmarkContentBlockStringCapacity] = []
  var stop_reason: String = ""
  var usage: BenchmarkUsage = BenchmarkUsage()
}

@StreamParseable
struct BenchmarkContentBlockStringCapacity: Equatable {
  var type: String = ""

  @StreamParseableMember(initialCapacity: 3_500)
  var text: String = ""

  var name: String = ""
}

@StreamParseable
struct BenchmarkUsage: Equatable, Codable {
  var input_tokens: Int = 0
  var output_tokens: Int = 0
}

// MARK: - Qwen 3 structured output

// One argument model accepts both fixtures; members a particular tool does not use keep their
// initial values.
@StreamParseable
struct BenchmarkQwen3ToolCall: Equatable, Codable {
  var name: String = ""
  var arguments: BenchmarkQwen3ToolArguments = BenchmarkQwen3ToolArguments()
}

@StreamParseable
struct BenchmarkQwen3ToolArguments: Equatable, Codable {
  var query: String = ""
  var path: String = ""
  var include: [String] = []
  var exclude: [String] = []
  var case_sensitive: Bool = false
  var max_results: Int = 0
  var context: BenchmarkQwen3SearchContext = BenchmarkQwen3SearchContext()
  var edits: [BenchmarkQwen3WorkspaceEdit] = []
}

@StreamParseable
struct BenchmarkQwen3SearchContext: Equatable, Codable {
  var before: Int = 0
  var after: Int = 0
  var languages: [String] = []
}

@StreamParseable
struct BenchmarkQwen3WorkspaceEdit: Equatable, Codable {
  var path: String = ""
  var line: Int = 0
  var delete_count: Int = 0
  var replacement: String = ""
  var reason: String = ""
}

@StreamParseable
struct BenchmarkQwen3StructuredResponse: Equatable, Codable {
  var summary: String = ""
  var findings: [BenchmarkQwen3Finding] = []
  var recommendation: BenchmarkQwen3Recommendation = BenchmarkQwen3Recommendation()
}

@StreamParseable
struct BenchmarkQwen3Finding: Equatable, Codable {
  var id: String = ""
  var severity: String = ""
  var path: String = ""
  var line: Int = 0
  var title: String = ""
  var detail: String = ""
  var tags: [String] = []
}

@StreamParseable
struct BenchmarkQwen3Recommendation: Equatable, Codable {
  var decision: String = ""
  var confidence: Double = 0
  var steps: [String] = []
}

// The same split as `BenchmarkTwitterStructure`, on the payload dominated by long escaped strings,
// where `String` materialization should show up.
@StreamParseable
struct BenchmarkLLMMessageStructure: Equatable {
  var content: [BenchmarkContentBlockStructure] = []
  var usage: BenchmarkUsageStructure = BenchmarkUsageStructure()
}

@StreamParseable
struct BenchmarkContentBlockStructure: Equatable {
  var absent_scalar: Int = 0
}

@StreamParseable
struct BenchmarkUsageStructure: Equatable {
  var absent_scalar: Int = 0
}
// swiftlint:enable identifier_name

// MARK: - Long strings

@StreamParseable
struct BenchmarkDocument: Equatable {
  var title: String = ""
  var body: String = ""
}

// MARK: - Structure only controls

// The `no values` control for a dictionary. Renaming keys cannot work here, because a dictionary
// matches every key and a value its schema refuses is a type mismatch. So the entry is still opened
// under its key, and its schema accepts the token and writes nothing. The split therefore keeps the
// cost of `enterKey` and removes only the scalar conversion.
//
// One `Int` of storage, so the dictionary grows as it does with the real value type.
//
// `StreamParseableObject` rather than `StreamPartial`: `_streamSchema(for:)` picks a schema by
// overload, and a `StreamPartial` matching none of the convertible overloads lands on the
// disfavored catch-all, a scalar schema that refuses every token. Only the `StreamParseableObject`
// overload forwards to `T.streamSchema`.
struct BenchmarkDiscardedScalar: Equatable, StreamInitializable, StreamParseableObject {
  var value: Int = 0

  static func streamInitialValue() -> Self { Self() }

  static var streamSchema: StreamSchema {
    StreamSchema(
      shape: .scalar,
      applyString: { _, _, _, _ in .applied },
      applyNumber: { _, _, _, _ in .applied },
      applyBoolean: { _, _, _ in .applied },
      applyNull: { _, _ in .applied }
    )
  }
}

extension BenchmarkDiscardedScalar: StreamParseable {
  typealias Partial = Self
}

// swiftlint:disable identifier_name

// `BenchmarkUserList` with the scalars renamed, like `BenchmarkTwitterStructure`.
@StreamParseable
struct BenchmarkUserListStructure: Equatable {
  var users: [BenchmarkUserStructure] = []
  var absent_total: Int = 0
}

@StreamParseable
struct BenchmarkUserStructure: Equatable {
  var absent_scalar: Int = 0
}

@StreamParseable
struct BenchmarkCountsStructure: Equatable {
  var counts: [String: BenchmarkDiscardedScalar] = [:]
}

// `BenchmarkCITM` without its values: `BenchmarkDiscardedScalar` under dictionaries, renamed
// scalars under objects, as in `BenchmarkTwitterStructure`.
@StreamParseable
struct BenchmarkCITMStructure: Equatable {
  var areaNames: [String: BenchmarkDiscardedScalar] = [:]
  var seatCategoryNames: [String: BenchmarkDiscardedScalar] = [:]
  var events: [String: BenchmarkCITMEventStructure] = [:]
  var performances: [BenchmarkCITMPerformanceStructure] = []
}

@StreamParseable
struct BenchmarkCITMEventStructure: Equatable {
  var absent_scalar: Int = 0
  var subTopicIds: [BenchmarkDiscardedScalar] = []
  var topicIds: [BenchmarkDiscardedScalar] = []
}

@StreamParseable
struct BenchmarkCITMPerformanceStructure: Equatable {
  var absent_scalar: Int = 0
  var prices: [BenchmarkCITMPriceStructure] = []
  var seatCategories: [BenchmarkCITMSeatCategoryStructure] = []
}

@StreamParseable
struct BenchmarkCITMPriceStructure: Equatable {
  var absent_scalar: Int = 0
}

@StreamParseable
struct BenchmarkCITMSeatCategoryStructure: Equatable {
  var absent_scalar: Int = 0
  var areas: [BenchmarkCITMAreaStructure] = []
}

@StreamParseable
struct BenchmarkCITMAreaStructure: Equatable {
  var absent_scalar: Int = 0
  var blockIds: [BenchmarkDiscardedScalar] = []
}

// swiftlint:enable identifier_name
