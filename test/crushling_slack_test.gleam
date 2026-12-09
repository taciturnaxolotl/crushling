import crushling/agents
import crushling/attachments
import crushling/commands
import crushling/crush/client
import crushling/events
import crushling/key
import crushling/launcher
import crushling/meta
import crushling/people
import crushling/registry
import crushling/registry/config as registry_config
import crushling/registry/incoming as msg
import crushling/registry/legacy
import crushling/registry/shutdown
import crushling/registry/tailnet
import crushling/registry/tailnet/card as tailnet_card
import crushling/slack/router
import crushling/slack/text as slack_text
import crushling/slack/workspace
import crushling/store
import crushling/store/schema
import crushling/store/threads
import crushling/sys
import crushling/tailscale
import crushling/thread
import crushling/venue
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/httpc
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import gleam/string
import slack_fixture
import slackline
import slackline/app
import slackline/attachment
import slackline/event
import slackline/verify

pub fn prompt_text_test() {
  let assert "fix the build" =
    slack_text.prompt_text("<@UBOT> fix the build", "UBOT")
  let assert "see https://x.dev/a?b=1&c=2 and <@U2>" =
    slack_text.prompt_text(
      "<@UBOT> see <https://x.dev/a?b=1&amp;c=2|x.dev> and <@U2>",
      "UBOT",
    )
  let assert "if a < b && c > d" =
    slack_text.prompt_text("if a &lt; b &amp;&amp; c &gt; d", "UBOT")
  let assert "mail mailto:a@b.c in <#C1|general>" =
    slack_text.prompt_text("mail <mailto:a@b.c|a@b.c> in <#C1|general>", "UBOT")
  let assert "" = slack_text.prompt_text("  <@UBOT>  ", "UBOT")
}

pub fn command_test() {
  let assert commands.StopCommand = commands.parse("!stop")
  let assert commands.StopCommand = commands.parse("Cancel")
  let assert commands.HelpCommand = commands.parse(" !help ")
  let assert commands.PauseCommand = commands.parse("!pause")
  let assert commands.ResumeCommand = commands.parse("!Resume")
  let assert commands.DoneCommand = commands.parse("!done")
  let assert commands.SideComment = commands.parse("## not for the bot")
  let assert commands.NotACommand = commands.parse("stop the server")
}

fn decode_event(raw: String) -> event.Event {
  let assert Ok(decoded) = json.parse(raw, event.event_decoder())
  decoded
}

pub fn mention_starts_a_thread_test() {
  let mention =
    decode_event(
      "{\"type\":\"app_mention\",\"user\":\"U1\",\"text\":\"<@UBOT> hi\",\"ts\":\"10.1\",\"channel\":\"C1\",\"event_ts\":\"10.1\"}",
    )
  let assert Ok(msg.Incoming(
    "C1",
    "10.1",
    "10.1",
    "U1",
    "<@UBOT> hi",
    True,
    [],
    "",
  )) = router.incoming(mention, "UBOT")

  let in_thread =
    decode_event(
      "{\"type\":\"app_mention\",\"user\":\"U1\",\"text\":\"<@UBOT> hi\",\"ts\":\"11.1\",\"thread_ts\":\"10.1\",\"channel\":\"C1\"}",
    )
  let assert Ok(msg.Incoming(thread_ts: "10.1", ts: "11.1", ..)) =
    router.incoming(in_thread, "UBOT")
}

pub fn thread_replies_route_test() {
  let reply =
    decode_event(
      "{\"type\":\"message\",\"user\":\"U1\",\"text\":\"more\",\"ts\":\"12.1\",\"thread_ts\":\"10.1\",\"channel\":\"C1\",\"channel_type\":\"channel\"}",
    )
  let assert Ok(msg.Incoming("C1", "10.1", "12.1", "U1", "more", False, [], "")) =
    router.incoming(reply, "UBOT")

  // The app_mention for the same message is the one that counts.
  let mentioning =
    decode_event(
      "{\"type\":\"message\",\"user\":\"U1\",\"text\":\"<@UBOT> more\",\"ts\":\"12.2\",\"thread_ts\":\"10.1\",\"channel\":\"C1\",\"channel_type\":\"channel\"}",
    )
  let assert Error(Nil) = router.incoming(mentioning, "UBOT")

  let top_level =
    decode_event(
      "{\"type\":\"message\",\"user\":\"U1\",\"text\":\"hello all\",\"ts\":\"13.1\",\"channel\":\"C1\",\"channel_type\":\"channel\"}",
    )
  // Routed in case it is in a code channel; the registry drops it
  // anywhere else.
  let assert Ok(msg.Incoming(thread_ts: "13.1", ts: "13.1", mention: False, ..)) =
    router.incoming(top_level, "UBOT")

  let from_bot =
    decode_event(
      "{\"type\":\"message\",\"user\":\"U9\",\"bot_id\":\"B1\",\"text\":\"echo\",\"ts\":\"14.1\",\"thread_ts\":\"10.1\",\"channel\":\"C1\",\"channel_type\":\"channel\"}",
    )
  let assert Error(Nil) = router.incoming(from_bot, "UBOT")
}

pub fn direct_messages_start_threads_test() {
  let dm =
    decode_event(
      "{\"type\":\"message\",\"user\":\"U1\",\"text\":\"hi\",\"ts\":\"20.1\",\"channel\":\"D1\",\"channel_type\":\"im\"}",
    )
  let assert Ok(msg.Incoming("D1", "20.1", "20.1", "U1", "hi", True, [], "")) =
    router.incoming(dm, "UBOT")
}

