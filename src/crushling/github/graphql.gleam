//// GraphQL requests to GitHub, read once: whether they only read, write
//// only in ways agents may, or do something else, and which repository
//// they're about when that can be told.

import crushling/github/repo.{type Repo}
import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/string

/// A request's query, its string variables, and the query's tokens.
pub opaque type Body {
  Body(query: String, variables: List(#(String, String)), tokens: List(Token))
}

/// What a request does.
pub type Kind {
  Reads
  /// Only mutations agents may make, as the person, once unlocked.
  Writes
  Refused
}

/// Names and punctuation; strings and comments are dropped.
type Token {
  Name(String)
  Punct(String)
}

/// The mutations an unlocked thread may make: comments, issues, labels,
/// assignees, reactions, pull requests and reviews. Never merging.
const writable = [
  "addComment", "updateIssueComment", "closeIssue", "reopenIssue", "createIssue",
  "updateIssue", "addLabelsToLabelable", "removeLabelsFromLabelable",
  "addAssigneesToAssignable", "removeAssigneesFromAssignable", "addReaction",
  "removeReaction", "createPullRequest", "updatePullRequest", "closePullRequest",
  "reopenPullRequest", "markPullRequestReadyForReview",
  "convertPullRequestToDraft", "requestReviews", "addPullRequestReview",
  "submitPullRequestReview", "addPullRequestReviewComment",
  "addPullRequestReviewThread",
]

/// A GraphQL request body: JSON with a `query`, and maybe `variables`.
pub fn parse(body: BitArray) -> Result(Body, Nil) {
  use text <- result.try(bit_array.to_string(body))
  json.parse(text, {
    use query <- decode.field("query", decode.string)
    use variables <- decode.optional_field(
      "variables",
      [],
      decode.dict(decode.string, decode.dynamic)
        |> decode.map(fn(vars) {
          dict.to_list(vars)
          |> list.filter_map(fn(pair) {
            decode.run(pair.1, decode.string)
            |> result.map(fn(value) { #(pair.0, value) })
          })
        }),
    )
    decode.success(Body(
      query,
      variables,
      tokens(string.to_graphemes(query), []),
    ))
  })
  |> result.replace_error(Nil)
}

/// Whether a request only reads, writes as allowed, or neither. A query
/// that can't be parsed only reads if it says neither `mutation` nor
/// `subscription` outside strings and comments.
pub fn kind(body: Body) -> Kind {
  case operations(body.tokens, []) {
    Error(Nil) ->
      case only_reads(body) {
        True -> Reads
        False -> Refused
      }
    Ok(operations) -> {
      let mutations = fields_of(operations, "mutation")
      let subscribes =
        list.any(operations, fn(operation) { operation.0 == "subscription" })
      let allowed = fn(fields) {
        fields != [] && list.all(fields, list.contains(writable, _))
      }
      case subscribes, mutations {
        True, _ -> Refused
        False, [] -> Reads
        False, mutations ->
          case list.all(mutations, allowed) {
            True -> Writes
            False -> Refused
          }
      }
    }
  }
}

/// The top-level fields of each mutation in the request, aliases resolved.
@internal
pub fn mutations(body: Body) -> Result(List(List(String)), Nil) {
  operations(body.tokens, []) |> result.map(fields_of(_, "mutation"))
}

fn fields_of(
  operations: List(#(String, List(String))),
  kind: String,
) -> List(List(String)) {
  list.filter_map(operations, fn(operation) {
    case operation.0 == kind {
      True -> Ok(operation.1)
      False -> Error(Nil)
    }
  })
}

/// Whether a request says neither `mutation` nor `subscription` anywhere
/// outside strings and comments. GitHub's schema has no field by either
/// name, so the only cost of so blunt a check is refusing an alias called
/// that.
pub fn only_reads(body: Body) -> Bool {
  list.all(body.tokens, fn(token) {
    token != Name("mutation") && token != Name("subscription")
  })
}

/// The repository a request is about, when it names exactly one: by
/// `owner` and `name` (or `repo`) variables, as `gh` sends them, or by
/// `repository(owner: "…", name: "…")` written into the query.
pub fn target(body: Body) -> Option(Repo) {
  let Body(query:, variables:, ..) = body
  let by_variables = {
    use owner <- result.try(list.key_find(variables, "owner"))
    use name <- result.try(
      list.key_find(variables, "name")
      |> result.lazy_or(fn() { list.key_find(variables, "repo") }),
    )
    repo.from_api_segments(owner, name)
  }
  let by_literal = {
    use owner <- result.try(literal_argument(query, "owner"))
    use name <- result.try(literal_argument(query, "name"))
    repo.from_api_segments(owner, name)
  }
  result.or(by_variables, by_literal) |> option.from_result
}

/// The string given for argument `name` in `query`, as in `owner: "x"`,
/// when it is given exactly once.
fn literal_argument(query: String, name: String) -> Result(String, Nil) {
  let squashed = string.replace(query, " ", "")
  case string.split(squashed, name <> ":\"") {
    [_, rest] ->
      string.split_once(rest, "\"") |> result.map(fn(pair) { pair.0 })
    _ -> Error(Nil)
  }
}

// The document ---------------------------------------------------------------

/// Each operation's kind and top-level field names, in order; a fragment
/// spread among them is named "...". Fragment definitions are skipped.
fn operations(
  tokens: List(Token),
  found: List(#(String, List(String))),
) -> Result(List(#(String, List(String))), Nil) {
  case tokens {
    [] -> Ok(list.reverse(found))
    [Punct("{"), ..rest] -> {
      use #(fields, rest) <- result.try(selections(rest, []))
      operations(rest, [#("query", fields), ..found])
    }
    [Name("fragment"), Name(_), Name("on"), Name(_), ..rest] -> {
      use rest <- result.try(directives(rest))
      case rest {
        [Punct("{"), ..] ->
          group(rest, "{", "}") |> result.try(operations(_, found))
        _ -> Error(Nil)
      }
    }
    [Name(kind), ..rest]
      if kind == "query" || kind == "mutation" || kind == "subscription"
    -> {
      let rest = case rest {
        [Name(_), ..rest] -> rest
        _ -> rest
      }
      use rest <- result.try(optional_group(rest, "(", ")"))
      use rest <- result.try(directives(rest))
      case rest {
        [Punct("{"), ..rest] -> {
          use #(fields, rest) <- result.try(selections(rest, []))
          operations(rest, [#(kind, fields), ..found])
        }
        _ -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

/// A selection set's field names, after its `{`, up to its `}`.
fn selections(
  tokens: List(Token),
  found: List(String),
) -> Result(#(List(String), List(Token)), Nil) {
  case tokens {
    [Punct("}"), ..rest] -> Ok(#(list.reverse(found), rest))
    [Punct("."), Punct("."), Punct("."), ..rest] -> {
      let rest = case rest {
        [Name("on"), Name(_), ..rest] -> rest
        [Name(_), ..rest] -> rest
        _ -> rest
      }
      use rest <- result.try(field_rest(rest))
      selections(rest, ["...", ..found])
    }
    [Name(_), Punct(":"), Name(field), ..rest] | [Name(field), ..rest] -> {
      use rest <- result.try(field_rest(rest))
      selections(rest, [field, ..found])
    }
    _ -> Error(Nil)
  }
}

/// A field's arguments, directives and selections, all skipped.
fn field_rest(tokens: List(Token)) -> Result(List(Token), Nil) {
  use rest <- result.try(optional_group(tokens, "(", ")"))
  use rest <- result.try(directives(rest))
  optional_group(rest, "{", "}")
}

fn directives(tokens: List(Token)) -> Result(List(Token), Nil) {
  case tokens {
    [Punct("@"), Name(_), ..rest] ->
      optional_group(rest, "(", ")") |> result.try(directives)
    _ -> Ok(tokens)
  }
}

fn optional_group(
  tokens: List(Token),
  open: String,
  close: String,
) -> Result(List(Token), Nil) {
  case tokens {
    [Punct(c), ..] if c == open -> group(tokens, open, close)
    _ -> Ok(tokens)
  }
}

/// What follows the group `tokens` opens with `open`, nested ones and all.
fn group(
  tokens: List(Token),
  open: String,
  close: String,
) -> Result(List(Token), Nil) {
  skip_group(tokens, open, close, 0)
}

fn skip_group(
  tokens: List(Token),
  open: String,
  close: String,
  depth: Int,
) -> Result(List(Token), Nil) {
  case tokens {
    [] -> Error(Nil)
    [Punct(c), ..rest] if c == open -> skip_group(rest, open, close, depth + 1)
    [Punct(c), ..rest] if c == close && depth == 1 -> Ok(rest)
    [Punct(c), ..rest] if c == close -> skip_group(rest, open, close, depth - 1)
    [_, ..rest] -> skip_group(rest, open, close, depth)
  }
}

// Tokens ---------------------------------------------------------------------

fn tokens(chars: List(String), found: List(Token)) -> List(Token) {
  case chars {
    [] -> list.reverse(found)
    ["#", ..rest] -> tokens(skip_line(rest), found)
    ["\"", "\"", "\"", ..rest] -> tokens(skip_block(rest), found)
    ["\"", ..rest] -> tokens(skip_string(rest), found)
    [c, ..rest] ->
      case is_name(c), ignored(c) {
        True, _ -> name(rest, c, found)
        False, True -> tokens(rest, found)
        False, False -> tokens(rest, [Punct(c), ..found])
      }
  }
}

fn name(chars: List(String), word: String, found: List(Token)) -> List(Token) {
  case chars {
    [c, ..rest] ->
      case is_name(c) {
        True -> name(rest, word <> c, found)
        False -> tokens(chars, [Name(word), ..found])
      }
    [] -> list.reverse([Name(word), ..found])
  }
}

fn is_name(c: String) -> Bool {
  string.contains(
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_",
    c,
  )
}

/// Whitespace, commas and the byte order mark mean nothing in GraphQL.
fn ignored(c: String) -> Bool {
  case c {
    " " | "\t" | "\n" | "\r" | "\r\n" | "," | "\u{FEFF}" -> True
    _ -> False
  }
}

fn skip_line(chars: List(String)) -> List(String) {
  case chars {
    [] -> []
    ["\n", ..rest] | ["\r", ..rest] | ["\r\n", ..rest] -> rest
    [_, ..rest] -> skip_line(rest)
  }
}

fn skip_string(chars: List(String)) -> List(String) {
  case chars {
    [] -> []
    ["\\", _, ..rest] -> skip_string(rest)
    ["\"", ..rest] -> rest
    [_, ..rest] -> skip_string(rest)
  }
}

fn skip_block(chars: List(String)) -> List(String) {
  case chars {
    [] -> []
    ["\\", "\"", "\"", "\"", ..rest] -> skip_block(rest)
    ["\"", "\"", "\"", ..rest] -> rest
    [_, ..rest] -> skip_block(rest)
  }
}
