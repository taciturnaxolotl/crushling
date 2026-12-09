//// Reading Slack through a workspace handle.

import crushling/conversation
import crushling/slack/workspace
import gleam/bytes_tree
import gleam/erlang/process.{type Subject}
import gleam/http/request.{type Request}
import gleam/http/response
import gleam/int
import gleam/option.{Some}
import gleam/otp/actor
import gleam/string
import mist
import slackline

type Membership {
  Join
  IsMember(reply: Subject(Bool))
}

/// A Slack that refuses to show a channel's messages until the bot has
/// joined it, which it can when `joinable`, and says each method called.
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
      process.send(calls, method)
      let body = case method, process.call(membership.data, 1000, IsMember) {
        "conversations.join", _ if joinable -> {
          process.send(membership.data, Join)
          "{\"ok\":true,\"channel\":{\"id\":\"CPUB\"}}"
        }
        "conversations.join", _ -> "{\"ok\":false,\"error\":\"missing_scope\"}"
        _, True ->
          "{\"ok\":true,\"messages\":[{\"type\":\"message\",\"user\":\"U2\",\"text\":\"claimed\",\"ts\":\"5.0\"}]}"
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

pub fn reading_a_public_channel_joins_it_first_test() {
  let calls = process.new_subject()
  let #(slack, server) = members_only_slack(calls, True)
  let thread = conversation.from_slack("CPUB", "1.0")
  // A plain read joins nothing.
  let assert Error(_) = workspace.read(slack, thread, "", "")
  let assert Ok("conversations.replies") = process.receive(calls, 0)
  let assert Error(Nil) = process.receive(calls, 0)

  let assert Ok([message]) = workspace.read_joining(slack, thread)
  assert message.text == Some("claimed")
  let assert Ok("conversations.replies") = process.receive(calls, 0)
  let assert Ok("conversations.join") = process.receive(calls, 0)
  let assert Ok("conversations.replies") = process.receive(calls, 0)
  process.unlink(server)
  process.kill(server)

  // Where the bot can't join, the agent is told what to ask for.
  let #(slack, server) = members_only_slack(process.new_subject(), False)
  let assert Error(why) = workspace.read_joining(slack, thread)
  assert string.contains(why, "you aren't in <#CPUB> and couldn't join it")
  assert string.contains(why, "missing_scope")
  process.unlink(server)
  process.kill(server)
}