/// A message forwarded with a comment, and one with a file forwarded
/// without, as conversations.history returned them (ids replaced), with the
/// channel an event adds.
const forwarded_message =
  "{\"user\":\"U0PERSON001\",\"type\":\"message\",\"ts\":\"1796775018.569889\",\"client_msg_id\":\"759f4399-d6c4-45b5-af68-a0040d65f8a2\",\"text\":\"forward A: am i in?\",\"team\":\"T0123456789\",\"attachments\":[{\"fallback\":\"[December 8th, 2026 7:07 PM] slackline_test: slackline capture: source message with a <https://example.com/pass|link>, *bold* &amp; an <@U0PERSON001> mention\\nsecond line\",\"blocks\":[{\"type\":\"rich_text\",\"block_id\":\"gOR\",\"elements\":[{\"type\":\"rich_text_section\",\"elements\":[{\"type\":\"text\",\"text\":\"slackline capture: source message with a \"},{\"type\":\"link\",\"url\":\"https://example.com/pass\",\"text\":\"link\"},{\"type\":\"text\",\"text\":\", \"},{\"type\":\"text\",\"text\":\"bold\",\"style\":{\"bold\":true}},{\"type\":\"text\",\"text\":\" & an \"},{\"type\":\"user\",\"user_id\":\"U0PERSON001\"},{\"type\":\"text\",\"text\":\" mention\\nsecond line\"}]}]}],\"author_id\":\"U0BOTUSER01\",\"author_subname\":\"slackline_test\",\"is_msg_unfurl\":true,\"is_thread_root_unfurl\":true,\"ts\":\"1796774866.896689\",\"channel_id\":\"C0CHANNEL01\",\"channel_team\":\"T0123456789\",\"text\":\"slackline capture: source message with a <https://example.com/pass|link>, *bold* &amp; an <@U0PERSON001> mention\\nsecond line\",\"author_name\":\"slackline test\",\"author_icon\":\"https://a.slack-edge.com/80588/img/plugins/app/bot_48.png\",\"author_link\":\"https://example.slack.com/services/B0BOTID0001\",\"mrkdwn_in\":[\"text\"],\"color\":\"D0D0D0\",\"is_share\":true,\"from_url\":\"https://example.slack.com/archives/C0CHANNEL01/p1796774866896689?thread_ts=1796774866.896689&cid=C0CHANNEL01\",\"id\":1,\"footer\":\"Thread in Slack Conversation\"}],\"blocks\":[{\"type\":\"rich_text\",\"block_id\":\"MqRZo\",\"elements\":[{\"type\":\"rich_text_section\",\"elements\":[{\"type\":\"text\",\"text\":\"forward A: am i in?\"}]}]}],\"channel\":\"D1\",\"channel_type\":\"im\"}"

const forwarded_file =
  "{\"user\":\"U0PERSON001\",\"type\":\"message\",\"ts\":\"1796775096.234949\",\"client_msg_id\":\"b2b5bfe0-568b-4b23-a334-1960cbf8667a\",\"text\":\"\",\"team\":\"T0123456789\",\"attachments\":[{\"fallback\":\"[December 8th, 2026 7:07 PM] slackline_test: slackline capture: source message with a file\",\"blocks\":[{\"type\":\"rich_text\",\"block_id\":\"8Md\",\"elements\":[{\"type\":\"rich_text_section\",\"elements\":[{\"type\":\"text\",\"text\":\"slackline capture: source message with a file\"}]}]}],\"author_id\":\"U0BOTUSER01\",\"author_subname\":\"slackline_test\",\"is_msg_unfurl\":true,\"ts\":\"1796774867.631759\",\"channel_id\":\"C0CHANNEL01\",\"channel_team\":\"T0123456789\",\"text\":\"slackline capture: source message with a file\",\"author_name\":\"slackline test\",\"author_icon\":\"https://a.slack-edge.com/80588/img/plugins/app/bot_48.png\",\"author_link\":\"https://example.slack.com/services/B0BOTID0001\",\"mrkdwn_in\":[\"text\"],\"files\":[{\"id\":\"F0FILEID001\",\"created\":1796774867,\"timestamp\":1796774867,\"mimetype\":\"text/plain\",\"filetype\":\"text\",\"pretty_type\":\"Plain Text\",\"user\":\"U0BOTUSER01\",\"user_team\":\"T0123456789\",\"editable\":true,\"size\":29,\"mode\":\"snippet\",\"is_external\":false,\"external_type\":\"\",\"is_public\":true,\"public_url_shared\":false,\"display_as_bot\":false,\"username\":\"\",\"name\":\"capture.txt\",\"title\":\"capture.txt\",\"is_modified_by_ai\":false,\"url_private\":\"https://files.slack.com/files-pri/T0123456789-F0FILEID001/capture.txt\",\"url_private_download\":\"https://files.slack.com/files-pri/T0123456789-F0FILEID001/download/capture.txt\",\"permalink\":\"https://example.slack.com/files/U0BOTUSER01/F0FILEID001/capture.txt\",\"permalink_public\":\"https://slack-files.com/T0123456789-F0FILEID001-0123456789\",\"edit_link\":\"https://example.slack.com/files/U0BOTUSER01/F0FILEID001/capture.txt/edit\",\"preview\":\"hello from slackline capture\\n\",\"preview_highlight\":\"<div class=\\\"CodeMirror cm-s-default CodeMirrorServer\\\">\\n<div class=\\\"CodeMirror-code\\\">\\n<div><pre>hello from slackline capture</pre></div>\\n<div><pre></pre></div>\\n</div>\\n</div>\\n\",\"lines\":2,\"lines_more\":0,\"preview_is_truncated\":false,\"comments_count\":0,\"is_starred\":false,\"skipped_shares\":true,\"has_rich_preview\":false,\"file_access\":\"visible\"}],\"color\":\"D0D0D0\",\"is_share\":true,\"from_url\":\"https://example.slack.com/archives/C0CHANNEL01/p1796774867631759\",\"id\":1,\"footer\":\"Slack Conversation\"}],\"channel\":\"D1\",\"channel_type\":\"im\"}"

