#!/usr/bin/env node
// Convert addyosmani/agent-skills command TOMLs into Pi prompt templates.
//
// Usage:
//   node toml2pi.mjs [prompts-dir] [agents-dir] [bundle-dir]
//   prompts-dir defaults to ../../.pi/prompts (project prompts)
//   agents-dir  defaults to ../../.pi/agents (pi-subagents definitions)
//   bundle-dir  defaults to ../../.agents/skills/agent-skills (skill bundle)
//
// What it does:
//   1. Shallow-clones the source repo into /tmp/agent-skills (reused if
//      present, hard reset to origin/main each run).
//   2. Parses every commands/*.toml.
//   3. Writes <command>.md with YAML frontmatter:
//        description  -> from the TOML description
//        model        -> from the TOML model, if the source ever adds one
//      and the prompt text as the body. Pi's built-in substitution natively
//      understands $ARGUMENTS (and $@, $1..$N, ${1:-default}), so the text is
//      passed through untouched.
//   4. Converts agents/*.md subagent definitions into subagent prompt
//      templates and pi-subagents agent definitions (name + description +
//      system prompt, with project context and skill catalog inheritance).
//   5. Copies the upstream skills/ and references/ trees into the skill
//      bundle directory, preserving the source layout so a skill's relative
//      ../../references/... links resolve inside the bundle and Pi's native
//      skill discovery loads each nested SKILL.md.

import { execFileSync } from "node:child_process";
import { readdirSync, readFileSync, writeFileSync, mkdirSync, existsSync, rmSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parse } from "smol-toml";

const here = dirname(fileURLToPath(import.meta.url));
const cloneDir = "/tmp/agent-skills";
const REPO_URL = "https://github.com/addyosmani/agent-skills";

function toYamlString(s) {
  // description values are short single-line strings; double-quote and escape
  return `"${s.replace(/\\/g, "\\\\").replace(/"/g, '\\"')}"`;
}

// The source files are Claude Code subagent definitions: name/description
// frontmatter + system-prompt body.
function splitFrontmatter(text) {
  const m = text.match(/^---\n([\s\S]*?)\n---\r?\n?/);
  if (!m) return { fm: {}, body: text };
  const fm = {};
  for (const line of m[1].split("\n")) {
    const kv = line.match(/^([A-Za-z_][A-Za-z0-9_-]*):\s*(.*)$/);
    if (kv) fm[kv[1]] = kv[2];
  }
  return { fm, body: text.slice(m[0].length) };
}

// Renders both agent outputs without touching the filesystem or network.
export function convertAgent(text, fallbackName) {
  const { fm, body } = splitFrontmatter(text);
  const descLine = fm.description ? `description: ${toYamlString(fm.description)}` : null;

  const tplLines = ["---"];
  if (descLine) tplLines.push(descLine);
  tplLines.push("subagent: true", "---", body.trim(), "");

  const agentLines = ["---", `name: ${fm.name ?? fallbackName}`];
  if (descLine) agentLines.push(descLine);
  agentLines.push("inheritProjectContext: true", "inheritSkills: true", "---", body.trim(), "");

  return { template: tplLines.join("\n"), agent: agentLines.join("\n") };
}

// Copies a tree recursively, creating destination directories as needed.
function copyTree(src, dest) {
  mkdirSync(dest, { recursive: true });
  for (const entry of readdirSync(src, { withFileTypes: true })) {
    const s = join(src, entry.name);
    const d = join(dest, entry.name);
    if (entry.isDirectory()) copyTree(s, d);
    else writeFileSync(d, readFileSync(s));
  }
}

