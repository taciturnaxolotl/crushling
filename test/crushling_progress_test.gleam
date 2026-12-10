import crushling/conversation
import crushling/crush/event
import crushling/render
import crushling/run
import crushling/sink
import crushling/thread/progress
import crushling/thread/subagents
import crushling/thread/turn
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub type Seen {
  Opened
  Shown(text: String, tasks: List(render.Task), title: String)
  Finished(note: String)
  Posted(text: String)
  Blocks(text: String, shown: String)
}

fn fake_sink(seen: Subject(Seen), branch: Bool) -> sink.Sink {
  let post = fn(text) {
    process.send(seen, Posted(text))
    Ok("ts")
  }
  sink.Sink(
    conversation: conversation.Conversation("C", Some("1.0")),
    post:,
    post_blocks: fn(text, blocks) {
      process.send(seen, Blocks(text, string.inspect(blocks)))
      Ok("ts")
    },
    update_blocks: fn(_, _, _) { Ok(Nil) },
    delete: fn(_) { Ok(Nil) },
    reply: fn(_) {
      process.send(seen, Opened)
      sink.Reply(
        show: fn(text, tasks, title) {
          process.send(seen, Shown(text, tasks, title))
        },
        finish: fn(note, _footer) {
          process.send(seen, Finished(note))
          ["r"]
        },
      )
    },
    upload: fn(_, _) { Ok(Nil) },
    branch: fn(_, _, _) {
      case branch {
        False -> Error("no")
        True ->
          Ok(
            sink.Branch(
              sink: fake_sink(seen, False),
              link: "https://slack.com/t",
              root_ts: "root",
              post_plan: fn(_) { Ok("plan") },
              update_plan: fn(_, _) { Ok(Nil) },
            ),
          )
      }
    },
    session: None,
    code_view: None,
    open_code_channel: None,
  )
}