pub fn forwarded_messages_reach_the_agent_test() {
  let assert Ok(msg.Incoming(
    text: "forward A: am i in?",
    mention: True,
    files: [],
    shared:,
    ..,
  )) = router.incoming(decode_event(forwarded_message), "UBOT")
  assert shared
    == "[forwarded message from slackline test (<@U0BOTUSER01>) in <#C0CHANNEL01>: https://example.slack.com/archives/C0CHANNEL01/p1796774866896689?thread_ts=1796774866.896689&cid=C0CHANNEL01]\n> slackline capture: source message with a https://example.com/pass, *bold* & an <@U0PERSON001> mention\n> second line"

  // Nothing said, and the forwarded message's file is the message's to fetch.
  let assert Ok(msg.Incoming(
    text: "",
    files: [attachments.Attachment(id: "F0FILEID001", name: "capture.txt", ..)],
    shared:,
    ..,
  )) = router.incoming(decode_event(forwarded_file), "UBOT")
  assert shared
    == "[forwarded message from slackline test (<@U0BOTUSER01>) in <#C0CHANNEL01>: https://example.slack.com/archives/C0CHANNEL01/p1796774867631759]\n> slackline capture: source message with a file"

  // A mention of the bot inside a forwarded message isn't one of the bot.
  let quoted_mention =
    decode_event(
      "{\"type\":\"message\",\"user\":\"U1\",\"text\":\"fyi\",\"ts\":\"22.1\",\"thread_ts\":\"10.1\",\"channel\":\"C1\",\"channel_type\":\"channel\",\"attachments\":[{\"is_msg_unfurl\":true,\"is_share\":true,\"text\":\"<@UBOT> deploy it\",\"author_name\":\"mallory\"}]}",
    )
  let assert Ok(msg.Incoming(mention: False, shared:, ..)) =
    router.incoming(quoted_mention, "UBOT")
  assert shared == "[forwarded message from mallory]\n> deploy it"

  // A website's preview is no message, so it says nothing.
  let preview =
    attachment.Attachment(..attachment.new(), text: Some("a preview"))
  assert slack_text.shared(Some([preview]), "UBOT") == ""
  assert slack_text.shared_note(None, "UBOT") == ""
}

type Launch {
  Launched(String)
  Stopped(String)
}

/// The test workspace's key for a thread.
fn k(channel: String, ts: String) -> String {
  thread_key("T1", channel, ts)
}

/// A store of its own for each test.
fn fresh_store() -> store.Store {
  // In memory: a file store holds three files open, and the suite runs
  // close to the open-file limit.
  let assert Ok(key) = store.parse_key(test_key)
  let assert Ok(s) = schema.open(":memory:", key)
  s
}

const test_key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="

fn put_meta(s: store.Store, channel: String, ts: String, meta: meta.Meta) {
  let assert Ok(Nil) =
    threads.put_thread(
      s,
      threads.Thread(k(channel, ts), "T1", channel, ts, meta),
    )
  Nil
}

fn get_meta(s: store.Store, key: String) -> meta.Meta {
  let assert Ok(Some(thread)) = threads.thread(s, key)
  thread.meta
}

fn put_link(s: store.Store, channel: String, link: meta.Link) {
  let assert Ok(Nil) = threads.put_link(s, "T1", channel, link)
  Nil
}

/// A registry whose launcher always fails, so no agent is ever needed,
/// and whose Slack calls go nowhere.
fn start_registry(launches: process.Subject(Launch)) {
  start_registry_in(launches, fresh_store(), None)
}

fn start_registry_in(
  launches: process.Subject(Launch),
  store: store.Store,
  tailnet: Option(tailnet.Setup),
) {
  let fake =
    launcher.Launcher(
      launch: fn(key) {
        process.send(launches, Launched(key))
        Error("no agents in this test")
      },
      stop: fn(key) {
        process.send(launches, Stopped(key))
        Ok(Nil)
      },
      exists: fn(key) { key == k("C9", "1.0") || key == k("C7", "1.0") },
      forget: fn(_) { Ok(Nil) },
      rekey: fn(_, _) { Ok(Nil) },
      run_in_sandbox: None,
    )
  start_registry_using(fake, store, tailnet)
}

fn start_registry_using(
  fake: launcher.Launcher,
  store: store.Store,
  tailnet: Option(tailnet.Setup),
) {
  start_registry_as(fake, store, tailnet, set.new())
}

/// `stranded` are the threads whose old workspace couldn't be moved.
fn start_registry_as(
  fake: launcher.Launcher,
  store: store.Store,
  tailnet: Option(tailnet.Setup),
  stranded: set.Set(String),
) {
  let assert Ok(client) =
    slackline.new("xoxb-test")
    |> slackline.with_base_url("http://127.0.0.1:1/api")
  let assert Ok(r) =
    registry.start(registry_config.Config(
      launcher: fake,
      workspace: workspace.new(
        team: "T1",
        bot_user: "UBOT",
        client:,
        token: "xoxb-test",
      ),
      allowed: people.only(["U1"]),
      admins: set.new(),
      store:,
      stranded:,
      idle_ms: 50,
      flush_ms: 50,
      mode: client.Sysadmin,
      tailnet:,
      stop_backoff_ms: registry.default_stop_backoff_ms,
      root: "/tmp/crushling-registry-test",
      github: None,
      default_model: "prism",
    ))
  r
}

fn message(user: String, ts: String, text: String, mention: Bool) {
  registry.Received(msg.Incoming("C1", "10.1", ts, user, text, mention, [], ""))
}

pub fn registry_routing_test() {
  let launches = process.new_subject()
  let r = start_registry(launches)
  let expected = k("C1", "10.1")

  // Someone not on the allowlist can't start anything.
  process.send(r, message("U2", "10.1", "<@UBOT> hi", True))
  // A reply in a thread the bot isn't in is ignored.
  process.send(r, message("U1", "10.2", "hello", False))
  // A bare mention has no prompt, and asides and commands start nothing.
  process.send(r, message("U1", "10.3", "<@UBOT>", True))
  process.send(r, message("U1", "10.31", "<@UBOT> ## just us", True))
  process.send(r, message("U1", "10.32", "<@UBOT> !stop", True))
  let assert Error(Nil) = process.receive(launches, 100)

  process.send(r, message("U1", "10.4", "<@UBOT> do it", True))
  let assert Ok(Launched(key)) = process.receive(launches, 1000)
  let assert True = key == expected

  // The launch failed, so the thread is forgotten; a redelivery of the same
  // message is still ignored, and a new mention tries again.
  process.sleep(50)
  process.send(r, message("U1", "10.4", "<@UBOT> do it", True))
  let assert Error(Nil) = process.receive(launches, 100)
  process.send(r, message("U1", "10.5", "<@UBOT> again", True))
  let assert Ok(Launched(_)) = process.receive(launches, 1000)
  let assert Error(Nil) = process.receive(launches, 100)
  Nil
}

