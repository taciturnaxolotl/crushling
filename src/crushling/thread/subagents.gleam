//// Subagents an agent dispatches. In a code channel, each gets a thread of
//// its own: a first message in the channel that says who it is and how it
//// is doing, and in its thread a plan card of its steps and what it says
//// between them; when it finishes, its first message says how it went and
//// the parent's conversation gets its report as a collapsed box linking to
//// the thread. In a Slack thread, which can't hold threads of its own, a
//// subagent is only its row in the parent's plan card (`rows`).
////
//// Each runs in a child session, `<message id>$$<tool call id>`, whether
//// started with `agent` (the parent waits) or `agent_dispatch` (it reports
//// back later). Its session event starts tracking it and gives it a title,
//// a dispatch result gives it a name, its own messages are its progress,
//// and its own run_complete (or the parent's cancel) finishes it.

import crushling/crush/event
import crushling/render
import crushling/run.{type Run}
import crushling/sink.{type Branch, type Sink}
import crushling/sys
import crushling/thread/say
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string

pub opaque type Subagents {
  Subagents(
    /// Subagents whose session has been seen, by the tool call that started
    /// each.
    by_call: Dict(String, Sub),
    /// Names from dispatch results that came before their session did.
    named: Dict(String, String),
    /// The calls made with `agent_dispatch`: those report back later.
    dispatched: Set(String),
  )
}

type Sub {
  Sub(
    /// The tool call that started it, its key.
    key: String,
    /// The name crush gave a dispatched one, like "madeline-crush-server-api".
    label: String,
    /// What crush titled its session.
    title: String,
    run: Run,
    /// Its thread, once opened.
    thread: Option(Branch),
    plan_ts: Option(String),
    /// When it started, and when it finished, in monotonic ms.
    started_ms: Int,
    ended_ms: Option(Int),
    shown: Option(render.Plan),
    /// The ids of its messages already posted in its thread.
    posted: List(String),
    /// Set when it finishes, or is stopped with its parent.
    done: Bool,
  )
}

/// What the subagents need to know about their parent thread.
pub type Parent {
  Parent(
    session_id: String,
    sink: Sink,
    root: String,
    /// Whether subagents get threads of their own: only in a code channel.
    threads: Bool,
  )
}

pub fn new() -> Subagents {
  Subagents(by_call: dict.new(), named: dict.new(), dispatched: set.new())
}

/// Whether a dispatched subagent is still out, its report yet to come. One
/// started with `agent` is waited for within the parent's turn.
pub fn awaited(subs: Subagents) -> Bool {
  dict.values(subs.by_call) |> list.any(out(subs, _))
}

fn out(subs: Subagents, sub: Sub) -> Bool {
  !sub.done && set.contains(subs.dispatched, sub.key)
}

/// Follow an event from the server.
pub fn track(subs: Subagents, parent: Parent, event: event.Event) -> Subagents {
  case event {
    event.SessionEvent(id:, parent_session_id:, title:)
      if parent_session_id == parent.session_id && parent.session_id != ""
    ->
      case call_id(id) {
        Ok(call) ->
          upsert(subs, call, id, fn(sub) {
            case title {
              "" | "New Agent Session" -> sub
              title -> Sub(..sub, title:)
            }
          })
        Error(Nil) -> subs
      }
    event.MessageEvent(message:, ..)
      if message.session_id == parent.session_id
    -> {
      let dispatched =
        list.fold(message.tool_calls, subs.dispatched, fn(calls, call) {
          case call.name {
            "agent_dispatch" -> set.insert(calls, call.id)
            _ -> calls
          }
        })
      list.fold(
        message.tool_results,
        Subagents(..subs, dispatched:),
        fn(subs, result) {
          case result.name, started_label(result.content) {
            "agent_dispatch", Ok(label) -> {
              let subs =
                Subagents(
                  ..subs,
                  dispatched: set.insert(subs.dispatched, result.tool_call_id),
                )
              case dict.has_key(subs.by_call, result.tool_call_id) {
                True ->
                  update(subs, result.tool_call_id, fn(sub) {
                    Sub(..sub, label:)
                  })
                // Its session hasn't shown up yet: keep the name for it.
                False ->
                  Subagents(
                    ..subs,
                    named: dict.insert(subs.named, result.tool_call_id, label),
                  )
              }
            }
            _, _ -> subs
          }
        },
      )
    }
    event.MessageEvent(message: event.Message(session_id: child, ..), ..) ->
      update(subs, call_id(child) |> result.unwrap(""), fn(sub) {
        Sub(..sub, run: run.apply(sub.run, event))
      })
    event.RunCompleteEvent(done) ->
      update(subs, call_id(done.session_id) |> result.unwrap(""), fn(sub) {
        case sub.done {
          True -> sub
          False -> {
            let sub = Sub(..sub, run: run.apply(sub.run, event))
            case run.is_done(sub.run) {
              True -> finish(parent, ended(sub))
              False -> sub
            }
          }
        }
      })
    _ -> subs
  }
}

