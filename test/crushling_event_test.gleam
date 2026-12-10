import crushling/crush/event

pub fn assistant_message_test() {
  let frame =
    "{\"type\":\"message\",\"payload\":{\"type\":\"updated\",\"payload\":{\"id\":\"m1\",\"role\":\"assistant\",\"session_id\":\"s1\",\"parts\":[{\"type\":\"reasoning\",\"data\":{\"thinking\":\"hm\"}},{\"type\":\"text\",\"data\":{\"text\":\"Hello \"}},{\"type\":\"text\",\"data\":{\"text\":\"secret\",\"hidden\":true}},{\"type\":\"text\",\"data\":{\"text\":\"world\"}},{\"type\":\"tool_call\",\"data\":{\"id\":\"c1\",\"name\":\"bash\",\"input\":\"{\\\"command\\\":\\\"ls\\\"}\",\"finished\":true}},{\"type\":\"finish\",\"data\":{\"reason\":\"tool_use\"}}]}}}"
  let assert Ok(event.MessageEvent(
    op: "updated",
    message: event.Message(
      id: "m1",
      session_id: "s1",
      role: event.Assistant,
      text: "Hello world",
      tool_calls: [event.ToolCall("c1", "bash", "{\"command\":\"ls\"}")],
      tool_results: [],
      reports: [],
      model: "",
    ),
  )) = event.parse(frame)
}

pub fn a_message_names_the_model_that_wrote_it_test() {
  let frame = fn(fields) {
    "{\"type\":\"message\",\"payload\":{\"type\":\"updated\",\"payload\":{\"id\":\"m1\",\"role\":\"assistant\",\"session_id\":\"s1\",\"parts\":[]"
    <> fields
    <> "}}}"
  }
  let model = fn(fields) {
    let assert Ok(event.MessageEvent(message:, ..)) = event.parse(frame(fields))
    message.model
  }
  // The values crush stores for a routed model, as read on the homelab.
  assert model(
      ",\"model\":\"prism\",\"model_name\":\"Prism\",\"provider\":\"hyper\",\"prism_model_id\":\"glm-5.3\",\"prism_model_name\":\"GLM 5.3\"",
    )
    == "Prism (GLM 5.3)"
  assert model(",\"model\":\"gpt\",\"model_name\":\"GPT\"") == "GPT"
  assert model(",\"model\":\"gpt\"") == "gpt"
  assert model("") == ""
}

pub fn tool_result_message_test() {
  let frame =
    "{\"type\":\"message\",\"payload\":{\"type\":\"created\",\"payload\":{\"id\":\"m2\",\"role\":\"tool\",\"session_id\":\"s1\",\"parts\":[{\"type\":\"tool_result\",\"data\":{\"tool_call_id\":\"c1\",\"name\":\"bash\",\"content\":\"README.md\",\"metadata\":\"{}\",\"is_error\":false}}]}}}"
  let assert Ok(event.MessageEvent(
    message: event.Message(role: event.Tool, tool_results: [result], ..),
    ..,
  )) = event.parse(frame)
  let assert event.ToolResult("c1", "bash", "README.md", False) = result
}

pub fn run_complete_test() {
  let frame =
    "{\"type\":\"run_complete\",\"payload\":{\"type\":\"created\",\"payload\":{\"session_id\":\"s1\",\"run_id\":\"r1\",\"message_id\":\"m1\",\"text\":\"done\",\"error\":\"\",\"cancelled\":false}}}"
  let assert Ok(event.RunCompleteEvent(event.RunComplete(
    "s1",
    "r1",
    "done",
    "",
    False,
  ))) = event.parse(frame)
}

pub fn run_complete_with_missing_fields_test() {
  let frame =
    "{\"type\":\"run_complete\",\"payload\":{\"type\":\"created\",\"payload\":{\"session_id\":\"s1\",\"cancelled\":true}}}"
  let assert Ok(event.RunCompleteEvent(event.RunComplete(
    session_id: "s1",
    run_id: "",
    cancelled: True,
    ..,
  ))) = event.parse(frame)
}

pub fn agent_events_are_not_read_test() {
  let frame =
    "{\"type\":\"agent_event\",\"payload\":{\"type\":\"created\",\"payload\":{\"type\":\"error\",\"session_id\":\"s1\",\"run_id\":\"r1\",\"error\":\"rate limited\"}}}"
  let assert Ok(event.Other("agent_event")) = event.parse(frame)
}

pub fn agent_other_test() {
  let frame =
    "{\"type\":\"agent_event\",\"payload\":{\"type\":\"created\",\"payload\":{\"type\":\"agent_finished\"}}}"
  let assert Ok(event.Other("agent_event")) = event.parse(frame)
}

pub fn file_test() {
  let frame =
    "{\"type\":\"file\",\"payload\":{\"type\":\"created\",\"payload\":{\"id\":\"f\",\"session_id\":\"s1\",\"path\":\"/workspace/a.go\",\"content\":\"package a\",\"version\":2}}}"
  let assert Ok(event.FileEvent(event.FileVersion(
    "s1",
    "/workspace/a.go",
    "package a",
    2,
  ))) = event.parse(frame)
}

pub fn unknown_kind_test() {
  let frame =
    "{\"type\":\"host_theme\",\"payload\":{\"type\":\"created\",\"payload\":{\"dark\":true}}}"
  let assert Ok(event.Other("host_theme")) = event.parse(frame)
}

pub fn null_op_test() {
  let frame = "{\"type\":\"client_session\",\"payload\":{\"type\":null}}"
  let assert Ok(event.Other("client_session")) = event.parse(frame)
}

pub fn sub_agent_report_test() {
  let frame =
    "{\"type\":\"message\",\"payload\":{\"type\":\"created\",\"payload\":{\"id\":\"m9\",\"role\":\"user\",\"session_id\":\"s1\",\"parts\":[{\"type\":\"sub_agent_report\",\"data\":{\"label\":\"madeline-api\",\"output\":\"found it\",\"failed\":false,\"model\":\"x\"}}]}}}"
  let assert Ok(event.MessageEvent(
    message: event.Message(
      reports: [event.SubReport("madeline-api", "found it", False)],
      ..,
    ),
    ..,
  )) = event.parse(frame)
}