pub fn replies_resume_threads_from_before_a_restart_test() {
  let launches = process.new_subject()
  let r = start_registry(launches)
  // C9's thread has a workspace on disk, but this registry never saw it.
  process.send(
    r,
    registry.Received(msg.Incoming(
      "C9",
      "1.0",
      "5.0",
      "U1",
      "more",
      False,
      [],
      "",
    )),
  )
  let assert Ok(Launched(key)) = process.receive(launches, 1000)
  let assert True = key == k("C9", "1.0")
  // A reply in a thread with no workspace is still ignored.
  process.send(
    r,
    registry.Received(msg.Incoming(
      "C8",
      "1.0",
      "5.0",
      "U1",
      "more",
      False,
      [],
      "",
    )),
  )
  let assert Error(Nil) = process.receive(launches, 100)
  Nil
}

pub fn shutdown_with_nothing_running_stops_at_once_test() {
  let launches = process.new_subject()
  let r = start_registry(launches)
  let done = process.new_subject()
  process.send(r, registry.Shutdown(60_000, done))
  let assert Ok(shutdown.Clean) = process.receive(done, 1000)
}

pub fn native_stop_reaches_the_registry_test() {
  let registry = process.new_subject()
  let router =
    router.router(app.unverified(), slack_fixture.only("T1", "UBOT", registry))
  let frame =
    "{\"envelope_id\":\"e2\",\"type\":\"events_api\",\"accepts_response_payload\":false,\"retry_attempt\":0,\"retry_reason\":\"\",\"payload\":{\"token\":\"t\",\"team_id\":\"T1\",\"api_app_id\":\"A1\",\"type\":\"event_callback\",\"event_id\":\"Ev1\",\"event_time\":1,\"event\":{\"type\":\"agent_session_stopped\",\"channel\":\"C1\",\"user\":\"U1\",\"thread_ts\":\"10.1\",\"streaming_message_ts\":[],\"event_ts\":\"12.0\"}}}"
  let assert app.Send(after:, ..) = app.handle_socket(router, frame)
  after()
  let assert Ok(registry.StopRequested("C1", "10.1", "U1")) =
    process.receive(registry, 1000)
}

@external(erlang, "crushling_ffi", "mkdir_p")
fn mkdir_p(path: String) -> Result(Nil, String)

@external(erlang, "crushling_ffi", "write_private")
fn write_file(path: String, content: String) -> Result(Nil, String)

pub fn follow_mode_test() {
  let launches = process.new_subject()
  let s = fresh_store()
  // C7's thread is on disk, joined partway through: not following.
  put_meta(s, "C7", "1.0", meta.Meta(..meta.new(False), cursor: "3.0"))
  let r = start_registry_in(launches, s, None)
  let reply = fn(ts, text, mention) {
    registry.Received(msg.Incoming("C7", "1.0", ts, "U1", text, mention, [], ""))
  }
  // A plain reply is chatter for the next turn, not a prompt.
  process.send(r, reply("4.0", "just talking", False))
  let assert Error(Nil) = process.receive(launches, 100)
  // A mention is.
  process.send(r, reply("5.0", "<@UBOT> now you", True))
  let assert Ok(Launched(_)) = process.receive(launches, 1000)

  // A thread started from its first message follows every reply.
  process.send(
    r,
    registry.Received(msg.Incoming(
      "C6",
      "2.0",
      "2.0",
      "U1",
      "<@UBOT> go",
      True,
      [],
      "",
    )),
  )
  let assert Ok(Launched(key)) = process.receive(launches, 1000)
  let assert meta.Meta(follow: True, ..) = get_meta(s, key)
  // Mentioned partway into a thread: answers mentions only.
  process.send(
    r,
    registry.Received(msg.Incoming(
      "C5",
      "2.0",
      "2.5",
      "U1",
      "<@UBOT> hi",
      True,
      [],
      "",
    )),
  )
  let assert Ok(Launched(key)) = process.receive(launches, 1000)
  let assert meta.Meta(follow: False, ..) = get_meta(s, key)
  Nil
}

pub fn code_channel_messages_reach_their_thread_test() {
  let launches = process.new_subject()
  let s = fresh_store()
  // CCODE holds the work of C9's thread, which is on disk.
  put_link(
    s,
    "CCODE",
    meta.Link(origin_channel: "C9", origin_ts: "1.0", opened_ts: ""),
  )
  let r = start_registry_in(launches, s, None)
  // Top-level chatter in another channel reaches nobody.
  process.send(
    r,
    registry.Received(msg.Incoming(
      "C4",
      "8.0",
      "8.0",
      "U1",
      "hello all",
      False,
      [],
      "",
    )),
  )
  let assert Error(Nil) = process.receive(launches, 100)
  // In the code channel, an unmentioned top-level message is a prompt for
  // the thread that moved there.
  process.send(
    r,
    registry.Received(msg.Incoming(
      "CCODE",
      "9.0",
      "9.0",
      "U1",
      "now the tests",
      False,
      [],
      "",
    )),
  )
  let assert Ok(Launched(key)) = process.receive(launches, 1000)
  let assert True = key == k("C9", "1.0")
}

