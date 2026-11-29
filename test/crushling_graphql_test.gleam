//// GraphQL requests, read once: which only read, which write only as
//// unlocked threads may, and which repository they name.

import crushling/github/graphql.{Reads, Refused, Writes}
import crushling/github/repo
import gleam/bit_array
import gleam/option.{None, Some}
import gleam/string

fn parsed(query: String) -> graphql.Body {
  let assert Ok(body) =
    graphql.parse(bit_array.from_string(
      "{\"query\":" <> string.inspect(query) <> "}",
    ))
  body
}

fn kind(query: String) -> graphql.Kind {
  graphql.kind(parsed(query))
}

pub fn only_reads_test() {
  let q = fn(query) { graphql.only_reads(parsed(query)) }
  let assert True = q("query { viewer { login } }")
  let assert True = q("{ repository(owner: \"a\", name: \"b\") { id } }")
  let assert False = q("mutation { addStar(input: {}) { clientMutationId } }")
  let assert False = q("  # a comment\n mutation M { x }")
  let assert False = q("subscription { x }")
  let assert False = q("query A { a } mutation B { b }")
  // Only outside strings and comments.
  let assert True = q("{ search(query: \"mutation testing\") { issueCount } }")
  let assert True = q("# mutation\n{ viewer { login } }")
  let assert True = q("{ a(b: \"\"\"say \\\"\"\" mutation\"\"\") }")
  // Not GraphQL at all.
  let assert Error(Nil) = graphql.parse(<<"mutation { x }">>)
  let assert Error(Nil) = graphql.parse(<<"{\"variables\":{}}">>)
}

pub fn kinds_test() {
  let assert Reads = kind("query { viewer { login } }")
  let assert Reads = kind("{ viewer { login } }")
  let assert Reads =
    kind(
      "query Q($owner: String!, $name: String = \"x\") @cached { repository(owner: $owner, name: $name) { ...F } } fragment F on Repository { id }",
    )
  let assert Refused = kind("subscription { x }")
  let assert Writes =
    kind(
      "mutation { addComment(input: {subjectId: \"I_1\", body: \"hi\"}) { clientMutationId } }",
    )
  let assert Writes =
    kind(
      "mutation Close($id: ID!) { closeIssue(input: {issueId: $id}) { issue { state } } }",
    )
  // Aliases count by the field they alias.
  let assert Writes =
    kind(
      "mutation { a: closeIssue(input: {}) { x } b: reopenIssue(input: {}) { x } }",
    )
  let assert Refused =
    kind("mutation { closeIssue: mergePullRequest(input: {}) { x } }")
  let assert Refused = kind("mutation { mergePullRequest(input: {}) { x } }")
  let assert Refused = kind("mutation { deleteRepository(input: {}) { x } }")
  // One field off the list refuses the lot.
  let assert Refused =
    kind(
      "mutation { addComment(input: {}) { x } mergePullRequest(input: {}) { x } }",
    )
  let assert Refused =
    kind(
      "mutation A { addComment(input: {}) { x } } mutation B { addStar(input: {}) { x } }",
    )
  // A fragment spread could hide anything.
  let assert Refused =
    kind(
      "mutation { ...M } fragment M on Mutation { mergePullRequest(input: {}) { x } }",
    )
  // Names in strings, comments and arguments aren't fields.
  let assert Refused =
    kind(
      "mutation { addStar(input: {body: \"addComment\"}) { x } } # addComment",
    )
  let assert Writes =
    kind(
      "mutation {\r\n  # mergePullRequest\r\n  addComment(input: {body: \"\"\"mergePullRequest { }\"\"\"}) { x }\r\n}",
    )
  let assert Refused = kind("mutation { }")
  // What can't be parsed only reads if it never says mutation.
  let assert Reads = kind("{ viewer { login }")
  let assert Refused = kind("mutation { addComment(input: {}) { x }")
}

pub fn mutations_test() {
  let assert Ok([["addComment", "closeIssue"]]) =
    graphql.mutations(parsed(
      "mutation M($id: ID!, $b: String = \"{\") { c: addComment(input: {subjectId: $id, body: $b}) { commentEdge { node { id } } } closeIssue(input: {issueId: $id}) @include(if: true) { clientMutationId } }",
    ))
  let assert Ok([]) = graphql.mutations(parsed("{ viewer { login } }"))
}

pub fn target_test() {
  let full = fn(body) {
    let assert Ok(body) = graphql.parse(bit_array.from_string(body))
    graphql.target(body) |> option.map(repo.full)
  }
  // gh's own queries pass the repo as variables.
  let assert Some("octo/hyper") =
    full(
      "{\"query\":\"query($owner:String!,$repo:String!){repository(owner:$owner,name:$repo){id}}\",\"variables\":{\"owner\":\"octo\",\"repo\":\"hyper\",\"first\":5}}",
    )
  let assert Some("octo/hyper") =
    full(
      "{\"query\":\"{ repository(owner: \\\"octo\\\", name: \\\"hyper\\\") { id } }\"}",
    )
  // Nothing to go by, or two repos: no guess.
  let assert None = full("{\"query\":\"{ viewer { login } }\"}")
  let assert None =
    full(
      "{\"query\":\"{ a: repository(owner: \\\"o\\\", name: \\\"x\\\") { id } b: repository(owner: \\\"o\\\", name: \\\"y\\\") { id } }\"}",
    )
}
