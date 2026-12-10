//// Charts and tables an agent asks for: what it gets back when they are
//// wrong, and the blocks Slack is sent when they are right.

import crushling/slack/data
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/string
import slackline/block

fn arguments(text: String) {
  let assert Ok(arguments) = json.parse(text, decode.dynamic)
  arguments
}

fn chart(text: String) {
  data.chart(arguments(text))
}

fn table(text: String) {
  data.table(arguments(text))
}

fn sent(posted: data.Posted) -> String {
  json.to_string(json.array(posted.blocks, block.block_to_json))
}

pub fn a_chart_is_built_from_series_test() {
  let assert Ok(posted) =
    chart(
      "{\"title\":\"Replies per hour\",\"categories\":[\"17:00\",\"18:00\"],\"series\":[{\"name\":\"people\",\"values\":[212,301]},{\"name\":\"bots\",\"values\":[4,6.5]}],\"y_label\":\"replies\"}",
    )
  assert posted.text == "Replies per hour"
  assert sent(posted)
    == "[{\"type\":\"data_visualization\",\"title\":\"Replies per hour\",\"chart\":{\"type\":\"bar\",\"series\":[{\"name\":\"people\",\"data\":[{\"label\":\"17:00\",\"value\":212.0},{\"label\":\"18:00\",\"value\":301.0}]},{\"name\":\"bots\",\"data\":[{\"label\":\"17:00\",\"value\":4.0},{\"label\":\"18:00\",\"value\":6.5}]}],\"axis_config\":{\"categories\":[\"17:00\",\"18:00\"],\"y_label\":\"replies\"}}}]"
  let assert Ok(pie) =
    chart(
      "{\"title\":\"Who replied\",\"type\":\"pie\",\"categories\":[\"people\",\"bots\"],\"series\":[{\"values\":[797,19]}]}",
    )
  assert string.contains(sent(pie), "\"segments\":[{\"label\":\"people\"")
}

pub fn a_wrong_chart_says_what_to_fix_test() {
  let wrong = fn(text, says) {
    let assert Error(why) = chart(text)
    assert string.contains(why, says)
  }
  wrong(
    "{\"title\":\"t\",\"categories\":[\"a\",\"b\"],\"series\":[{\"name\":\"s\",\"values\":[1]}]}",
    "1 values for 2 categories",
  )
  wrong(
    "{\"title\":\"t\",\"type\":\"pie\",\"categories\":[\"a\",\"b\"],\"series\":[{\"values\":[1,0]}]}",
    "above zero",
  )
  wrong(
    "{\"title\":\"t\",\"categories\":[\"a\",\"a\"],\"series\":[{\"name\":\"s\",\"values\":[1,2]}]}",
    "must be different",
  )
  wrong(
    "{\"title\":\"t\",\"type\":\"scatter\",\"categories\":[\"a\"],\"series\":[{\"name\":\"s\",\"values\":[1]}]}",
    "bar, line, area or pie",
  )
  wrong(
    "{\"title\":\""
      <> string.repeat("x", 51)
      <> "\",\"categories\":[\"a\"],\"series\":[{\"name\":\"s\",\"values\":[1]}]}",
    "Slack takes 50",
  )
  wrong("{\"title\":\"t\"}", "give a title, categories")
}

pub fn a_table_sorts_numbers_as_numbers_test() {
  let assert Ok(posted) =
    table(
      "{\"caption\":\"Replies by person\",\"headers\":[\"person\",\"replies\"],\"rows\":[[\"ana\",41],[\"ben\",38.5]]}",
    )
  assert sent(posted)
    == "[{\"type\":\"data_table\",\"rows\":[[{\"type\":\"raw_text\",\"text\":\"person\"},{\"type\":\"raw_text\",\"text\":\"replies\"}],[{\"type\":\"raw_text\",\"text\":\"ana\"},{\"type\":\"raw_number\",\"value\":41.0,\"text\":\"41\"}],[{\"type\":\"raw_text\",\"text\":\"ben\"},{\"type\":\"raw_number\",\"value\":38.5,\"text\":\"38.5\"}]],\"page_size\":10,\"caption\":\"Replies by person\"}]"
  let row = "[\"x\",1]"
  let many = string.join(list.repeat(row, 201), ",")
  let assert Error(why) =
    table(
      "{\"caption\":\"c\",\"headers\":[\"a\",\"b\"],\"rows\":[" <> many <> "]}",
    )
  assert string.contains(why, "at most 200 rows")
  let assert Error(why) =
    table("{\"caption\":\"c\",\"headers\":[\"a\",\"b\"],\"rows\":[[\"x\"]]}")
  assert string.contains(why, "row 1 has 1 cells for 2 columns")
}