pub fn native_stop_in_a_code_channel_test() {
  let registry = process.new_subject()
  let router =
    router.router(app.unverified(), slack_fixture.only("T1", "UBOT", registry))
  let frame =
    "{\"envelope_id\":\"e3\",\"type\":\"events_api\",\"accepts_response_payload\":false,\"retry_attempt\":0,\"retry_reason\":\"\",\"payload\":{\"token\":\"t\",\"team_id\":\"T1\",\"api_app_id\":\"A1\",\"type\":\"event_callback\",\"event_id\":\"Ev2\",\"event_time\":1,\"event\":{\"type\":\"agent_session_stopped\",\"channel\":\"CCODE\",\"user\":\"U1\",\"streaming_message_ts\":[],\"event_ts\":\"12.0\"}}}"
  let assert app.Send(after:, ..) = app.handle_socket(router, frame)
  after()
  let assert Ok(registry.StopRequested("CCODE", "", "U1")) =
    process.receive(registry, 1000)
}

pub fn pause_and_resume_test() {
  let launches = process.new_subject()
  let s = fresh_store()
  put_meta(s, "C9", "1.0", meta.new(True))
  let r = start_registry_in(launches, s, None)
  let say = fn(ts, text, mention) {
    registry.Received(msg.Incoming("C9", "1.0", ts, "U1", text, mention, [], ""))
  }
  // Pausing a thread that is asleep only changes what it listens to.
  process.send(r, say("2.0", "!pause", False))
  process.sleep(50)
  let assert Error(Nil) = process.receive(launches, 50)
  let assert meta.Meta(paused: True, ..) = get_meta(s, k("C9", "1.0"))
  // Paused, a plain reply is chatter...
  process.send(r, say("3.0", "keep going", False))
  let assert Error(Nil) = process.receive(launches, 100)
  // ...but a mention still reaches the agent.
  process.send(r, say("4.0", "<@UBOT> one thing", True))
  let assert Ok(Launched(_)) = process.receive(launches, 1000)
  // `!resume` needs no mention.
  process.send(r, say("5.0", "!resume", False))
  process.sleep(50)
  let assert meta.Meta(paused: False, follow: True, ..) =
    get_meta(s, k("C9", "1.0"))
  process.send(r, say("6.0", "carry on", False))
  let assert Ok(Launched(_)) = process.receive(launches, 1000)
  Nil
}

pub fn paused_code_channels_need_a_mention_test() {
  let launches = process.new_subject()
  let s = fresh_store()
  put_link(
    s,
    "CPAUSE",
    meta.Link(origin_channel: "C7", origin_ts: "1.0", opened_ts: ""),
  )
  put_meta(
    s,
    "C7",
    "1.0",
    meta.Meta(
      ..meta.new(True),
      paused: True,
      venue: venue.CodeChannel("CPAUSE", "./demo"),
    ),
  )
  let r = start_registry_in(launches, s, None)
  process.send(
    r,
    registry.Received(msg.Incoming(
      "CPAUSE",
      "9.0",
      "9.0",
      "U1",
      "hey",
      False,
      [],
      "",
    )),
  )
  let assert Error(Nil) = process.receive(launches, 100)
  process.send(
    r,
    registry.Received(msg.Incoming(
      "CPAUSE",
      "9.1",
      "9.1",
      "U1",
      "<@UBOT> hey",
      True,
      [],
      "",
    )),
  )
  let assert Ok(Launched(_)) = process.receive(launches, 1000)
  Nil
}

pub fn the_seeded_request_is_not_run_twice_test() {
  let launches = process.new_subject()
  let s = fresh_store()
  // CSEED was opened at 100.0 for C9's thread.
  put_link(
    s,
    "CSEED",
    meta.Link(origin_channel: "C9", origin_ts: "1.0", opened_ts: "100.0"),
  )
  let r = start_registry_in(launches, s, None)
  let say = fn(ts, text, mention) {
    registry.Received(msg.Incoming("CSEED", ts, ts, "U1", text, mention, [], ""))
  }
  // Slack's copy of the request, mention and all.
  process.send(r, say("100.5", "<@UBOT> fix it", True))
  let assert Error(Nil) = process.receive(launches, 100)
  process.send(r, say("130.0", "and the tests", False))
  let assert Ok(Launched(key)) = process.receive(launches, 1000)
  let assert True = key == k("C9", "1.0")
}

pub fn shared_files_route_like_messages_test() {
  // A reply with an image, in a thread.
  let in_thread =
    decode_event(
      "{\"type\":\"message\",\"subtype\":\"file_share\",\"user\":\"U1\",\"text\":\"look\",\"ts\":\"15.1\",\"thread_ts\":\"10.1\",\"channel\":\"C1\",\"channel_type\":\"channel\",\"files\":[{\"id\":\"F1\",\"name\":\"image.png\",\"mimetype\":\"image/png\",\"size\":10,\"url_private\":\"https://files.slack.com/x\"}]}",
    )
  let assert Ok(msg.Incoming(
    thread_ts: "10.1",
    ts: "15.1",
    mention: False,
    files: [attachments.Attachment(name: "image.png", ..)],
    ..,
  )) = router.incoming(in_thread, "UBOT")
  // At the top of a channel, as in a code channel.
  let top =
    decode_event(
      "{\"type\":\"message\",\"subtype\":\"file_share\",\"user\":\"U1\",\"text\":\"\",\"ts\":\"16.1\",\"channel\":\"CCODE\",\"channel_type\":\"channel\",\"files\":[]}",
    )
  let assert Ok(msg.Incoming(thread_ts: "16.1", mention: False, ..)) =
    router.incoming(top, "UBOT")
}

pub fn done_archives_the_code_channel_test() {
  let launches = process.new_subject()
  let s = fresh_store()
  put_link(
    s,
    "CDONE",
    meta.Link(origin_channel: "C9", origin_ts: "1.0", opened_ts: ""),
  )
  put_meta(
    s,
    "C9",
    "1.0",
    meta.Meta(..meta.new(True), venue: venue.CodeChannel("CDONE", "./demo")),
  )
  let r = start_registry_in(launches, s, None)
  process.send(
    r,
    registry.Received(msg.Incoming(
      "CDONE",
      "50.0",
      "50.0",
      "U1",
      "!done",
      False,
      [],
      "",
    )),
  )
  process.sleep(100)
  let assert Error(Nil) = process.receive(launches, 50)
  let assert meta.Meta(venue: venue.Archived("./demo"), ..) =
    get_meta(s, k("C9", "1.0"))
  Nil
}