/// Everything seen so far, oldest first.
fn drain(seen: Subject(Seen), acc: List(Seen)) -> List(Seen) {
  case process.receive(seen, 0) {
    Ok(one) -> drain(seen, [one, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}

fn says(id: String, text: String, calls: List(event.ToolCall)) -> event.Event {
  event.MessageEvent(
    "updated",
    event.Message(id, "s1", event.Assistant, text, calls, [], [], ""),
  )
}

fn result(call: String) -> event.Event {
  event.MessageEvent(
    "created",
    event.Message(
      "t" <> call,
      "s1",
      event.Tool,
      "",
      [],
      [event.ToolResult(call, "bash", "ok", False)],
      [],
      "",
    ),
  )
}

fn bash(id: String) -> event.ToolCall {
  event.ToolCall(id, "bash", "{\"command\":\"make " <> id <> "\"}")
}

fn post_message(id: String) -> event.ToolCall {
  event.ToolCall(id, "slack_post_message", "{\"text\":\"update\"}")
}

fn asked() -> turn.Turn {
  turn.asked(run.new("s1", "r1"), "U1", None, 0, 0, 0)
}

fn feed(t: turn.Turn, events: List(event.Event)) -> turn.Turn {
  list.fold(events, t, fn(t, e) { turn.observe(t, e, 1) })
}

fn place(seen: Subject(Seen), subs: subagents.Subagents) -> progress.Place {
  progress.Place(fake_sink(seen, False), "/w", subs, "U1")
}

/// A progress update ends the reply before it with every row settled, and
/// the next reply shows only the steps after it.
pub fn a_cut_settles_running_rows_test() {
  let seen = process.new_subject()
  let place = place(seen, subagents.new())
  let t =
    asked()
    |> feed([says("m1", "On it.", [bash("c1"), post_message("c2")])])
    |> progress.show(place, _)
  let t = progress.cut(place, t, "")
  let assert [
    Opened,
    Shown(_, [render.Task(status: render.InProgress, ..), _], _),
    Shown(_, closed, title),
    Finished(""),
  ] = drain(seen, [])
  let assert True =
    list.all(closed, fn(task) { task.status == render.Complete })
  let assert "Continued below · 2 steps" = title
  // The next reply carries on with what comes after.
  let t =
    feed(t, [result("c1"), result("c2"), says("m2", "", [bash("c3")])])
    |> progress.show(place, _)
  let assert [Opened, Shown(_, [render.Task(id: "c3", ..)], _)] =
    drain(seen, [])
  let _ = progress.end(place, feed(t, [result("c3"), done()]))
  let assert [Shown(_, [render.Task(id: "c3", ..)], "Done · 1 step"), _] =
    drain(seen, [])
}

fn done() -> event.Event {
  event.RunCompleteEvent(event.RunComplete("s1", "r1", "", "", False))
}

/// A progress update before anything was shown still puts what came before
/// it above it.
pub fn a_cut_before_any_flush_shows_what_is_pending_test() {
  let seen = process.new_subject()
  let place = place(seen, subagents.new())
  let t =
    asked()
    |> feed([
      says("m0", "Found the bug.", []),
      says("m1", "", [post_message("c1")]),
    ])
  let t = progress.cut(place, t, "")
  let assert [Opened, Shown("Found the bug.", [_], _), Finished("")] =
    drain(seen, [])
  // Nothing of it is shown again.
  let _ = progress.end(place, feed(t, [result("c1"), done()]))
  let assert [] =
    drain(seen, [])
    |> list.filter(fn(s) {
      case s {
        Shown(text:, ..) -> string.contains(text, "Found the bug.")
        _ -> False
      }
    })
}

/// A cut with no reply and nothing to show still says its note.
pub fn a_cut_with_nothing_shown_posts_the_note_test() {
  let seen = process.new_subject()
  let _ = progress.cut(place(seen, subagents.new()), asked(), "_Moved._")
  let assert [Posted("_Moved._")] = drain(seen, [])
}

fn parent(seen: Subject(Seen), threads: Bool) -> subagents.Parent {
  subagents.Parent(
    session_id: "s1",
    sink: fake_sink(seen, threads),
    root: "/w",
    threads:,
  )
}

fn dispatched(subs: subagents.Subagents, parent) -> subagents.Subagents {
  [
    says("m1", "", [event.ToolCall("d1", "agent_dispatch", "{}")]),
    event.SessionEvent("m1$$d1", "s1", "Look around"),
  ]
  |> list.fold(subs, fn(subs, e) { subagents.track(subs, parent, e) })
}

/// Only a dispatched subagent with a session, not yet done, is awaited; a
/// cancelled one no longer hides what the agent says.
pub fn a_cancelled_subagent_is_not_awaited_test() {
  let seen = process.new_subject()
  let parent = parent(seen, False)
  let subs = dispatched(subagents.new(), parent)
  let assert True = subagents.awaited(subs)
  let t =
    asked() |> feed([says("m2", "Waiting.", []), says("m3", "", [bash("c1")])])
  let _ = progress.show(place(seen, subs), t)
  let assert [Opened, Shown("", _, _)] = drain(seen, [])
  let subs = subagents.close(subs, "")
  let assert False = subagents.awaited(subs)
  let _ = progress.show(place(seen, subs), t)
  let assert [Opened, Shown("Waiting.", _, _)] = drain(seen, [])
}

/// A blocking subagent is waited for within the turn, and a name from a
/// dispatch result with no session yet isn't one still out.
pub fn only_dispatched_sessions_are_awaited_test() {
  let seen = process.new_subject()
  let parent = parent(seen, False)
  let blocking =
    [
      says("m1", "", [event.ToolCall("a1", "agent", "{}")]),
      event.SessionEvent("m1$$a1", "s1", "Blocking"),
    ]
    |> list.fold(subagents.new(), fn(subs, e) {
      subagents.track(subs, parent, e)
    })
  let assert False = subagents.awaited(blocking)
  let named =
    subagents.track(
      subagents.new(),
      parent,
      event.MessageEvent(
        "created",
        event.Message(
          "t1",
          "s1",
          event.Tool,
          "",
          [],
          [
            event.ToolResult(
              "d9",
              "agent_dispatch",
              "Started subagent \"ada-x\". ok",
              False,
            ),
          ],
          [],
          "",
        ),
      ),
    )
  let assert False = subagents.awaited(named)
  // The name waits for its session.
  let named =
    subagents.track(named, parent, event.SessionEvent("m1$$d9", "s1", ""))
  let assert True = subagents.awaited(named)
  let assert [render.Task(title: "Ada: x", ..)] =
    subagents.rows(
      named,
      [render.Task("d9", "Running a sub-agent", render.InProgress, "", "", [])],
      render.Live,
    )
}

/// A closed reply says a subagent still out reports back later.
pub fn a_final_reply_says_a_subagent_reports_back_test() {
  let seen = process.new_subject()
  let subs = dispatched(subagents.new(), parent(seen, False))
  let task =
    render.Task("d1", "Running a sub-agent", render.InProgress, "", "", [])
  let assert [render.Task(status: render.InProgress, details: "", ..)] =
    subagents.rows(subs, [task], render.Live)
  let assert [
    render.Task(
      status: render.Complete,
      details: "Still working; reports back when done",
      ..,
    ),
  ] = subagents.rows(subs, [task], render.Final)
}

/// A subagent that failed after saying something reports both.
pub fn a_failed_subagent_reports_its_error_test() {
  let seen = process.new_subject()
  let parent = parent(seen, True)
  let child = fn(id, text, calls) {
    event.MessageEvent(
      "updated",
      event.Message(id, "m1$$d1", event.Assistant, text, calls, [], [], ""),
    )
  }
  let _ =
    dispatched(subagents.new(), parent)
    |> subagents.track(parent, child("c1", "", [bash("x1")]))
    |> subagents.show(parent)
    |> subagents.track(parent, child("c2", "Found half of it.", []))
    |> subagents.track(
      parent,
      event.RunCompleteEvent(event.RunComplete(
        "m1$$d1",
        "",
        "",
        "rate limited",
        False,
      )),
    )
  let assert Ok(Blocks(text, shown)) =
    drain(seen, [])
    |> list.filter(fn(s) {
      case s {
        Blocks(..) -> True
        _ -> False
      }
    })
    |> list.last
  let assert True = string.contains(text, "stopped")
  let assert True = string.contains(shown, "Found half of it.")
  let assert True = string.contains(shown, "rate limited")
}

/// Only the end of a turn gets a footer; a reply cut short mid-run has none.
pub fn only_the_end_of_a_turn_has_a_footer_test() {
  let footers = process.new_subject()
  let base = fake_sink(process.new_subject(), False)
  let recording =
    sink.Sink(..base, reply: fn(_) {
      sink.Reply(show: fn(_, _, _) { Nil }, finish: fn(_, footer) {
        process.send(footers, footer)
        ["r"]
      })
    })
  let place = progress.Place(recording, "/w", subagents.new(), "U1")
  let t =
    progress.show(place, feed(asked(), [says("m1", "On it.", [bash("c1")])]))
  let t = progress.cut(place, t, "")
  let assert Ok("") = process.receive(footers, 0)
  let t = feed(t, [result("c1"), says("m2", "Done.", [bash("c2")])])
  let _ = progress.end(place, progress.show(place, t))
  let assert Ok(footer) = process.receive(footers, 0)
  // No model was named, so the footer is the time since the prompt.
  assert string.ends_with(footer, "s") && footer != ""
}
