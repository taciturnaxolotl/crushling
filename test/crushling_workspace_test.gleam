//// Reading Slack through a workspace handle, and what the read tools make
//// of it.

import crushling/conversation
import crushling/files
import crushling/slack/workspace
import crushling/sys
import crushling/tools
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request.{type Request}
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/uri
import mist
import slackline

type Membership {
  Join
  IsMember(reply: Subject(Bool))
}

const root =
  "{\"type\":\"message\",\"user\":\"U1\",\"text\":\"claim here\",\"ts\":\"1.0\",\"thread_ts\":\"1.0\",\"reply_count\":5}"

fn reply(ts: String, extra: String) -> String {
  "{\"type\":\"message\",\"user\":\"U2\",\"text\":\"reply "
  <> ts
  <> "\",\"ts\":\""
  <> ts
  <> "\",\"thread_ts\":\"1.0\""
  <> extra
  <> "}"
}

/// A page of the thread as Slack gives it: the first message, then two
/// replies, the newest page first.
fn page(cursor: String) -> String {
  let #(replies, next) = case cursor {
    "" -> #([reply("5.0", ""), reply("6.0", "")], "c1")
    "c1" -> #([reply("3.0", ""), reply("4.0", ",\"bot_id\":\"B1\"")], "c2")
    _ -> #([reply("2.0", "")], "")
  }
  "{\"ok\":true,\"messages\":["
  <> string.join([root, ..replies], ",")
  <> "],\"has_more\":"
  <> case next {
    "" -> "false"
    _ -> "true"
  }
  <> ",\"response_metadata\":{\"next_cursor\":\""
  <> next
  <> "\"}}"
}

/// A Slack with one thread of five replies, which it shows only once the
/// bot has joined the channel, as it can when `joinable`. It says each
/// method called, with its arguments.
fn members_only_slack(
  calls: Subject(String),
  joinable: Bool,
) -> #(workspace.Workspace, process.Pid) {
  let assert Ok(membership) =
    actor.new(False)
    |> actor.on_message(fn(member, message) {
      case message {
        Join -> actor.continue(True)
        IsMember(reply) -> {
          process.send(reply, member)
          actor.continue(member)
        }
      }
    })
    |> actor.start
  let port = process.new_subject()
  let assert Ok(started) =
    mist.new(fn(req: Request(mist.Connection)) {
      let method = string.replace(req.path, "/api/", "")
      let arguments =
        mist.read_body(req, 100_000)
        |> result.map(fn(req) { req.body })
        |> result.replace_error(Nil)
        |> result.try(bit_array.to_string)
        |> result.unwrap("")
      process.send(calls, method <> "?" <> arguments)
      let cursor =
        uri.parse_query(arguments)
        |> result.try(list.key_find(_, "cursor"))
        |> result.unwrap("")
      let body = case method, process.call(membership.data, 1000, IsMember) {
        "conversations.join", _ if joinable -> {
          process.send(membership.data, Join)
          "{\"ok\":true,\"channel\":{\"id\":\"CPUB\"}}"
        }
        "conversations.join", _ -> "{\"ok\":false,\"error\":\"missing_scope\"}"
        _, True -> page(cursor)
        _, False -> "{\"ok\":false,\"error\":\"not_in_channel\"}"
      }
      response.new(200)
      |> response.set_header("content-type", "application/json")
      |> response.set_body(mist.Bytes(bytes_tree.from_string(body)))
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(p, _, _) { process.send(port, p) })
    |> mist.start
  let assert Ok(port) = process.receive(port, 2000)
  let assert Ok(client) =
    slackline.new("xoxb-test")
    |> slackline.with_base_url(
      "http://127.0.0.1:" <> int.to_string(port) <> "/api",
    )
  #(
    workspace.new(team: "T1", bot_user: "UBOT", client:, token: "xoxb-test"),
    started.pid,
  )
}

fn stop(server: process.Pid) -> Nil {
  process.unlink(server)
  process.kill(server)
}

/// The calls made so far, in order.
fn called(calls: Subject(String)) -> List(String) {
  case process.receive(calls, 0) {
    Ok(call) -> [call, ..called(calls)]
    Error(Nil) -> []
  }
}

fn ts(read: workspace.Read) -> List(String) {
  list.filter_map(read.messages, fn(message) {
    option.to_result(message.ts, Nil)
  })
}