pub fn late_deliveries_are_not_run_again_test() {
  let launches = process.new_subject()
  let s = fresh_store()
  // The agent's last prompt was the message at 5.0, so it has read 4.0.
  put_meta(s, "C9", "1.0", meta.Meta(..meta.new(True), cursor: "5.0"))
  let r = start_registry_in(launches, s, None)
  let say = fn(ts) {
    registry.Received(msg.Incoming(
      "C9",
      "1.0",
      ts,
      "U1",
      "<@UBOT> again?",
      True,
      [],
      "",
    ))
  }
  process.send(r, say("4.0"))
  let assert Error(Nil) = process.receive(launches, 100)
  process.send(r, say("6.0"))
  let assert Ok(Launched(_)) = process.receive(launches, 1000)
  Nil
}

pub fn messages_wait_while_a_code_channel_opens_test() {
  let launches = process.new_subject()
  let r = start_registry(launches)
  let opener = k("C3", "1.0")
  process.send(r, registry.notice(opener, thread.Opening))
  // Possibly the new channel's seed: held until the thread says where it
  // went.
  process.send(
    r,
    registry.Received(msg.Incoming(
      "CNEW",
      "5.0",
      "5.0",
      "U1",
      "<@UBOT> go",
      True,
      [],
      "",
    )),
  )
  let assert Error(Nil) = process.receive(launches, 400)
  process.send(
    r,
    registry.notice(opener, thread.Moved(venue.ThreadOnly("./demo"), "")),
  )
  let assert Ok(Launched(key)) = process.receive(launches, 1000)
  let assert True = key == k("CNEW", "5.0")
}

pub fn meta_keeps_the_venue_test() {
  let assert Ok(Nil) = mkdir_p("/tmp/crushling-registry-test")
  let path = "/tmp/crushling-registry-test/venue.json"
  let venues = [
    venue.Thread,
    venue.ThreadOnly("./demo"),
    venue.CodeChannel("CCODE", "./demo"),
    venue.Archived("./demo"),
  ]
  list.each(venues, fn(venue) {
    let saved =
      meta.Meta(
        ..meta.new(True),
        cursor: "4.0",
        venue:,
        tailnet: Some(meta.Grant(
          until_ms: 1_800_000_000_000,
          card: meta.Card("C9", "2.0", "1.0"),
        )),
      )
    let assert Ok(Nil) = meta.write(path, saved)
    let assert Ok(read) = meta.read(path)
    let assert True = read == saved
  })
  // Files from before the venue kept the channel and repository instead.
  let assert Ok(Nil) =
    write_file(
      path,
      "{\"follow\":true,\"code_channel\":\"\",\"repo\":\"./old\"}",
    )
  let assert Ok(meta.Meta(venue: venue.Archived("./old"), ..)) = meta.read(path)
}

pub fn tailscale_basics_test() {
  let assert "crushling-c9-1-0" = tailscale.hostname("C9-1.0")
  let body =
    tailscale.auth_key_request(tailscale.Config(
      tailscale.ApiKey("k"),
      tag: "tag:crushling",
      tailnet: "-",
    ))
  let assert True = string.contains(body, "\"ephemeral\":true")
  let assert True = string.contains(body, "\"reusable\":false")
  let assert True = string.contains(body, "\"tags\":[\"tag:crushling\"]")
  let assert "58 minutes" = tailnet_card.remaining(3_500_000)
  let assert "1 hour" = tailnet_card.remaining(3_700_000)
  let assert "8 hours" = tailnet_card.remaining(8 * 3_600_000 - 10_000)
}

