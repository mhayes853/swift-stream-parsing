import CustomDump
import Testing

import StreamParsing
import StreamParsingCore

@StreamParseable
struct DiffProfile: Equatable {
  var id: Int = 0
  var name: String = ""
  var email: String = ""
  var age: Int = 0
  var score: Double = 0
  var isActive: Bool = false
}

@StreamParseable
struct DiffAddress: Equatable {
  var street: String = ""
  var city: String = ""
}

@StreamParseable
struct DiffCompany: Equatable {
  var name: String = ""
  var address: DiffAddress = DiffAddress()
}

@StreamParseable
struct DiffEmployee: Equatable {
  var id: Int = 0
  var name: String = ""
  var company: DiffCompany = DiffCompany()
}

@StreamParseable
struct DiffUser: Equatable {
  var id: Int = 0
  var name: String = ""
}

@StreamParseable
struct DiffUserList: Equatable {
  var users: [DiffUser] = []
  var total: Int = 0
}

@StreamParseable
struct DiffMatrix: Equatable {
  var rows: [[Int]] = []
}

@StreamParseable
struct DiffText: Equatable {
  var text: String = ""
}

@Suite
struct `Parser corpus tests` {
  @Test
  func `Flat object values are what the document says`() throws {
    var value = DiffProfile.Partial()
    try parsePartial(
      #"{"id":4,"name":"Blob Johnson","email":"b@e.com","age":42,"score":98.25,"isActive":true}"#,
      into: &value
    )
    expectNoDifference(value.id, 4)
    expectNoDifference(value.name, "Blob Johnson")
    expectNoDifference(value.email, "b@e.com")
    expectNoDifference(value.age, 42)
    expectNoDifference(value.score, 98.25)
    expectNoDifference(value.isActive, true)
  }

  @Test
  func `Nested object values reach every depth`() throws {
    var value = DiffEmployee.Partial()
    try parsePartial(
      #"{"id":7,"company":{"name":"Point-Free","address":{"street":"123 Way","city":"Brooklyn"}}}"#,
      into: &value
    )
    expectNoDifference(value.id, 7)
    expectNoDifference(value.company?.name, "Point-Free")
    expectNoDifference(value.company?.address?.street, "123 Way")
    expectNoDifference(value.company?.address?.city, "Brooklyn")
  }

  @Test
  func `Arrays of objects keep their order and contents`() throws {
    var value = DiffUserList.Partial()
    try parsePartial(
      #"{"users":[{"id":1,"name":"A"},{"id":2,"name":"B"}],"total":2}"#, into: &value
    )
    expectNoDifference(value.total, 2)
    expectNoDifference(value.users?.map(\.id), [1, 2])
    expectNoDifference(value.users?.map(\.name), ["A", "B"])
  }

  @Test
  func `Nested array elements land in the right row`() throws {
    var value = DiffMatrix.Partial()
    try parsePartial(#"{"rows":[[1,2,3],[],[4]]}"#, into: &value)
    expectNoDifference(value.rows, [[1, 2, 3], [], [4]])
  }

  @Test(arguments: [
    (#"{"text":"plain"}"#, "plain"),
    (#"{"text":"a\nb\tc"}"#, "a\nb\tc"),
    (#"{"text":"quote \" and backslash \\"}"#, "quote \" and backslash \\"),
    (#"{"text":"slash \/"}"#, "slash /"),
    (#"{"text":"surrogate \ud83d\ude00"}"#, "surrogate 😀")
  ])
  func `Strings and escapes decode`(json: String, expected: String) throws {
    var value = DiffText.Partial()
    try parsePartial(json, into: &value)
    expectNoDifference(value.text.map(String.init), expected as String?)
  }

  // The parser emits begin and end with no chunk between them, so nothing materialized the
  // destination and it stayed nil.
  @Test
  func `An empty string is an empty value rather than nil`() throws {
    var value = DiffText.Partial()
    try parsePartial(#"{"text":""}"#, into: &value)
    expectNoDifference(value.text, "")
  }

  // MARK: - Regressions

  // A previous parser appended the trailing byte of a multi byte sequence as its own scalar, so
  // U+20AC arrived as U+00AC. The chunk boundary tests missed it because a consistently wrong value
  // satisfies "the same at every split".
  @Test(arguments: [
    (#"{"text":"unicode Aé€"}"#, "unicode Aé€"),
    (#"{"text":"raw Aé€😀"}"#, "raw Aé€😀")
  ])
  func `Multi byte UTF-8 decodes intact`(json: String, expected: String) throws {
    var value = DiffText.Partial()
    try parsePartial(json, into: &value)
    expectNoDifference(value.text.map(String.init), expected as String?)
  }

  // No leaf writes into an empty object, so only materializing on entry reports that the key was
  // present.
  @Test(arguments: [#"{"company":{}}"#, #"{"company":{"address":{}}}"#])
  func `An empty nested object is materialized`(json: String) throws {
    var value = DiffEmployee.Partial()
    try parsePartial(json, into: &value)
    expectNoDifference(value.company != nil, true)
  }
}
