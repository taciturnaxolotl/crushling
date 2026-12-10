//// Charts and tables an agent asks for, checked against Slack's limits and
//// built as Block Kit, so a bad one comes back to the agent as an error it
//// can fix rather than a block Slack refuses.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set
import gleam/string
import slackline/block
import slackline/block/data_table

/// The text Slack shows in notifications, and the blocks.
pub type Posted {
  Posted(text: String, blocks: List(block.Block))
}

type Series {
  Series(name: String, values: List(Float))
}

fn number() -> decode.Decoder(Float) {
  decode.one_of(decode.float, [decode.int |> decode.map(int.to_float)])
}

fn optional_string(name: String, next: fn(String) -> decode.Decoder(a)) {
  decode.optional_field(name, "", decode.string, next)
}

/// A chart from `arguments`: a title, a type (`bar`, `line`, `area` or
/// `pie`), the categories along the x-axis (a pie's slices), and series of
/// one value per category.
pub fn chart(arguments: Dynamic) -> Result(Posted, String) {
  let decoder = {
    use title <- decode.field("title", decode.string)
    use kind <- optional_string("type")
    use categories <- decode.field("categories", decode.list(decode.string))
    use series <- decode.field(
      "series",
      decode.list({
        use name <- optional_string("name")
        use values <- decode.field("values", decode.list(number()))
        decode.success(Series(name:, values:))
      }),
    )
    use x_label <- optional_string("x_label")
    use y_label <- optional_string("y_label")
    decode.success(#(title, kind, categories, series, x_label, y_label))
  }
  use #(title, kind, categories, series, x_label, y_label) <- result.try(
    decode.run(arguments, decoder)
    |> result.replace_error(
      "give a title, categories (strings) and series ({name, values}), each with one number per category",
    ),
  )
  let title = string.trim(title)
  use _ <- result.try(within("the title", title, 50))
  use _ <- result.try(case list.length(categories) {
    0 -> Error("give at least one category")
    n if n > 20 -> Error("at most 20 categories, not " <> int.to_string(n))
    _ -> Ok(Nil)
  })
  use _ <- result.try(each_within("category", categories, 20))
  use _ <- result.try(distinct("category", categories))
  use _ <- result.try(within("x_label", x_label, 50))
  use _ <- result.try(within("y_label", y_label, 50))
  use _ <- result.try(
    list.try_each(series, fn(one) {
      case list.length(one.values) == list.length(categories) {
        True -> Ok(Nil)
        False ->
          Error(
            "series \""
            <> one.name
            <> "\" has "
            <> int.to_string(list.length(one.values))
            <> " values for "
            <> int.to_string(list.length(categories))
            <> " categories; give one value per category",
          )
      }
    }),
  )
  use chart <- result.try(case kind {
    "pie" -> pie(categories, series)
    "bar" | "" -> lines(categories, series, x_label, y_label, block.BarChart)
    "line" -> lines(categories, series, x_label, y_label, block.LineChart)
    "area" -> lines(categories, series, x_label, y_label, block.AreaChart)
    other -> Error("type is bar, line, area or pie, not \"" <> other <> "\"")
  })
  Ok(Posted(title, [block.data_visualization(title:, chart:, with: [])]))
}

fn pie(
  categories: List(String),
  series: List(Series),
) -> Result(block.Chart, String) {
  case series {
    [Series(values:, ..)] -> {
      use _ <- result.try(case list.length(categories) > 12 {
        True -> Error("a pie has at most 12 slices")
        False -> Ok(Nil)
      })
      use _ <- result.try(case list.all(values, fn(value) { value >. 0.0 }) {
        True -> Ok(Nil)
        False -> Error("a pie's values must all be above zero")
      })
      Ok(block.PieChart(
        list.zip(categories, values)
        |> list.map(fn(pair) { block.ChartSegment(pair.0, pair.1) }),
      ))
    }
    _ -> Error("a pie takes exactly one series")
  }
}