// Replaces <bundle>/skills and <bundle>/references with the upstream trees.
// Only those two generated subtrees are touched, so unrelated bundle-root
// content (e.g. hand-written skills) survives re-runs. A subtree missing from
// the source is skipped rather than deleted.
export function refreshSkillBundle(sourceDir, bundleDir) {
  mkdirSync(bundleDir, { recursive: true });
  for (const subtree of ["skills", "references"]) {
    const src = join(sourceDir, subtree);
    if (!existsSync(src)) continue;
    rmSync(join(bundleDir, subtree), { recursive: true, force: true });
    copyTree(src, join(bundleDir, subtree));
    console.log(`wrote ${resolve(join(bundleDir, subtree))}`);
  }
}

// Tests import this module for its exported helpers without triggering the
// network clone or overwriting generated output, so main() only runs when
// the file itself is the entry point.
function main() {
  const outDir = resolve(process.argv[2] ?? join(here, "..", "..", ".pi", "prompts"));
  const agentsDir = resolve(process.argv[3] ?? join(here, "..", "..", ".pi", "agents"));
  const bundleDir = resolve(process.argv[4] ?? join(here, "..", "..", ".agents", "skills", "agent-skills"));

  // 1. Clone or refresh
  if (existsSync(join(cloneDir, ".git"))) {
    execFileSync("git", ["-C", cloneDir, "fetch", "--depth", "1", "origin", "main"], { stdio: "ignore" });
    execFileSync("git", ["-C", cloneDir, "reset", "--hard", "origin/main"], { stdio: "ignore" });
  } else {
    execFileSync("git", ["clone", "--depth", "1", "--branch", "main", REPO_URL, cloneDir], { stdio: "inherit" });
  }

  // 2-3. Convert each command
  mkdirSync(outDir, { recursive: true });
  const files = readdirSync(join(cloneDir, "commands")).filter((f) => f.endsWith(".toml"));

  for (const file of files) {
    const name = file.replace(/\.toml$/, "");
    const toml = parse(readFileSync(join(cloneDir, "commands", file), "utf8"));
    if (typeof toml.prompt !== "string") {
      console.error(`skip ${file}: no prompt field`);
      continue;
    }
    const lines = ["---"];
    if (toml.description) lines.push(`description: ${toYamlString(toml.description)}`);
    if (toml.model) lines.push(`model: ${toYamlString(toml.model)}`);
    lines.push("---", toml.prompt.trim(), "");
    const out = join(outDir, `${name}.md`);
    writeFileSync(out, lines.join("\n"));
    console.log(`wrote ${resolve(out)}`);
  }

  // 4. Convert agent definitions (agents/*.md) into (a) subagent prompt
  //    templates and (b) pi-subagents agent definitions.
  //    - Templates: Pi derives the slash command from the filename, so name: is
  //      dropped; subagent: true runs the body in an isolated subagent.
  //    - Agent definitions: same frontmatter format pi-subagents uses, plus
  //      inheritProjectContext: true so children see the repo's AGENTS.md,
  //      and inheritSkills: true so they can discover the copied skill bundle.
  const agentFiles = readdirSync(join(cloneDir, "agents")).filter((f) => f.endsWith(".md"));
  mkdirSync(agentsDir, { recursive: true });
  for (const file of agentFiles) {
    const name = file.replace(/\.md$/, "");
    const converted = convertAgent(readFileSync(join(cloneDir, "agents", file), "utf8"), name);
    const tpl = join(outDir, `${name}.md`);
    writeFileSync(tpl, converted.template);

    const agent = join(agentsDir, `${name}.md`);
    writeFileSync(agent, converted.agent);

    console.log(`wrote ${resolve(tpl)} (template) and ${resolve(agent)} (agent)`);
  }

  // 5. Copy the skill bundle: upstream skills/ plus the shared references/ it
  //    links into, keeping the source-relative layout.
  refreshSkillBundle(cloneDir, bundleDir);

  console.log(`\n${files.length} command(s), ${agentFiles.length} agent(s) -> ${resolve(outDir)} + ${resolve(agentsDir)} + ${resolve(bundleDir)}`);
  console.log("Run /reload (or restart Pi) to pick up the new slash commands.");
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main();
}