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
//   5. Copies the upstream skills/ tree into the skill bundle directory.
//      Each skill's relative ../../references/... links into the shared
//      references/ tree are resolved: the linked file is copied into that
//      skill's own references/ dir and the link rewritten to point there,
//      so every skill in the bundle is self-contained and the bundle-root
//      references/ tree is never written.

import { execFileSync } from "node:child_process";
import { readdirSync, readFileSync, writeFileSync, mkdirSync, existsSync, rmSync } from "node:fs";
import { dirname, join, relative, resolve } from "node:path";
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

// Lists every .md file under dir, recursively.
function markdownFiles(dir) {
  const out = [];
  const walk = (d) => {
    for (const entry of readdirSync(d, { withFileTypes: true })) {
      const p = join(d, entry.name);
      if (entry.isDirectory()) walk(p);
      else if (entry.name.endsWith(".md")) out.push(p);
    }
  };
  walk(dir);
  return out;
}

// A path that climbs out of the skill via ../ into the shared references tree,
// e.g. `../../references/foo.md` or `../../../references/foo.md#section`.
// Plain `references/foo.md` links are already skill-local and never match.
const SHARED_REF_PATTERN = /(?:\.\.\/)+references\/([^)\s`'"#]+\.md)(#[\w-]+)?/g;

// Distributes the shared references/ tree: every skill that links into it via
// ../-relative paths gets its own copy under <skill>/references/, and each
// matching link is rewritten to that per-skill location. Refs nobody links to
// are dropped with the shared tree. A destination file that already exists in
// the skill is a collision: the whole run fails before anything is written.
export function inlineSharedReferences(sourceDir, bundleDir) {
  const sharedSource = join(sourceDir, "references");
  const sharedResolveBase = join(bundleDir, "references");
  const skillsRoot = join(bundleDir, "skills");
  if (!existsSync(sharedSource) || !existsSync(skillsRoot)) return;

  // Pass 1: per skill, map each needed shared file to its link occurrences.
  const plans = [];
  for (const entry of readdirSync(skillsRoot, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    const skillDir = join(skillsRoot, entry.name);
    const needed = new Map(); // basename -> Map<mdPath, Array<{from, frag}>>
    for (const md of markdownFiles(skillDir)) {
      for (const m of readFileSync(md, "utf8").matchAll(SHARED_REF_PATTERN)) {
        const [, name, frag = ""] = m;
        if (resolve(dirname(md), m[0].slice(0, -frag.length || undefined)) !== resolve(sharedResolveBase, name)) continue;
        if (!existsSync(join(sharedSource, name))) {
          console.error(`warn: ${md} links ${name}, missing from upstream references/`);
          continue;
        }
        if (!needed.has(name)) needed.set(name, new Map());
        const uses = needed.get(name);
        if (!uses.has(md)) uses.set(md, []);
        uses.get(md).push({ from: m[0], frag });
      }
    }
    if (needed.size) plans.push({ skillDir, needed });
  }

  // Pass 2: fail loudly on name collisions before copying anything.
  const collisions = [];
  for (const { skillDir, needed } of plans)
    for (const name of needed.keys())
      if (existsSync(join(skillDir, "references", name)))
        collisions.push(join(skillDir, "references", name));
  if (collisions.length)
    throw new Error(`shared reference name collision(s), aborting:\n${collisions.join("\n")}`);

  // Pass 3: copy each referenced file into the skill and rewrite the links.
  for (const { skillDir, needed } of plans) {
    for (const [name, uses] of needed) {
      const dest = join(skillDir, "references", name);
      mkdirSync(dirname(dest), { recursive: true });
      writeFileSync(dest, readFileSync(join(sharedSource, name)));
      for (const [md, occurrences] of uses) {
        let text = readFileSync(md, "utf8");
        for (const { from, frag } of occurrences)
          text = text.split(from).join(relative(dirname(md), dest) + frag);
        writeFileSync(md, text);
      }
      console.log(`inlined references/${name} -> ${join(skillDir, "references")}`);
    }
  }
}

// Replaces <bundle>/skills with the upstream tree, then inlines the shared
// references each skill links to into that skill's own references/ dir. The
// bundle-root references/ tree is removed rather than refreshed. Only these
// generated subtrees are touched, so unrelated bundle-root content (e.g.
// hand-written skills) survives re-runs.
export function refreshSkillBundle(sourceDir, bundleDir) {
  mkdirSync(bundleDir, { recursive: true });
  const src = join(sourceDir, "skills");
  if (existsSync(src)) {
    rmSync(join(bundleDir, "skills"), { recursive: true, force: true });
    copyTree(src, join(bundleDir, "skills"));
    console.log(`wrote ${resolve(join(bundleDir, "skills"))}`);
  }
  rmSync(join(bundleDir, "references"), { recursive: true, force: true });
  inlineSharedReferences(sourceDir, bundleDir);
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

  // 5. Copy the skill bundle: upstream skills/, with each skill's links into
  //    the shared references/ tree inlined into its own references/ dir.
  refreshSkillBundle(cloneDir, bundleDir);

  console.log(`\n${files.length} command(s), ${agentFiles.length} agent(s) -> ${resolve(outDir)} + ${resolve(agentsDir)} + ${resolve(bundleDir)}`);
  console.log("Run /reload (or restart Pi) to pick up the new slash commands.");
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main();
}