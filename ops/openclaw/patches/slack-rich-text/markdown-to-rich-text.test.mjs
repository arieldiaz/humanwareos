import assert from "node:assert/strict";
import { test } from "node:test";
import { markdownToSlackRichTextBlocks, splitSlackChannelRoot } from "./markdown-to-rich-text.mjs";

test("plain prose keeps the upstream text path", () => {
  assert.equal(markdownToSlackRichTextBlocks("Just a sentence with **bold** in it."), null);
  assert.equal(markdownToSlackRichTextBlocks(""), null);
  assert.equal(markdownToSlackRichTextBlocks(null), null);
});

test("bullets become a rich_text_list with real indent levels", () => {
  const blocks = markdownToSlackRichTextBlocks("- first\n- second\n  - nested\n- third");
  assert.equal(blocks.length, 1);
  const lists = blocks[0].elements;
  assert.deepEqual(
    lists.map((element) => [element.type, element.style, element.indent, element.elements.length]),
    [
      ["rich_text_list", "bullet", 0, 2],
      ["rich_text_list", "bullet", 1, 1],
      ["rich_text_list", "bullet", 0, 1],
    ],
  );
});

test("ordered lists are ordered, not bullets", () => {
  const [block] = markdownToSlackRichTextBlocks("1. one\n2. two");
  assert.equal(block.elements[0].style, "ordered");
  assert.equal(block.elements[0].elements.length, 2);
});

test("h1/h2 become header blocks, h3+ become bold sections", () => {
  const blocks = markdownToSlackRichTextBlocks("## Top\n\n- item\n\n### Sub\n\n- other");
  // h3 stays inside the surrounding rich_text block; only h1/h2 break it.
  assert.deepEqual(blocks.map((block) => block.type), ["header", "rich_text"]);
  assert.equal(blocks[0].text.text, "Top");
  assert.equal(blocks[0].text.emoji, true);
  const [list, subheading] = blocks[1].elements;
  assert.equal(list.type, "rich_text_list");
  assert.equal(subheading.type, "rich_text_section");
  assert.equal(subheading.elements[0].style.bold, true);
  assert.equal(subheading.elements[0].text, "Sub");
});

test("inline styles, links and emoji become structured elements", () => {
  const [block] = markdownToSlackRichTextBlocks("- **bold** and `code` and [label](https://x.com) :butterfly:");
  const elements = block.elements[0].elements[0].elements;
  assert.equal(elements[0].text, "bold");
  assert.equal(elements[0].style.bold, true);
  assert.ok(elements.some((element) => element.style?.code && element.text === "code"));
  const link = elements.find((element) => element.type === "link");
  assert.equal(link.url, "https://x.com");
  assert.equal(link.text, "label");
  assert.ok(elements.some((element) => element.type === "emoji" && element.name === "butterfly"));
});

test("slack-native tokens survive as structured elements", () => {
  const [block] = markdownToSlackRichTextBlocks("- ping <@U0BG50JV77D> in <#C0BKFAFGJ72|general> &amp; done");
  const elements = block.elements[0].elements[0].elements;
  assert.ok(elements.some((element) => element.type === "user" && element.user_id === "U0BG50JV77D"));
  assert.ok(elements.some((element) => element.type === "channel" && element.channel_id === "C0BKFAFGJ72"));
  // rich_text is raw text: mrkdwn HTML escapes must be undone.
  assert.ok(elements.some((element) => element.type === "text" && element.text.includes("& done")));
});

test("code fences and quotes keep their own primitives", () => {
  const blocks = markdownToSlackRichTextBlocks("> quoted\n\n```js\nconst a = 1;\n```");
  const types = blocks[0].elements.map((element) => element.type);
  assert.deepEqual(types, ["rich_text_quote", "rich_text_preformatted"]);
  assert.equal(blocks[0].elements[1].elements[0].text, "const a = 1;");
});

test("markdown pipe tables become aligned preformatted text", () => {
  const [block] = markdownToSlackRichTextBlocks("| Capability | State |\n|---|---|\n| [Calendar](https://example.test) | **Built** |\n| Forms | `Next` |");
  const table = block.elements[0];
  assert.equal(table.type, "rich_text_preformatted");
  assert.equal(table.elements[0].text, "Capability | State\nCalendar   | Built\nForms      | Next");
});

test("dividers split rich_text blocks", () => {
  const blocks = markdownToSlackRichTextBlocks("- a\n\n---\n\n- b");
  assert.deepEqual(blocks.map((block) => block.type), ["rich_text", "divider", "rich_text"]);
});

test("oversized input falls back to the text path", () => {
  const huge = Array.from({ length: 400 }, (_, index) => `- item ${index} ${"x".repeat(40)}`).join("\n");
  assert.equal(markdownToSlackRichTextBlocks(huge), null);
});

test("too many blocks falls back to the text path", () => {
  const many = Array.from({ length: 60 }, (_, index) => `## Heading ${index}`).join("\n\n");
  assert.equal(markdownToSlackRichTextBlocks(many), null);
});

test("a multi-line channel post splits into a one-line root and a threaded body", () => {
  assert.deepEqual(splitSlackChannelRoot("## Fix: raw JSON\n\nDetails here\n- one\n- two\n"), {
    title: "## Fix: raw JSON",
    body: "Details here\n- one\n- two",
  });
  assert.deepEqual(splitSlackChannelRoot("\n\n  Title only  \n\n"), null);
  assert.equal(splitSlackChannelRoot("One line"), null);
  assert.equal(splitSlackChannelRoot("**Fix:** short and bold"), null);
  assert.equal(splitSlackChannelRoot(""), null);
});

test("a one-line paragraph root narrows to its bold title or first sentence", () => {
  assert.deepEqual(splitSlackChannelRoot("**Passkeys rollout (Supabase Auth)** — from a voice capture. I'm opening a PR.\n\nMore."), {
    title: "Passkeys rollout (Supabase Auth)",
    body: "from a voice capture. I'm opening a PR.\n\nMore.",
  });
  const long = `Passkeys are next. ${"Detail ".repeat(30).trim()}.`;
  assert.deepEqual(splitSlackChannelRoot(long), { title: "Passkeys are next.", body: `${"Detail ".repeat(30).trim()}.` });
  assert.equal(splitSlackChannelRoot("A short root. With two sentences."), null);
});

test("a long line with no early sentence end still leaves a brief root", () => {
  const report = 'The backup to the MacBook Pro finished: the log shows "verified mirror finished" at 2026-12-10T11:05:13Z (6:05 AM ET), and the last-success marker has the same time. rsync printed some warnings.';
  assert.deepEqual(splitSlackChannelRoot(report), { title: "The backup to the MacBook Pro finished", body: report });
  const dashed = `Deploy complete — ${"detail ".repeat(30).trim()}`;
  assert.deepEqual(splitSlackChannelRoot(dashed), { title: "Deploy complete", body: dashed });

  const run = "word ".repeat(40).trim();
  const cut = splitSlackChannelRoot(run);
  assert.equal(cut.title, `${"word ".repeat(24).trim()}…`);
  assert.equal(cut.title.length, 120);
  assert.equal(cut.body, run);

  const linked = `${"word ".repeat(20)}see **the [full report](https://example.com/a/very/long/path) for more ${"word ".repeat(10)}`.trim();
  assert.equal(splitSlackChannelRoot(linked).title, `${"word ".repeat(20)}see the…`);
  assert.equal(splitSlackChannelRoot(`${run}\n\nMore.`).body, `${run}\n\nMore.`);
});