pub fn reading_a_public_channel_joins_it_first_test() {
  let calls = process.new_subject()
  let #(slack, server) = members_only_slack(calls, True)
  let thread = conversation.from_slack("CPUB", "1.0")
  // A plain read joins nothing.
  let assert Error(_) = workspace.read(slack, thread, "", "")
  let assert [_] = called(calls)

  let assert Ok(read) = workspace.read_joining(slack, thread, "", 1)
  assert ts(read) == ["1.0", "5.0", "6.0"]
  let assert [
    "conversations.replies?" <> _,
    "conversations.join?" <> _,
    "conversations.replies?" <> _,
  ] = called(calls)
  stop(server)

  // Where the bot can't join, the agent is told what to ask for.
  let #(slack, server) = members_only_slack(process.new_subject(), False)
  let assert Error(why) = workspace.read_joining(slack, thread, "", 1)
  assert string.contains(why, "you aren't in <#CPUB> and couldn't join it")
  assert string.contains(why, "missing_scope")
  stop(server)
}

pub fn a_long_thread_is_read_a_page_at_a_time_or_whole_test() {
  let calls = process.new_subject()
  let #(slack, server) = members_only_slack(calls, True)
  let thread = conversation.from_slack("CPUB", "1.0")

  // One page is the newest replies, and says older ones exist.
  let assert Ok(newest) = workspace.read_joining(slack, thread, "", 1)
  assert newest.older
  assert ts(newest) == ["1.0", "5.0", "6.0"]

  // Every page is the whole thread, in order, its first message once.
  let assert Ok(whole) = workspace.read_joining(slack, thread, "", 25)
  assert !whole.older
  assert ts(whole) == ["1.0", "2.0", "3.0", "4.0", "5.0", "6.0"]

  // Paging back asks Slack for what came before a ts.
  let _ = called(calls)
  let assert Ok(_) = workspace.read_joining(slack, thread, "5.0", 1)
  let assert [asked] = called(calls)
  assert string.contains(asked, "latest=5.0")
  stop(server)

  // An agent reading a page is told the thread's size and how to go back.
  let assert [note, first, ..] =
    tools.transcript("UBOT", thread, newest, 2) |> string.split("\n")
  assert string.contains(note, "this thread has 5 replies")
  assert string.contains(note, "pass before: \"5.0\"")
  assert string.contains(note, "to_file: true")
  assert first == "[5.0] <@U2>: reply 5.0"
  // The whole thread needs no note, and marks what a bot said.
  let lines = tools.transcript("UBOT", thread, whole, 200) |> string.split("\n")
  assert list.length(lines) == 6
  assert list.contains(lines, "[4.0] <@U2> (bot): reply 4.0")

  // As a file it is a JSON object a line, for jq.
  let assert [first, _, _, bot, _, _] =
    tools.json_lines(whole.messages) |> string.split("\n")
  assert first
    == "{\"ts\":\"1.0\",\"user\":\"U1\",\"bot\":false,\"text\":\"claim here\",\"reply_count\":5,\"files\":[]}"
  assert string.contains(bot, "\"bot\":true")
}

pub fn a_whole_thread_is_kept_as_a_file_to_fetch_test() {
  let #(slack, server) = members_only_slack(process.new_subject(), True)
  let files_root = "/tmp/crushling-workspace-" <> sys.uuid()
  let key = "T1-CPUB-1.0"
  let thread = conversation.from_slack("CPUB", "1.0")
  let ctx =
    tools.ToolCtx(
      context: tools.Context(
        workspace: fn(_) { Ok(slack) },
        lookup: fn(_) { option.None },
        ask_tailnet: fn(_, _) { Error("no tailnet in this test") },
        features: tools.Features(tailnet: False),
        files_root:,
      ),
      key:,
      workspace: slack,
      thread: process.new_subject(),
      here: thread,
    )
  let assert Ok(arguments) = json.parse("{\"to_file\":true}", decode.dynamic)
  let assert Ok(told) = tools.reading(ctx, thread, arguments)
  stop(server)
  let assert Ok(#("kept 6 messages, oldest first, as a file: ", rest)) =
    string.split_once(told, "`crushling-fetch ")
  let assert Ok(#(id, _)) = string.split_once(rest, "`")
  let assert Ok(#(path, "slack-CPUB.jsonl")) = files.find(files_root, key, id)
  let assert Ok(kept) = sys.read_file(path)
  assert list.length(string.split(kept, "\n")) == 6
}