fn lines(
  categories: List(String),
  series: List(Series),
  x_label: String,
  y_label: String,
  make: fn(List(block.ChartDataSeries), block.ChartAxisConfig) -> block.Chart,
) -> Result(block.Chart, String) {
  let names = list.map(series, fn(one) { one.name })
  use _ <- result.try(case list.length(series) {
    0 -> Error("give at least one series")
    n if n > 12 -> Error("at most 12 series, not " <> int.to_string(n))
    _ -> Ok(Nil)
  })
  use _ <- result.try(case list.any(names, fn(name) { name == "" }) {
    True -> Error("give every series a name")
    False -> Ok(Nil)
  })
  use _ <- result.try(each_within("series name", names, 20))
  use _ <- result.try(distinct("series name", names))
  let data =
    list.map(series, fn(one) {
      block.ChartDataSeries(
        name: one.name,
        data: list.zip(categories, one.values)
          |> list.map(fn(pair) { block.ChartDataPoint(pair.0, pair.1) }),
      )
    })
  Ok(make(
    data,
    block.ChartAxisConfig(
      categories:,
      x_label: maybe(x_label),
      y_label: maybe(y_label),
    ),
  ))
}

/// A sortable, paged table from `arguments`: a caption, the column headers,
/// and rows of one cell per column, each a string or a number.
pub fn table(arguments: Dynamic) -> Result(Posted, String) {
  let cell =
    decode.one_of(number() |> decode.map(Ok), [
      decode.string |> decode.map(Error),
    ])
  let decoder = {
    use caption <- decode.field("caption", decode.string)
    use headers <- decode.field("headers", decode.list(decode.string))
    use rows <- decode.field("rows", decode.list(decode.list(cell)))
    use page_size <- decode.optional_field("page_size", 10, decode.int)
    decode.success(#(caption, headers, rows, page_size))
  }
  use #(caption, headers, rows, page_size) <- result.try(
    decode.run(arguments, decoder)
    |> result.replace_error(
      "give a caption, headers (strings) and rows (lists of strings or numbers)",
    ),
  )
  let caption = string.trim(caption)
  use _ <- result.try(case caption {
    "" -> Error("give the table a caption")
    _ -> Ok(Nil)
  })
  let width = list.length(headers)
  use _ <- result.try(case width {
    0 -> Error("give at least one column")
    n if n > 20 -> Error("at most 20 columns, not " <> int.to_string(n))
    _ -> Ok(Nil)
  })
  use _ <- result.try(case list.length(rows) {
    0 -> Error("give at least one row")
    n if n > 200 ->
      Error(
        "at most 200 rows, not "
        <> int.to_string(n)
        <> "; post the top ones, or share the rest as a file",
      )
    _ -> Ok(Nil)
  })
  use _ <- result.try(
    list.index_map(rows, fn(row, i) { #(i, row) })
    |> list.try_each(fn(pair) {
      case list.length(pair.1) == width {
        True -> Ok(Nil)
        False ->
          Error(
            "row "
            <> int.to_string(pair.0 + 1)
            <> " has "
            <> int.to_string(list.length(pair.1))
            <> " cells for "
            <> int.to_string(width)
            <> " columns",
          )
      }
    }),
  )
  let shown = fn(cell) {
    case cell {
      Ok(value) -> number_text(value)
      Error(text) -> text
    }
  }
  let size =
    list.flatten([headers, ..list.map(rows, list.map(_, shown))])
    |> list.fold(0, fn(sum, text) { sum + string.length(text) })
  use _ <- result.try(case size > 20_000 {
    True ->
      Error(
        "the cells hold "
        <> int.to_string(size)
        <> " characters, over Slack's 20,000; post fewer rows or shorter cells",
      )
    False -> Ok(Nil)
  })
  let header = list.map(headers, block.RawTextCell)
  let body =
    list.map(rows, fn(row) {
      list.map(row, fn(cell) {
        case cell {
          Ok(value) ->
            block.RawNumberCell(Some(value), Some(number_text(value)))
          Error(text) -> block.RawTextCell(text)
        }
      })
    })
  Ok(
    Posted(caption, [
      block.data_table(rows: [header, ..body], caption:, with: [
        data_table.page_size(int.clamp(page_size, 1, 100)),
      ]),
    ]),
  )
}

/// A number as a person would write it: no ".0" on a whole one.
fn number_text(value: Float) -> String {
  let whole = float.truncate(value)
  case int.to_float(whole) == value {
    True -> int.to_string(whole)
    False -> float.to_string(value)
  }
}

fn within(what: String, text: String, limit: Int) -> Result(Nil, String) {
  case string.length(text) > limit {
    True ->
      Error(
        what
        <> " is "
        <> int.to_string(string.length(text))
        <> " characters; Slack takes "
        <> int.to_string(limit),
      )
    False -> Ok(Nil)
  }
}

fn each_within(
  what: String,
  texts: List(String),
  limit: Int,
) -> Result(Nil, String) {
  list.try_each(texts, fn(text) {
    within(what <> " \"" <> text <> "\"", text, limit)
  })
}

fn distinct(what: String, texts: List(String)) -> Result(Nil, String) {
  case set.size(set.from_list(texts)) == list.length(texts) {
    True -> Ok(Nil)
    False -> Error("each " <> what <> " must be different")
  }
}

fn maybe(text: String) -> option.Option(String) {
  case string.trim(text) {
    "" -> None
    text -> Some(text)
  }
}

/// The input schema of the chart tool.
pub fn chart_schema() -> json.Json {
  object(
    [
      #("title", text("The chart's title, at most 50 characters.")),
      #(
        "type",
        json.object([
          #("type", json.string("string")),
          #("enum", json.array(["bar", "line", "area", "pie"], json.string)),
          #(
            "description",
            json.string(
              "bar (the default) to compare categories; line or area only when the categories are steps of a continuous axis such as time; pie for parts of a whole.",
            ),
          ),
        ]),
      ),
      #(
        "categories",
        strings(
          "The x-axis labels, or a pie's slices, in order: at most 20, each at most 20 characters.",
        ),
      ),
      #(
        "series",
        json.object([
          #("type", json.string("array")),
          #(
            "description",
            json.string(
              "At most 12 series, each with one value per category. A pie takes exactly one.",
            ),
          ),
          #(
            "items",
            object(
              [
                #("name", text("The legend label, at most 20 characters.")),
                #(
                  "values",
                  json.object([
                    #("type", json.string("array")),
                    #("items", json.object([#("type", json.string("number"))])),
                  ]),
                ),
              ],
              ["values"],
            ),
          ),
        ]),
      ),
      #("x_label", text("The x-axis label, at most 50 characters.")),
      #("y_label", text("The y-axis label, at most 50 characters.")),
    ],
    ["title", "categories", "series"],
  )
}

