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

test("copies skills/ into the bundle but never writes a bundle-root references/ tree", (t) => {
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
  // the shared references tree is not copied to the bundle root; nothing
  // referenced it, so the files appear nowhere in the bundle
  assert.ok(!existsSync(join(bundle, "references")), "no bundle-root references/ tree");
  assert.ok(!existsSync(join(bundle, "skills/alpha/references")), "unreferenced files are not inlined");
});

test("a ../../references/... link gets the file inlined and rewritten to the skill-local path", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/alpha/SKILL.md":
      "# Alpha\n\nSee [Definition of Done](../../references/definition-of-done.md) for the bar.\nAlso `../../references/definition-of-done.md#testing` here.\n",
    "references/definition-of-done.md": "distinctive shared reference content\n",
  });

  refreshSkillBundle(source, bundle);

  const skillDir = join(bundle, "skills/alpha");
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

  refreshSkillBundle(source, bundle);

  const refDir = join(bundle, "skills/alpha/references");
  assert.equal(readFileSync(join(refDir, "checklist.md"), "utf8"), "shared checklist content\n");
  // one copy serves both referrers; the deeper file links to its sibling
  const patterns = readFileSync(join(refDir, "patterns.md"), "utf8");
  assert.match(patterns, /`checklist\.md#deep`/);
  assert.doesNotMatch(patterns, /\.\.\//);
});

test("a re-run replaces generated content and removes a stale bundle-root references/ tree", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/keep/SKILL.md": "keeping me, linking `../../references/keep-reference.md`\n",
    "skills/old/SKILL.md": "removed upstream in the second run\n",
    "references/keep-reference.md": "keeping me too\n",
    "references/old-reference.md": "removed upstream in the second run\n",
  });

  refreshSkillBundle(source, bundle);
  assert.equal(readFileSync(join(bundle, "skills/keep/references/keep-reference.md"), "utf8"), "keeping me too\n");

  // Unrelated content the user or other tools put in the bundle root must
  // survive a re-run.
  const custom = join(bundle, "my-custom-skill");
  mkdirSync(join(custom, "references"), { recursive: true });
  writeFileSync(join(custom, "SKILL.md"), "custom skill\n");
  writeFileSync(join(custom, "references/custom-note.md"), "custom note\n");
  writeFileSync(join(bundle, "notes.txt"), "local notes\n");
  // A bundle-root references/ tree from an older converter version is stale.
  mkdirSync(join(bundle, "references"), { recursive: true });
  writeFileSync(join(bundle, "references/leftover.md"), "from before inlining\n");

  // Upstream changed: one skill and one shared reference removed, one added.
  rmSync(join(source, "skills/old"), { recursive: true });
  rmSync(join(source, "references/old-reference.md"));
  writeSource(source, { "skills/new/SKILL.md": "brand new skill\n" });

  refreshSkillBundle(source, bundle);

  // stale generated content is gone
  assert.ok(!readdirSync(join(bundle, "skills")).includes("old"), "skills/old was removed by the re-run");
  assert.ok(!existsSync(join(bundle, "references")), "stale bundle-root references/ was removed by the re-run");
  // new upstream content lands
  assert.equal(readFileSync(join(bundle, "skills/new/SKILL.md"), "utf8"), "brand new skill\n");
  // surviving upstream content is still there, inlined
  assert.equal(readFileSync(join(bundle, "skills/keep/SKILL.md"), "utf8"), "keeping me, linking `references/keep-reference.md`\n");
  assert.equal(readFileSync(join(bundle, "skills/keep/references/keep-reference.md"), "utf8"), "keeping me too\n");
  // unrelated bundle-root content was untouched
  assert.equal(readFileSync(join(bundle, "my-custom-skill/SKILL.md"), "utf8"), "custom skill\n");
  assert.equal(readFileSync(join(bundle, "my-custom-skill/references/custom-note.md"), "utf8"), "custom note\n");
  assert.equal(readFileSync(join(bundle, "notes.txt"), "utf8"), "local notes\n");
});

test("inlining aborts on a name collision with a skill-local file", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/alpha/SKILL.md": "# Alpha\n\nSee `../../references/checklist.md`.\n",
    "skills/alpha/references/checklist.md": "the skill's own checklist\n",
    "references/checklist.md": "the shared checklist\n",
  });

  assert.throws(() => refreshSkillBundle(source, bundle), /name collision/);
  // nothing was copied over the skill-local file
  assert.equal(
    readFileSync(join(bundle, "skills/alpha/references/checklist.md"), "utf8"),
    "the skill's own checklist\n"
  );
});

test("a link to a shared file missing upstream is left untouched", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/alpha/SKILL.md": "# Alpha\n\nSee `../../references/ghost.md`.\n",
    "references/checklist.md": "unrelated shared file\n",
  });

  refreshSkillBundle(source, bundle);

  assert.equal(
    readFileSync(join(bundle, "skills/alpha/SKILL.md"), "utf8"),
    "# Alpha\n\nSee `../../references/ghost.md`.\n",
    "the broken link is preserved as-is"
  );
  assert.ok(!existsSync(join(bundle, "skills/alpha/references")), "nothing was inlined");
});

test("reads the source tree without modifying it", (t) => {
  const { source, bundle } = freshDirs(t);
  writeSource(source, {
    "skills/alpha/SKILL.md": "# Alpha\n\nSee `../../references/definition-of-done.md`.\n",
    "references/definition-of-done.md": "# Definition of Done\n",
  });
  const before = snapshotTree(source);

  refreshSkillBundle(source, bundle);

  assert.deepEqual(snapshotTree(source), before, "the source tree is read-only input");
  assert.ok(existsSync(join(bundle, "skills/alpha/SKILL.md")), "bundle/skills was generated");
  assert.ok(
    existsSync(join(bundle, "skills/alpha/references/definition-of-done.md")),
    "the shared reference was inlined into the skill"
  );
  assert.ok(!existsSync(join(bundle, "references")), "no bundle-root references/ tree");
});