/// Bring every working subagent's thread up to date.
pub fn show(subs: Subagents, parent: Parent) -> Subagents {
  Subagents(
    ..subs,
    by_call: dict.map_values(subs.by_call, fn(_, sub) {
      case sub.done {
        True -> sub
        False -> show_sub(parent, sub)
      }
    }),
  )
}

/// When a run is cancelled, its subagents stop too: each is done, with
/// `note` posted in its thread unless it is "".
pub fn close(subs: Subagents, note: String) -> Subagents {
  Subagents(
    ..subs,
    by_call: dict.map_values(subs.by_call, fn(_, sub) {
      case sub.done {
        True -> sub
        False -> {
          case sub.thread, note {
            Some(thread), "" -> sink.working(thread.sink, False)
            Some(thread), note -> {
              let _ = thread.sink.post(note)
              sink.working(thread.sink, False)
            }
            None, _ -> Nil
          }
          let run = run.Run(..sub.run, outcome: Some(run.Cancelled))
          ended(Sub(..sub, run:))
        }
      }
    }),
  )
}

fn ended(sub: Sub) -> Sub {
  Sub(..sub, done: True, ended_ms: Some(sys.monotonic_ms()))
}

fn update(subs: Subagents, call: String, change: fn(Sub) -> Sub) -> Subagents {
  case dict.get(subs.by_call, call) {
    Ok(sub) ->
      Subagents(..subs, by_call: dict.insert(subs.by_call, call, change(sub)))
    Error(Nil) -> subs
  }
}

/// Change the subagent in session `session_id`, tracking it from now if it
/// is new.
fn upsert(
  subs: Subagents,
  call: String,
  session_id: String,
  change: fn(Sub) -> Sub,
) -> Subagents {
  let sub =
    dict.get(subs.by_call, call)
    |> result.unwrap(Sub(
      key: call,
      label: dict.get(subs.named, call) |> result.unwrap(""),
      title: "",
      run: run.new(session_id, ""),
      thread: None,
      plan_ts: None,
      started_ms: sys.monotonic_ms(),
      ended_ms: None,
      shown: None,
      posted: [],
      done: False,
    ))
  Subagents(
    ..subs,
    by_call: dict.insert(subs.by_call, call, change(sub)),
    named: dict.delete(subs.named, call),
  )
}

fn call_id(session_id: String) -> Result(String, Nil) {
  string.split_once(session_id, "$$") |> result.map(fn(pair) { pair.1 })
}

/// The label crush gave a dispatched subagent, from the tool's result:
/// `Started subagent "madeline-crush-server-api". …`
fn started_label(content: String) -> Result(String, Nil) {
  use #(_, rest) <- result.try(string.split_once(content, "Started subagent \""))
  string.split_once(rest, "\"") |> result.map(fn(pair) { pair.0 })
}

const names = [
  "Ada", "Grace", "Alan", "Edsger", "Barbara", "Margaret", "Linus", "Radia",
  "Ken", "Dennis", "Frances", "Donald", "Leslie", "Hedy", "Niklaus", "Katherine",
]

/// What to call a subagent: the first name crush gave a dispatched one
/// ("madeline-crush-server-api" is Madeline), otherwise one picked from its
/// call id so it stays the same. And what it is working on.
fn name(sub: Sub) -> #(String, String) {
  let scope = case sub.title {
    "" -> "a task"
    title -> title
  }
  case string.split_once(sub.label, "-") {
    Ok(#(first, rest)) -> #(string.capitalise(first), case sub.title {
      "" -> rest
      title -> title
    })
    Error(Nil) -> {
      let hash =
        string.to_utf_codepoints(sub.key)
        |> list.fold(0, fn(acc, cp) {
          acc * 31 + string.utf_codepoint_to_int(cp)
        })
      let index = int.absolute_value(hash) % list.length(names)
      #(list.drop(names, index) |> list.first |> result.unwrap("Ada"), scope)
    }
  }
}

/// Open the subagent's thread once it has a step to show, keep its plan
/// card current, and post what it says.
fn show_sub(parent: Parent, sub: Sub) -> Sub {
  case parent.threads {
    True -> show_thread(parent, sub)
    False -> sub
  }
}

fn show_thread(parent: Parent, sub: Sub) -> Sub {
  let plan = render.plan(sub.run, parent.root)
  let sub = case sub.thread, plan {
    None, Some(_) -> {
      let #(who, scope) = name(sub)
      let #(text, blocks) = say.subagent_card(who, scope, say.subagent_working)
      case parent.sink.branch(text, blocks, who <> ": " <> scope) {
        Ok(thread) -> {
          sink.working(thread.sink, True)
          Sub(..sub, thread: Some(thread))
        }
        Error(reason) -> {
          sys.warn("crushling: couldn't open a subagent thread: " <> reason)
          sub
        }
      }
    }
    _, _ -> sub
  }
  let sub = case sub.thread, plan, sub.plan_ts {
    Some(thread), Some(plan), Some(ts) if Some(plan) != sub.shown ->
      case thread.update_plan(ts, plan) {
        Ok(Nil) -> Sub(..sub, shown: Some(plan))
        Error(_) -> sub
      }
    Some(thread), Some(plan), None ->
      case thread.post_plan(plan) {
        Ok(ts) -> Sub(..sub, plan_ts: Some(ts), shown: Some(plan))
        Error(_) -> sub
      }
    _, _, _ -> sub
  }
  post_messages(sub)
}