/// The input schema of the table tool.
pub fn table_schema() -> json.Json {
  object(
    [
      #("caption", text("What the table shows.")),
      #("headers", strings("The column names, at most 20.")),
      #(
        "rows",
        json.object([
          #("type", json.string("array")),
          #(
            "description",
            json.string(
              "At most 200 rows of one cell per column. Give numbers as numbers so they sort as numbers.",
            ),
          ),
          #(
            "items",
            json.object([
              #("type", json.string("array")),
              #(
                "items",
                json.object([
                  #("type", json.array(["string", "number"], json.string)),
                ]),
              ),
            ]),
          ),
        ]),
      ),
      #(
        "page_size",
        json.object([
          #("type", json.string("integer")),
          #("description", json.string("Rows a page shows; default 10.")),
        ]),
      ),
    ],
    ["caption", "headers", "rows"],
  )
}

fn object(
  properties: List(#(String, json.Json)),
  required: List(String),
) -> json.Json {
  json.object([
    #("type", json.string("object")),
    #("properties", json.object(properties)),
    #("required", json.array(required, json.string)),
  ])
}

fn text(description: String) -> json.Json {
  json.object([
    #("type", json.string("string")),
    #("description", json.string(description)),
  ])
}

fn strings(description: String) -> json.Json {
  json.object([
    #("type", json.string("array")),
    #("items", json.object([#("type", json.string("string"))])),
    #("description", json.string(description)),
  ])
}
