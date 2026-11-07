// Offline tests for the skills-root output of install-agent-skills.
//
// They exercise the exported bundle-copy function directly against temp
// fixtures, so they never touch the network, the /tmp/agent-skills clone,
// or the generated output directories.
import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { refreshSkills } from "../install-agent-skills.mjs";

// Creates scratch dirs for one test: a fake upstream checkout is written
// under <temp>/source by writeSource, and the skills root lives at
// <temp>/bundle. Cleans everything up afterwards.
function freshDirs(t) {
  const root = mkdtempSync(join(tmpdir(), "install-agent-skills-bundle-"));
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

test("copies each upstream skill directly into the skills root", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/alpha/SKILL.md": "---\ndescription: Alpha skill\n---\n# Alpha\n",
    "skills/alpha/scripts/run.sh": "#!/bin/sh\necho alpha\n",
    "skills/beta/SKILL.md": "---\ndescription: Beta skill\n---\n# Beta\n",
    "skills/beta/references/notes.md": "per-skill reference note\n",
    "references/definition-of-done.md": "# Definition of Done\n",
    "references/testing-patterns.md": "# Testing Patterns\n",
  });

  refreshSkills(source, bundle);

  // skills land as <root>/<name>/ with their per-skill directory intact
  assert.equal(readFileSync(join(bundle, "alpha/SKILL.md"), "utf8"), "---\ndescription: Alpha skill\n---\n# Alpha\n");
  assert.equal(readFileSync(join(bundle, "alpha/scripts/run.sh"), "utf8"), "#!/bin/sh\necho alpha\n");
  assert.equal(readFileSync(join(bundle, "beta/SKILL.md"), "utf8"), "---\ndescription: Beta skill\n---\n# Beta\n");
  assert.equal(readFileSync(join(bundle, "beta/references/notes.md"), "utf8"), "per-skill reference note\n");
  // no intermediate skills/ wrapper and no shared tree anywhere
  assert.ok(!existsSync(join(bundle, "skills")), "no skills/ wrapper dir");
  assert.ok(!existsSync(join(bundle, "references")), "no root references/ tree");
  assert.ok(!existsSync(join(bundle, "alpha/references")), "unreferenced files are not inlined");
  // the manifest records what was generated
  assert.deepEqual(JSON.parse(readFileSync(join(bundle, ".install-agent-skills-generated.json"), "utf8")), ["alpha", "beta"]);
});

test("a ../../references/... link gets the file inlined and rewritten to the skill-local path", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/alpha/SKILL.md":
      "# Alpha\n\nSee [Definition of Done](../../references/definition-of-done.md) for the bar.\nAlso `../../references/definition-of-done.md#testing` here.\n",
    "references/definition-of-done.md": "distinctive shared reference content\n",
  });

  refreshSkills(source, bundle);

  const skillDir = join(bundle, "alpha");
  // the shared file was copied into the skill's own references/ dir
  assert.equal(
    readFileSync(join(skillDir, "references/definition-of-done.md"), "utf8"),
    "distinctive shared reference content\n"
  );
  // and every link now points at that local copy, fragment intact
  const skillText = readFileSync(join(skillDir, "SKILL.md"), "utf8");
  assert.match(skillText, /\]\(references\/definition-of-done\.md\)/);
  assert.match(skillText, /`references\/definition-of-done\.md#testing`/);
  assert.doesNotMatch(skillText, /\.\.\/references\//);
  // the copy resolves from the rewritten link
  const m = skillText.match(/\]\(([^)]+\.md)\)/);
  assert.equal(readFileSync(resolve(skillDir, m[1]), "utf8"), "distinctive shared reference content\n");
});

test("links from inside a skill's own references/ dir are inlined and rewritten too", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/alpha/SKILL.md": "# Alpha\n\nSee `../../references/checklist.md`.\n",
    "skills/alpha/references/patterns.md": "# Patterns\n\nDetails in `../../../references/checklist.md#deep`.\n",
    "references/checklist.md": "shared checklist content\n",
  });

  refreshSkills(source, bundle);

  const refDir = join(bundle, "alpha/references");
  assert.equal(readFileSync(join(refDir, "checklist.md"), "utf8"), "shared checklist content\n");
  // one copy serves both referrers; the deeper file links to its sibling
  const patterns = readFileSync(join(refDir, "patterns.md"), "utf8");
  assert.match(patterns, /`checklist\.md#deep`/);
  assert.doesNotMatch(patterns, /\.\.\//);
});

