// Offline tests for the skill-bundle output of toml2pi.
//
// They exercise the exported bundle-copy function directly against temp
// fixtures, so they never touch the network, the /tmp/agent-skills clone,
// or the generated output directories.
import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { refreshSkillBundle } from "../toml2pi.mjs";

// Creates scratch dirs for one test: a fake upstream checkout is written
// under <temp>/source by writeSource, and the bundle root lives at
// <temp>/bundle. Cleans everything up afterwards.
function freshDirs(t) {
  const root = mkdtempSync(join(tmpdir(), "toml2pi-bundle-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  return { source: join(root, "source"), bundle: join(root, "bundle") };
}

// Populates the fake upstream checkout from { "path/relative/source-root": content }.
function writeSource(source, files) {
  for (const [rel, content] of Object.entries(files)) {
    const p = join(source, rel);
    mkdirSync(dirname(p), { recursive: true });
    writeFileSync(p, content);
  }
}

// Snapshot of a tree as { "relative/path": content } plus file counts, used
// to prove a directory was (or was not) modified.
function snapshotTree(root) {
  const files = {};
  const walk = (dir, prefix = "") => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      const rel = prefix ? `${prefix}/${entry.name}` : entry.name;
      if (entry.isDirectory()) walk(join(dir, entry.name), rel);
      else files[rel] = readFileSync(join(dir, entry.name), "utf8");
    }
  };
  walk(root);
  return files;
}

test("copies skills/ and references/ into nested bundle paths with content intact", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/alpha/SKILL.md": "---\ndescription: Alpha skill\n---\n# Alpha\n",
    "skills/alpha/scripts/run.sh": "#!/bin/sh\necho alpha\n",
    "skills/beta/SKILL.md": "---\ndescription: Beta skill\n---\n# Beta\n",
    "skills/beta/references/notes.md": "per-skill reference note\n",
    "references/definition-of-done.md": "# Definition of Done\n",
    "references/testing-patterns.md": "# Testing Patterns\n",
  });

  refreshSkillBundle(source, bundle);

  // skills keep their per-skill directory, including supporting files
  assert.equal(readFileSync(join(bundle, "skills/alpha/SKILL.md"), "utf8"), "---\ndescription: Alpha skill\n---\n# Alpha\n");
  assert.equal(readFileSync(join(bundle, "skills/alpha/scripts/run.sh"), "utf8"), "#!/bin/sh\necho alpha\n");
  assert.equal(readFileSync(join(bundle, "skills/beta/SKILL.md"), "utf8"), "---\ndescription: Beta skill\n---\n# Beta\n");
  assert.equal(readFileSync(join(bundle, "skills/beta/references/notes.md"), "utf8"), "per-skill reference note\n");
  // the shared references tree lands beside skills/, not inside it
  assert.equal(readFileSync(join(bundle, "references/definition-of-done.md"), "utf8"), "# Definition of Done\n");
  assert.equal(readFileSync(join(bundle, "references/testing-patterns.md"), "utf8"), "# Testing Patterns\n");
});

test("a ../../references/... link from a generated skill resolves to the shared copy", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/alpha/SKILL.md":
      "# Alpha\n\nSee [Definition of Done](../../references/definition-of-done.md) for the bar.\n",
    "references/definition-of-done.md": "distinctive shared reference content\n",
  });

  refreshSkillBundle(source, bundle);

  // The skill body is passed through untouched, so the link it carries is
  // still repo-root-relative. It must resolve from the skill's new location
  // to the shared copy the converter placed beside it.
  const skillPath = join(bundle, "skills/alpha/SKILL.md");
  const skillText = readFileSync(skillPath, "utf8");
  const m = skillText.match(/\]\(\.\.\/\.\.\/references\/([^)]+)\)/);
  assert.ok(m, "the skill keeps its ../../references/ link");
  const target = resolve(dirname(skillPath), `../../references/${m[1]}`);
  assert.ok(target.startsWith(bundle), `the link stays inside the bundle: ${target}`);
  assert.equal(readFileSync(target, "utf8"), "distinctive shared reference content\n");
});

test("a re-run replaces only the generated subtrees and drops stale upstream files", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/keep/SKILL.md": "keeping me\n",
    "skills/old/SKILL.md": "removed upstream in the second run\n",
    "references/keep-reference.md": "keeping me too\n",
    "references/old-reference.md": "removed upstream in the second run\n",
  });

  refreshSkillBundle(source, bundle);

  // Unrelated content the user or other tools put in the bundle root must
  // survive a re-run.
  const custom = join(bundle, "my-custom-skill");
  mkdirSync(join(custom, "references"), { recursive: true });
  writeFileSync(join(custom, "SKILL.md"), "custom skill\n");
  writeFileSync(join(custom, "references/custom-note.md"), "custom note\n");
  writeFileSync(join(bundle, "notes.txt"), "local notes\n");

  // Upstream changed: one skill and one shared reference removed, one added.
  rmSync(join(source, "skills/old"), { recursive: true });
  rmSync(join(source, "references/old-reference.md"));
  writeSource(source, { "skills/new/SKILL.md": "brand new skill\n" });

  refreshSkillBundle(source, bundle);

  // stale generated content is gone
  assert.ok(!readdirSync(join(bundle, "skills")).includes("old"), "skills/old was removed by the re-run");
  assert.ok(!readdirSync(join(bundle, "references")).includes("old-reference.md"), "references/old-reference.md was removed by the re-run");
  // new upstream content lands
  assert.equal(readFileSync(join(bundle, "skills/new/SKILL.md"), "utf8"), "brand new skill\n");
  // surviving upstream content is still there
  assert.equal(readFileSync(join(bundle, "skills/keep/SKILL.md"), "utf8"), "keeping me\n");
  assert.equal(readFileSync(join(bundle, "references/keep-reference.md"), "utf8"), "keeping me too\n");
  // unrelated bundle-root content was untouched
  assert.equal(readFileSync(join(bundle, "my-custom-skill/SKILL.md"), "utf8"), "custom skill\n");
  assert.equal(readFileSync(join(bundle, "my-custom-skill/references/custom-note.md"), "utf8"), "custom note\n");
  assert.equal(readFileSync(join(bundle, "notes.txt"), "utf8"), "local notes\n");
});

test("reads the source tree without modifying it", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/alpha/SKILL.md": "# Alpha\n",
    "references/definition-of-done.md": "# Definition of Done\n",
  });
  const before = snapshotTree(source);

  refreshSkillBundle(source, bundle);

  assert.deepEqual(snapshotTree(source), before, "the source tree is read-only input");
  assert.ok(existsSync(join(bundle, "skills/alpha/SKILL.md")), "bundle/skills was generated");
  assert.ok(existsSync(join(bundle, "references/definition-of-done.md")), "bundle/references was generated");
});