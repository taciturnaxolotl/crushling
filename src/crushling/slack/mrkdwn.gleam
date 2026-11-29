//// Markdown as the agent writes it, turned into Slack's older mrkdwn, for
//// the places that only take mrkdwn: sections, and what goes in a
//// container (which refuses markdown blocks). Code is left alone; the rest
//// is escaped, so `<!channel>` or `<@U…>` in a report pings nobody.

import gleam/list
import gleam/string

pub fn from_markdown(markdown: String) -> String {
  string.split(markdown, "\n")
  |> list.map_fold(False, fn(in_code, line) {
    case is_fence(line), in_code {
      True, _ -> #(!in_code, line)
      False, True -> #(True, line)
      False, False -> #(False, convert_line(line))
    }
  })
  |> fn(pair) { pair.1 }
  |> string.join("\n")
}

/// A line that opens or closes a code block: only the fence and a language.
fn is_fence(line: String) -> Bool {
  case string.trim(line) {
    "```" <> rest -> !string.contains(rest, "`")
    _ -> False
  }
}

fn convert_line(line: String) -> String {
  let trimmed = string.trim_start(line)
  let indent = string.drop_end(line, string.length(trimmed))
  case heading(trimmed), trimmed {
    Ok(title), _ -> "*" <> inline(title, False) <> "*"
    _, "- " <> rest | _, "* " <> rest -> indent <> "• " <> inline(rest, True)
    _, _ -> indent <> inline(trimmed, True)
  }
}

/// A `#` heading's text, when the line is one.
fn heading(line: String) -> Result(String, Nil) {
  let title = string.trim_start(line) |> drop_hashes
  case string.starts_with(line, "#"), title {
    True, " " <> text if text != "" -> Ok(string.trim(text))
    _, _ -> Error(Nil)
  }
}

fn drop_hashes(text: String) -> String {
  case text {
    "#" <> rest -> drop_hashes(rest)
    _ -> text
  }
}

/// One line outside code blocks: inline code kept as it is, the rest
/// escaped with its emphasis and links turned into mrkdwn. A heading gets no
/// emphasis inside it, since the whole line is bold.
fn inline(line: String, emphasis: Bool) -> String {
  let parts = string.split(line, "`")
  let last = list.length(parts) - 1
  // An odd part is code, unless it follows a backtick that never closes.
  let unclosed = last % 2 == 1
  list.index_map(parts, fn(part, i) {
    case i % 2 == 1 && !{ unclosed && i == last } {
      True -> part
      False -> prose(part, emphasis)
    }
  })
  |> string.join("`")
}

fn prose(text: String, emphasis: Bool) -> String {
  links(text)
  |> list.map(fn(piece) {
    case piece {
      Link(label:, url:) ->
        "<"
        <> escape(url)
        <> "|"
        <> escape(string.replace(label, "|", "/"))
        <> ">"
      Plain(text) ->
        case emphasis {
          True -> emphasise(escape(text))
          False -> escape(string.replace(text, "*", ""))
        }
    }
  })
  |> string.concat
}

fn escape(text: String) -> String {
  text
  |> string.replace("&", "&amp;")
  |> string.replace("<", "&lt;")
  |> string.replace(">", "&gt;")
}

type Piece {
  Plain(String)
  Link(label: String, url: String)
}

/// Text split around `[label](url)` links. A url may hold balanced
/// parentheses, as in `…/wiki/Foo_(bar)`.
fn links(text: String) -> List(Piece) {
  case string.split_once(text, "[") {
    Error(Nil) -> [Plain(text)]
    Ok(#(before, rest)) ->
      case link(rest) {
        Ok(#(label, url, tail)) -> [
          Plain(before),
          Link(label:, url:),
          ..links(tail)
        ]
        Error(Nil) ->
          case links(rest) {
            [Plain(next), ..more] -> [Plain(before <> "[" <> next), ..more]
            more -> [Plain(before <> "["), ..more]
          }
      }
  }
}

fn link(rest: String) -> Result(#(String, String, String), Nil) {
  case string.split_once(rest, "](") {
    Ok(#(label, after)) if label != "" ->
      case string.contains(label, "["), url(string.to_graphemes(after), 0, "") {
        False, Ok(#(url, tail)) -> Ok(#(label, url, tail))
        _, _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// A url up to its closing `)`, counting the parentheses inside it.
fn url(
  chars: List(String),
  depth: Int,
  acc: String,
) -> Result(#(String, String), Nil) {
  case chars {
    [] | [" ", ..] -> Error(Nil)
    [")", ..rest] if depth == 0 ->
      case acc {
        "" -> Error(Nil)
        _ -> Ok(#(acc, string.concat(rest)))
      }
    [")", ..rest] -> url(rest, depth - 1, acc <> ")")
    ["(", ..rest] -> url(rest, depth + 1, acc <> "(")
    [c, ..rest] -> url(rest, depth, acc <> c)
  }
}

/// `**bold**` as `*bold*`, `*italic*` as `_italic_`, and
/// `~~struck~~` as `~struck~`. A star with a space beside it, as in
/// `2 * 3`, is left alone.
fn emphasise(text: String) -> String {
  text
  |> pairs("**", "\u{1}")
  |> pairs("~~", "~")
  |> pairs("*", "_")
  |> string.replace("\u{1}", "*")
}

/// Each `marker…marker` run, with text tight against both markers, turned
/// into `with…with`.
fn pairs(text: String, marker: String, with: String) -> String {
  case string.split_once(text, marker) {
    Error(Nil) -> text
    Ok(#(before, rest)) ->
      case string.split_once(rest, marker) {
        Ok(#(inner, after)) ->
          case tight(inner) {
            True ->
              before <> with <> inner <> with <> pairs(after, marker, with)
            False -> before <> marker <> pairs(rest, marker, with)
          }
        Error(Nil) -> text
      }
  }
}

fn tight(inner: String) -> Bool {
  inner != "" && string.trim(inner) == inner
}