/// Post what the subagent said between its tool calls, each message once
/// it is complete, so its thread reads as its working notes.
fn post_messages(sub: Sub) -> Sub {
  case sub.thread {
    None -> sub
    Some(thread) ->
      run.messages(sub.run, sub.done)
      |> list.filter(fn(message) { !list.contains(sub.posted, message.0) })
      |> list.fold(sub, fn(sub, message) {
        list.each(render.chunk(message.1, render.message_limit), fn(chunk) {
          let _ = thread.sink.post(chunk)
          Nil
        })
        Sub(..sub, posted: [message.0, ..sub.posted])
      })
  }
}

/// How a finished subagent went, in a few words: "Done · 5 steps · 1m 12s".
/// Fixed once it ends, so its row's details change only once.
fn outcome(sub: Sub) -> String {
  let end = option.lazy_unwrap(sub.ended_ms, sys.monotonic_ms)
  say.subagent_outcome(
    render.run_status(sub.run),
    sub.run.outcome == Some(run.Cancelled),
    list.length(sub.run.tools),
    end - sub.started_ms,
  )
}

/// A finished subagent's report for the parent's conversation: what it
/// said, with the error when it failed.
fn report(sub: Sub, link: String) -> say.Report {
  let #(who, scope) = name(sub)
  let said = render.reply(sub.run)
  let #(failed, body) = case sub.run.outcome {
    Some(run.Errored(error)) -> #(
      True,
      [said, "**Error:** " <> error]
        |> list.filter(fn(part) { part != "" })
        |> string.join("\n\n"),
    )
    Some(run.Cancelled) | Some(run.Lost) -> #(True, said)
    _ -> #(False, said)
  }
  say.Report(who:, scope:, failed:, status: outcome(sub), body:, link:)
}

/// A finished subagent: the rest of its work in its thread, its first
/// message updated with how it went, and its report in the parent's
/// conversation, collapsed, with a link to the thread. In a Slack thread,
/// its row in the plan card is all.
fn finish(parent: Parent, sub: Sub) -> Sub {
  case parent.threads {
    False -> sub
    True -> finish_thread(parent, sub)
  }
}

fn finish_thread(parent: Parent, sub: Sub) -> Sub {
  let streamed = run.messages(sub.run, True)
  let sub = show_thread(parent, sub)
  // Its messages are already in its thread. Only an error, or a final answer
  // that never streamed, is left to post.
  let rest = case sub.run.outcome, list.last(streamed) {
    Some(run.Errored(error)), _ -> error
    Some(run.Cancelled), _ | Some(run.Lost), _ | _, Ok(_) -> ""
    _, Error(Nil) -> render.answer(sub.run) |> string.join("\n\n")
  }
  case sub.thread {
    Some(thread) -> {
      render.chunk(rest, render.message_limit)
      |> list.filter(fn(chunk) { string.trim(chunk) != "" })
      |> list.each(fn(chunk) {
        let _ = thread.sink.post(chunk)
        Nil
      })
      sink.working(thread.sink, False)
      let report = report(sub, thread.link)
      let #(text, blocks) =
        say.subagent_card(report.who, report.scope, report.status)
      let _ = parent.sink.update_blocks(thread.root_ts, text, blocks)
      let #(text, blocks) = say.subagent_report(report)
      let _ = parent.sink.post_blocks(text, blocks)
      Nil
    }
    None -> Nil
  }
  sub
}

/// The parent's plan card rows, with each subagent's row saying who it is,
/// what it's on, and, while it works, its latest step.
/// A `Final` reply never updates again, so a subagent still out says it
/// reports back later, which isn't a failure.
pub fn rows(
  subs: Subagents,
  tasks: List(render.Task),
  mode: render.Mode,
) -> List(render.Task) {
  list.map(tasks, fn(task) {
    case dict.get(subs.by_call, task.id) {
      Error(Nil) -> task
      Ok(sub) -> {
        let #(who, scope) = name(sub)
        render.Task(
          ..task,
          title: who <> ": " <> scope,
          status: case sub.done, mode {
            False, render.Live -> render.InProgress
            False, render.Final -> render.Complete
            True, _ -> render.run_status(sub.run)
          },
          // Slack adds a streamed task's details to what it showed before
          // rather than replacing them, so they change at most once: empty
          // while it works, then how it went.
          details: case sub.done, mode {
            False, render.Live -> ""
            False, render.Final -> "Still working; reports back when done"
            True, _ -> outcome(sub)
          },
        )
      }
    }
  })
}