pub fn tailnet_buttons_round_trip_test() {
  let assert Ok(#(tailnet.Allow(8), "C9", "1.0")) =
    tailnet.read_button("tailnet_allow_8", "C9|1.0")
  let assert Ok(#(tailnet.Deny, "C9", "1.0")) =
    tailnet.read_button("tailnet_deny", "C9|1.0")
  let assert Ok(#(tailnet.TurnOff, "C9", "1.0")) =
    tailnet.read_button("tailnet_off", "C9|1.0")
  // Only the hours the card offers.
  let assert Error(Nil) = tailnet.read_button("tailnet_allow_99", "C9|1.0")
  let assert True = list.length(tailnet.action_ids()) == 4
}

pub fn the_sandbox_is_on_the_tailnet_only_while_wanted_test() {
  let assert tailnet.Join = tailnet.step(True, None, True)
  let assert tailnet.Stay = tailnet.step(True, Some(tailnet.Joined), True)
  // A join in flight finishes first, whatever happened meanwhile.
  let assert tailnet.Stay =
    tailnet.step(False, Some(tailnet.Joining(None)), True)
  let assert tailnet.Leave(log_out: True) =
    tailnet.step(False, Some(tailnet.Joined), True)
  // A stopped container took its node with it.
  let assert tailnet.Leave(log_out: False) =
    tailnet.step(False, Some(tailnet.Joined), False)
  let assert tailnet.Stay = tailnet.step(False, None, False)
}

pub fn tailnet_access_follows_the_buttons_test() {
  let launches = process.new_subject()
  let s = fresh_store()
  put_meta(s, "C9", "1.0", meta.new(True))
  let read = fn() { get_meta(s, k("C9", "1.0")) }
  let setup =
    tailnet.Setup(
      api: tailscale.Config(tailscale.ApiKey("k"), "tag:crushling", "-"),
      run: fn(_, _, _) { Ok("") },
    )
  let r = start_registry_in(launches, s, Some(setup))
  let card = meta.Card("C9", "2.0", "1.0")
  let press = fn(choice, user) {
    registry.Tailnet(
      k("C9", "1.0"),
      tailnet.Pressed(choice, "C9", "1.0", user, card),
    )
  }
  // Someone not on the allowlist can't allow it.
  process.send(r, press(tailnet.Allow(1), "U2"))
  process.sleep(50)
  let assert meta.Meta(tailnet: None, ..) = read()
  process.send(r, press(tailnet.Allow(1), "U1"))
  process.sleep(50)
  let assert meta.Meta(tailnet: Some(meta.Grant(until_ms:, card: saved)), ..) =
    read()
  let assert True = saved == card
  let assert True = until_ms > system_ms() + 3_500_000
  process.send(r, press(tailnet.TurnOff, "U1"))
  process.sleep(50)
  let assert meta.Meta(tailnet: None, ..) = read()
}

@external(erlang, "crushling_ffi", "system_ms")
fn system_ms() -> Int

pub fn events_arrive_over_http_test() {
  let launches = process.new_subject()
  let r = start_registry(launches)
  let secret = "test-signing-secret"
  let port = 18_000 + int.absolute_value(unique()) % 2000
  let router =
    router.router(app.new(secret), slack_fixture.only("T1", "UBOT", r))
  let assert Ok(Nil) = events.start("127.0.0.1", port, Some(router), None)
  let post = fn(body, signature) {
    let now = verify.now_seconds()
    let assert Ok(req) =
      request.to("http://127.0.0.1:" <> int.to_string(port) <> "/slack/events")
    req
    |> request.set_method(http.Post)
    |> request.set_header("content-type", "application/json")
    |> request.set_header("x-slack-request-timestamp", int.to_string(now))
    |> request.set_header("x-slack-signature", signature(secret, now, body))
    |> request.set_body(body)
    |> httpc.send
  }
  let challenge =
    "{\"type\":\"url_verification\",\"token\":\"t\",\"challenge\":\"abc123\"}"
  // Slack proves the URL is ours before it sends anything else.
  let assert Ok(response) = post(challenge, verify.sign)
  let assert 200 = response.status
  let assert True = string.contains(response.body, "abc123")
  // Anything not signed with the app's secret is turned away.
  let assert Ok(response) =
    post(challenge, fn(_, now, body) { verify.sign("someone-else", now, body) })
  let assert 401 = response.status
}

@external(erlang, "erlang", "unique_integer")
fn unique() -> Int

@external(erlang, "crushling_ffi", "file_exists")
fn file_exists(path: String) -> Bool

/// A thread from before keys carried the workspace is moved at start: its
/// row, its directory, and its container (which the launcher's `rekey`
/// removes).
pub fn threads_under_their_old_key_move_to_the_new_one_test() {
  let root = "/tmp/crushling-registry-test/migrate-" <> sys.uuid()
  let assert Ok(Nil) = mkdir_p(root <> "/C9-1.0/work")
  let s = fresh_store()
  let assert Ok(Nil) =
    threads.put_thread(
      s,
      threads.Thread(
        "C9-1.0",
        "T1",
        "C9",
        "1.0",
        meta.Meta(..meta.new(True), cursor: "2.0"),
      ),
    )
  // Another workspace's old thread isn't this one's to take.
  let assert Ok(Nil) = mkdir_p(root <> "/C5-1.0/work")
  let assert Ok(Nil) =
    threads.put_thread(
      s,
      threads.Thread("C5-1.0", "T2", "C5", "1.0", meta.new(True)),
    )
  let #(fake, launches, rekeys) = migrating_launcher(root, False)
  let assert True = set.is_empty(legacy.migrate(s, owner(fake), root, "T1"))
  let assert Ok(#("C9-1.0", "T1-C9-1.0")) = process.receive(rekeys, 100)
  let assert Error(Nil) = process.receive(rekeys, 50)
  let new = k("C9", "1.0")
  let assert "T1-C9-1.0" = new
  let assert Ok(None) = threads.thread(s, "C9-1.0")
  let assert Ok(Some(threads.Thread(team: "T1", ..))) = threads.thread(s, new)
  let assert True = file_exists(root <> "/T1-C9-1.0/work")
  let assert False = file_exists(root <> "/C9-1.0")
  let assert Ok(Some(_)) = threads.thread(s, "C5-1.0")
  let assert True = file_exists(root <> "/C5-1.0/work")
  // Only once.
  let assert True = set.is_empty(legacy.migrate(s, owner(fake), root, "T1"))
  let assert Error(Nil) = process.receive(rekeys, 50)
  let r = start_registry_using(fake, s, None)
  // A plain reply: the thread follows along, as its old meta says.
  process.send(
    r,
    registry.Received(msg.Incoming(
      "C9",
      "1.0",
      "3.0",
      "U1",
      "more",
      False,
      [],
      "",
    )),
  )
  let assert Ok(Launched(launched)) = process.receive(launches, 1000)
  let assert True = launched == new
  // A thread nobody knew under either key stays unknown.
  process.send(
    r,
    registry.Received(msg.Incoming(
      "C8",
      "1.0",
      "5.0",
      "U1",
      "hm",
      False,
      [],
      "",
    )),
  )
  let assert Error(Nil) = process.receive(launches, 100)
  process.send(
    r,
    registry.Received(msg.Incoming(
      "C5",
      "1.0",
      "6.0",
      "U1",
      "mine?",
      False,
      [],
      "",
    )),
  )
  let assert Error(Nil) = process.receive(launches, 100)
  Nil
}

/// A launcher over `root` that reports its launches and rekeys, and whose
/// rekey fails when `rekey_fails`.
fn migrating_launcher(root: String, rekey_fails: Bool) {
  let launches = process.new_subject()
  let rekeys = process.new_subject()
  let fake =
    launcher.Launcher(
      launch: fn(key) {
        process.send(launches, Launched(key))
        Error("no agents in this test")
      },
      stop: fn(_) { Ok(Nil) },
      exists: fn(key) { file_exists(root <> "/" <> key <> "/work") },
      forget: fn(_) { Ok(Nil) },
      rekey: fn(old, new) {
        process.send(rekeys, #(old, new))
        case rekey_fails {
          True -> Error("docker rm: daemon down")
          False -> launcher.move_dir(root, old, new)
        }
      },
      run_in_sandbox: None,
    )
  #(fake, launches, rekeys)
}

/// A registry over `root` started the way the self-host workspace's is:
/// after moving its old threads.
fn migrating_registry(root: String, s: store.Store, rekey_fails: Bool) {
  let #(fake, launches, rekeys) = migrating_launcher(root, rekey_fails)
  let stranded = legacy.migrate(s, owner(fake), root, "T1")
  #(start_registry_as(fake, s, None, stranded), launches, rekeys)
}

fn reply_in(channel: String, ts: String) {
  registry.Received(msg.Incoming(
    channel,
    "1.0",
    ts,
    "U1",
    "more",
    False,
    [],
    "",
  ))
}

pub fn a_registry_moves_no_old_threads_itself_test() {
  let root = "/tmp/crushling-registry-test/other-" <> sys.uuid()
  let assert Ok(Nil) = mkdir_p(root <> "/C9-1.0/work")
  let #(fake, launches, rekeys) = migrating_launcher(root, False)
  let r = start_registry_using(fake, fresh_store(), None)
  process.send(r, reply_in("C9", "3.0"))
  let assert Error(Nil) = process.receive(launches, 150)
  let assert Error(Nil) = process.receive(rekeys, 50)
  let assert True = file_exists(root <> "/C9-1.0/work")
}

pub fn a_move_cut_short_after_the_directory_finishes_test() {
  let root = "/tmp/crushling-registry-test/half-dir-" <> sys.uuid()
  // The directory moved; the row didn't.
  let assert Ok(Nil) = mkdir_p(root <> "/T1-C9-1.0/work")
  let s = fresh_store()
  let assert Ok(Nil) =
    threads.put_thread(
      s,
      threads.Thread(
        "C9-1.0",
        "T1",
        "C9",
        "1.0",
        meta.Meta(..meta.new(True), cursor: "2.0"),
      ),
    )
  let #(r, launches, rekeys) = migrating_registry(root, s, False)
  // Nothing left to rename on disk.
  let assert Error(Nil) = process.receive(rekeys, 50)
  let assert Ok(None) = threads.thread(s, "C9-1.0")
  let assert Ok(Some(threads.Thread(meta: meta.Meta(cursor: "2.0", ..), ..))) =
    threads.thread(s, "T1-C9-1.0")
  process.send(r, reply_in("C9", "3.0"))
  let assert Ok(Launched("T1-C9-1.0")) = process.receive(launches, 1000)
  Nil
}

pub fn a_move_cut_short_after_the_row_finishes_test() {
  let root = "/tmp/crushling-registry-test/half-row-" <> sys.uuid()
  // The row moved; the directory didn't.
  let assert Ok(Nil) = mkdir_p(root <> "/C9-1.0/work")
  let s = fresh_store()
  put_meta(s, "C9", "1.0", meta.new(True))
  let #(r, launches, rekeys) = migrating_registry(root, s, False)
  let assert Ok(#("C9-1.0", "T1-C9-1.0")) = process.receive(rekeys, 1000)
  let assert True = file_exists(root <> "/T1-C9-1.0/work")
  let assert False = file_exists(root <> "/C9-1.0")
  process.send(r, reply_in("C9", "3.0"))
  let assert Ok(Launched("T1-C9-1.0")) = process.receive(launches, 1000)
  Nil
}

pub fn a_failed_move_starts_nothing_test() {
  let root = "/tmp/crushling-registry-test/failed-" <> sys.uuid()
  let assert Ok(Nil) = mkdir_p(root <> "/C9-1.0/work")
  let s = fresh_store()
  let assert Ok(Nil) =
    threads.put_thread(
      s,
      threads.Thread("C9-1.0", "T1", "C9", "1.0", meta.new(True)),
    )
  let #(r, launches, rekeys) = migrating_registry(root, s, True)
  let assert Ok(_) = process.receive(rekeys, 1000)
  // No fresh thread under the new key; the old one stays as it was.
  process.send(r, reply_in("C9", "3.0"))
  let assert Error(Nil) = process.receive(launches, 150)
  let assert Ok(Some(_)) = threads.thread(s, "C9-1.0")
  let assert Ok(None) = threads.thread(s, "T1-C9-1.0")
  let assert True = file_exists(root <> "/C9-1.0/work")
  // A later message still starts nothing.
  process.send(r, reply_in("C9", "4.0"))
  let assert Error(Nil) = process.receive(launches, 150)
  // The next start tries again.
  let #(fake, _, rekeys) = migrating_launcher(root, True)
  let assert False = set.is_empty(legacy.migrate(s, owner(fake), root, "T1"))
  let assert Ok(_) = process.receive(rekeys, 1000)
  Nil
}

pub fn events_route_to_the_installation_they_were_delivered_to_test() {
  // In a Slack Connect channel, team_id is where it happened; the
  // authorization is who received it.
  let frame =
    "{\"envelope_id\":\"e9\",\"type\":\"events_api\",\"accepts_response_payload\":false,\"retry_attempt\":0,\"retry_reason\":\"\",\"payload\":{\"token\":\"t\",\"team_id\":\"TOTHER\",\"api_app_id\":\"A1\",\"type\":\"event_callback\",\"event_id\":\"Ev9\",\"event_time\":1,\"authorizations\":[{\"team_id\":\"T1\",\"user_id\":\"UBOT\",\"is_bot\":true,\"is_enterprise_install\":false}],\"event\":{\"type\":\"agent_session_stopped\",\"channel\":\"C1\",\"user\":\"U1\",\"thread_ts\":\"10.1\",\"streaming_message_ts\":[],\"event_ts\":\"12.0\"}}}"
  let registry = process.new_subject()
  let router =
    router.router(app.unverified(), slack_fixture.only("T1", "UBOT", registry))
  let assert app.Send(after:, ..) = app.handle_socket(router, frame)
  after()
  let assert Ok(registry.StopRequested("C1", "10.1", "U1")) =
    process.receive(registry, 1000)
}

fn thread_key(team: String, channel: String, ts: String) -> String {
  key.new(team, channel, ts) |> key.to_string
}

fn owner(fake: launcher.Launcher) -> agents.Agents {
  let assert Ok(owner) = agents.start(fake)
  owner
}
