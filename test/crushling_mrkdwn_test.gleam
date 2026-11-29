import crushling/slack/mrkdwn

pub fn headings_lists_bold_and_links_test() {
  let assert "*Findings*\n• *Client ID*: <https://x.dev/a|the CLI's>\n  • `**kept**`" =
    mrkdwn.from_markdown(
      "## Findings\n- **Client ID**: [the CLI's](https://x.dev/a)\n  * `**kept**`",
    )
  let assert "#hashtag and [brackets] (x)" =
    mrkdwn.from_markdown("#hashtag and [brackets] (x)")
}

pub fn text_is_escaped_so_nobody_is_pinged_test() {
  let assert "&lt;!channel&gt; and &lt;@U123&gt;, a &amp; b, `Vec<T>`" =
    mrkdwn.from_markdown("<!channel> and <@U123>, a & b, `Vec<T>`")
  // Escaped inside a link too.
  let assert "<https://x.dev/?a=1&amp;b=2|a &lt;b&gt;>" =
    mrkdwn.from_markdown("[a <b>](https://x.dev/?a=1&b=2)")
}

pub fn code_blocks_are_left_alone_test() {
  let assert "```\n# not a heading\n<!here>\n```\n*after*" =
    mrkdwn.from_markdown("```\n# not a heading\n<!here>\n```\n**after**")
  // A one-line fence is not the start of a block.
  let assert "```npm test```\n*bold*" =
    mrkdwn.from_markdown("```npm test```\n**bold**")
  let assert "```gleam\nlet x = 1\n```" =
    mrkdwn.from_markdown("```gleam\nlet x = 1\n```")
}

pub fn emphasis_test() {
  let assert "_italic_, *bold*, ~gone~, 2 * 3 * 4" =
    mrkdwn.from_markdown("*italic*, **bold**, ~~gone~~, 2 * 3 * 4")
  // A heading is bold as a whole, with no stars of its own inside.
  let assert "*A big deal*" = mrkdwn.from_markdown("# A **big** deal")
}

pub fn links_with_parentheses_and_bars_test() {
  let assert "<https://en.wikipedia.org/wiki/Foo_(bar)|Foo>" =
    mrkdwn.from_markdown("[Foo](https://en.wikipedia.org/wiki/Foo_(bar))")
  let assert "<https://x.dev|a/b>" =
    mrkdwn.from_markdown("[a|b](https://x.dev)")
}
