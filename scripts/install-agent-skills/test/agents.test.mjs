// Offline tests for agent conversion; importing never runs the clone or CLI.
import { test } from "node:test";
import assert from "node:assert/strict";
import { convertAgent } from "../install-agent-skills.mjs";

const source = [
  "---",
  "name: code-reviewer",
  "description: Review changes",
  "---",
  "Use the code-review-and-quality skill.",
  "",
].join("\n");

test("agent definitions inherit project context and the discovered skills catalog", () => {
  const { agent } = convertAgent(source, "fallback");
  assert.equal(agent, [
    "---",
    "name: code-reviewer",
    'description: "Review changes"',
    "inheritProjectContext: true",
    "inheritSkills: true",
    "---",
    "Use the code-review-and-quality skill.",
    "",
  ].join("\n"));
});

test("skill inheritance does not change the slash-command template", () => {
  const { template } = convertAgent(source, "fallback");
  assert.equal(template, [
    "---",
    'description: "Review changes"',
    "subagent: true",
    "---",
    "Use the code-review-and-quality skill.",
    "",
  ].join("\n"));
});

test("agents without frontmatter still inherit skills and use the filename as their name", () => {
  const { agent } = convertAgent("Review the tests.\n", "test-engineer");
  assert.equal(agent, [
    "---",
    "name: test-engineer",
    "inheritProjectContext: true",
    "inheritSkills: true",
    "---",
    "Review the tests.",
    "",
  ].join("\n"));
});