test("a re-run replaces only manifest-listed skills and drops stale generated ones", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/keep/SKILL.md": "keeping me, linking `../../references/keep-reference.md`\n",
    "skills/old/SKILL.md": "removed upstream in the second run\n",
    "references/keep-reference.md": "keeping me too\n",
    "references/old-reference.md": "removed upstream in the second run\n",
  });

  refreshSkills(source, bundle);
  assert.equal(readFileSync(join(bundle, "keep/references/keep-reference.md"), "utf8"), "keeping me too\n");

  // A hand-installed skill sharing the root must survive re-runs untouched.
  mkdirSync(join(bundle, "my-custom-skill/references"), { recursive: true });
  writeFileSync(join(bundle, "my-custom-skill/SKILL.md"), "custom skill\n");
  writeFileSync(join(bundle, "my-custom-skill/references/custom-note.md"), "custom note\n");
  writeFileSync(join(bundle, "notes.txt"), "local notes\n");
  // A custom skill is never scanned for shared-tree links, even if it has one.
  writeFileSync(join(bundle, "my-custom-skill/SKILL.md"), "custom skill\n\nsee `../../references/keep-reference.md`\n");

  // Upstream changed: one skill and one shared reference removed, one added.
  rmSync(join(source, "skills/old"), { recursive: true });
  rmSync(join(source, "references/old-reference.md"));
  writeSource(source, { "skills/new/SKILL.md": "brand new skill\n" });

  refreshSkills(source, bundle);

  // stale generated content is gone via the manifest
  assert.ok(!existsSync(join(bundle, "old")), "old was removed by the re-run");
  assert.ok(!readdirSync(bundle).includes("skills"), "no skills/ wrapper appeared");
  // new upstream content lands
  assert.equal(readFileSync(join(bundle, "new/SKILL.md"), "utf8"), "brand new skill\n");
  // surviving upstream content is still there, inlined
  assert.equal(readFileSync(join(bundle, "keep/SKILL.md"), "utf8"), "keeping me, linking `references/keep-reference.md`\n");
  assert.equal(readFileSync(join(bundle, "keep/references/keep-reference.md"), "utf8"), "keeping me too\n");
  // unrelated root content was untouched — including its shared-tree-looking link
  assert.equal(
    readFileSync(join(bundle, "my-custom-skill/SKILL.md"), "utf8"),
    "custom skill\n\nsee `../../references/keep-reference.md`\n"
  );
  assert.equal(readFileSync(join(bundle, "my-custom-skill/references/custom-note.md"), "utf8"), "custom note\n");
  assert.equal(readFileSync(join(bundle, "notes.txt"), "utf8"), "local notes\n");
});

test("a legacy .toml2pi-generated.json manifest is honored, migrated, and removed", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, { "skills/alpha/SKILL.md": "# Alpha\n" });

  // Simulate a skills root last written by the pre-rename converter.
  mkdirSync(join(bundle, "stale-skill"), { recursive: true });
  writeFileSync(join(bundle, "stale-skill/SKILL.md"), "generated by the old name\n");
  writeFileSync(join(bundle, "custom-skill-marker.txt"), "not a dir, untouched anyway\n");
  writeFileSync(join(bundle, ".toml2pi-generated.json"), JSON.stringify(["stale-skill"]));

  refreshSkills(source, bundle);

  assert.ok(!existsSync(join(bundle, "stale-skill")), "legacy-listed dir was removed");
  assert.ok(!existsSync(join(bundle, ".toml2pi-generated.json")), "legacy manifest was removed");
  assert.deepEqual(
    JSON.parse(readFileSync(join(bundle, ".install-agent-skills-generated.json"), "utf8")),
    ["alpha"]
  );
});

test("inlining aborts on a name collision with a skill-local file", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/alpha/SKILL.md": "# Alpha\n\nSee `../../references/checklist.md`.\n",
    "skills/alpha/references/checklist.md": "the skill's own checklist\n",
    "references/checklist.md": "the shared checklist\n",
  });

  assert.throws(() => refreshSkills(source, bundle), /name collision/);
  // nothing was copied over the skill-local file
  assert.equal(
    readFileSync(join(bundle, "alpha/references/checklist.md"), "utf8"),
    "the skill's own checklist\n"
  );
});

test("a link to a shared file missing upstream is left untouched", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/alpha/SKILL.md": "# Alpha\n\nSee `../../references/ghost.md`.\n",
    "references/checklist.md": "unrelated shared file\n",
  });

  refreshSkills(source, bundle);

  assert.equal(
    readFileSync(join(bundle, "alpha/SKILL.md"), "utf8"),
    "# Alpha\n\nSee `../../references/ghost.md`.\n",
    "the broken link is preserved as-is"
  );
  assert.ok(!existsSync(join(bundle, "alpha/references")), "nothing was inlined");
});

test("reads the source tree without modifying it", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/alpha/SKILL.md": "# Alpha\n\nSee `../../references/definition-of-done.md`.\n",
    "references/definition-of-done.md": "# Definition of Done\n",
  });
  const before = snapshotTree(source);

  refreshSkills(source, bundle);

  assert.deepEqual(snapshotTree(source), before, "the source tree is read-only input");
  assert.ok(existsSync(join(bundle, "alpha/SKILL.md")), "the skill was generated");
  assert.ok(
    existsSync(join(bundle, "alpha/references/definition-of-done.md")),
    "the shared reference was inlined into the skill"
  );
});
