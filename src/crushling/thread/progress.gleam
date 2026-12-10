//// Showing a turn in Slack as it goes, and ending its reply.

import crushling/render
import crushling/sink.{type Sink}
import crushling/sys
import crushling/thread/subagents.{type Subagents}
import crushling/thread/turn.{type Turn}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

/// Where and for whom a turn is shown: the sink for where the work is, the
/// workspace path the agent sees, its subagents, and who the reply is for.
pub type Place {
  Place(sink: Sink, root: String, subs: Subagents, reader: String)
}

/// A patch bigger than this is not attached; Slack won't preview it, and a
/// change that size is better read in the workspace.
const max_patch_bytes = 400_000

/// Show the turn as it goes: what the agent has said, and its steps.
///
/// While dispatched subagents are still out, what the agent says is only it
/// waiting for them ("both reports will wake me"), so the reply holds its
/// steps alone; and a turn crush started to read one report, with others
/// still to come, isn't shown at all. The answer comes with the last report.
pub fn show(place: Place, current: Turn) -> Turn {
  draw(place, current, render.Live)
}

fn draw(place: Place, current: Turn, mode: render.Mode) -> Turn {
  let waiting = subagents.awaited(place.subs)
  case waiting && !turn.solicited(current) && turn.reply(current) == None {
    True -> current
    False -> draw_now(place, current, waiting, mode)
  }
}

fn draw_now(
  place: Place,
  current: Turn,
  waiting: Bool,
  mode: render.Mode,
) -> Turn {
  let text = case waiting {
    True -> ""
    False -> turn.said(current)
  }
  let steps =
    render.all_tasks(current.run, place.root, mode)
    |> turn.steps(current, _)
    |> subagents.rows(place.subs, _, mode)
  case turn.reply(current), text, steps {
    None, "", [] -> current
    shown, _, _ -> {
      let reply = case shown {
        Some(reply) -> reply
        None -> place.sink.reply(place.reader)
      }
      let title = case steps {
        [] -> ""
        _ -> render.progress_title(current.run, list.length(steps), mode)
      }
      reply.show(text, steps, title)
      turn.streaming(current, reply)
    }
  }
}

/// End an open reply with what it has, and `note`.
pub fn close(place: Place, current: Turn, note: String) -> Nil {
  case turn.reply(current) {
    Some(_) -> {
      let _ = finish(place, current, note, "")
      Nil
    }
    None -> Nil
  }
}

/// Cut the reply short mid-run, for a progress update or a move: show what
/// is pending (opening a reply if need be), end it with `note`, and carry on
/// in a new reply after it. With no reply, `note` is posted on its own.
pub fn cut(place: Place, current: Turn, note: String) -> Turn {
  let _ = finish(place, current, note, "")
  turn.cut(current)
}

/// End the turn's reply with its closing line, posted on its own when there
/// was no reply, and its footer. Returns the last message's ts, or "".
pub fn end(place: Place, current: Turn) -> String {
  let footer = turn.footer(current, sys.monotonic_ms())
  finish(place, current, turn.closing(current), footer)
}

/// Draw the reply one last time and end it with `note` and `footer`; with no
/// reply, post `note` on its own. Returns the last message's ts, or "".
fn finish(place: Place, current: Turn, note: String, footer: String) -> String {
  case turn.reply(draw(place, current, render.Final)), note {
    Some(reply), _ ->
      reply.finish(note, footer) |> list.last |> result.unwrap("")
    None, "" -> ""
    None, note -> place.sink.post(note) |> result.unwrap("")
  }
}

/// Attach the run's patch, unless it is empty or too big to be any use.
pub fn attach(sink: Sink, run_id: String, patch: String) -> Nil {
  case patch, string.byte_size(patch) > max_patch_bytes {
    "", _ -> Nil
    _, True -> sys.warn("crushling: patch too large to attach: " <> run_id)
    _, False ->
      case sink.upload(string.slice(run_id, 0, 8) <> ".diff", patch) {
        Ok(Nil) -> Nil
        Error(reason) -> sys.warn("crushling: upload failed: " <> reason)
      }
  }
}
