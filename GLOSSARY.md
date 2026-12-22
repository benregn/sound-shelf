# Glossary

The established vocabulary of the backend's owned storage, in the storage
module's own documentation voice. The terms are defined where they are
used — `SoundShelf.Storage`'s moduledoc, struct docs and operation docs —
and collected here so the chapters of one book's lifecycle share one
language.

## Lifecycle

**reservation** — the private audiobook directory beneath the storage
root, derived from the book's author and title, reserved before a source
format is known. References contain only server-generated identity and
relative paths; they are resolved against the current root and revalidated
against the private owner marker before anything is accessed.

**source** — the retained original upload inside its private source-attempt
directory, finished under the fixed name `source.mp3` or `source.m4a` and
validated as a private owned regular file on every resolution.

**source attempt** — the private, exclusively created attempt directory
beneath the owned reservation that holds the upload until it is finished
into a source or discarded.

**candidate attempt** — the private, exclusively created attempt directory
beneath the same owned reservation that holds one fixed candidate path.
The descriptor carries the validated source reference, the generated
relative attempt directory and the relative candidate reference; only the
allocation populates the absolute candidate path.

**candidate** — the one fixed file inside a candidate attempt —
`candidate.mp3` for an MP3 source, `candidate.m4a` for M4A — that starts
absent, so an encoder can refuse to overwrite. The candidate is
pre-publication: a corrupt outcome fails the publish verification and the
job prepares again from the source, so replacing it keeps no backup.

**publication** — the act that turns one verified candidate into the
book's master with an exclusive hard link. Publication never overwrites
an existing master, and the published master and candidate share one
inode.

**master** — the book's published audio file. Publication turns one
verified candidate into the master with an exclusive hard link: an
existing master is never overwritten, and the published master and the
candidate share one inode. The master name is derived from the book's
immutable title and the source codec, and it stays inside the already
reserved directory, so a rerun always looks for the same name.

**cover** — the book's owned private supplied cover, resolved without
following symlinks.

## Chapter-write arc

**chapter-write arc** — the whole lifecycle of the chapters written into
one book's master: the frozen draft positions become a codec-aware write,
a verified stream-copy remux embeds them while the untouched original is
kept as the book's chapter backup, and a restore returns the verified
original over the chaptered master. `SoundShelf.Media.Chapters` owns the
arc's decisions whole: one operation reads the file's own truth and performs
exactly what it owes — writing only a chapterless master, finishing an
interrupted write without rewriting, refusing foreign chapters, restoring
only a chaptered master.

**chapter backup** — the untouched original master, hard-linked into the
book's `.pre-chapters` namespace before a verified replacement is renamed
over the master path. Its strict backup name carries the creation time
because the hard link shares the master's inode and carries its
modification time.

**restore claim** — the stable hard link inside the same `.pre-chapters`
namespace that lets an in-flight or retrying restore survive the backup
name's expiry. Every live attempt refreshes its claim first; a claim old
enough for the sweep is cleanup rather than active protection.

**replacement temporary** — the private, absent sibling file inside the
reserved directory that a replacement's callback produces and verifies
before the atomic rename. It keeps the replaced file's extension and the
strict replacement grammar, so the sweep covers it with no rule of its
own, and it is removed on every ordinary return.

**sweep** — the bounded aging walk inside owned book directories that
removes expired chapter backups, restore claims, replacement temporaries,
stable views and stale `.replace-in-progress` markers. It descends exactly
the author and book levels, validates the owner marker before touching
anything, and never follows symlinks or foreign files.

## Invariants

**owner marker** — the `.sound-shelf-owner` file inside each reserved
directory, carrying the owning audiobook's identity. Storage revalidates
it against the directory itself before any resolution or mutation;
anything it does not vouch for is never touched.

**private tree** — the storage root and everything beneath it: private
directories, private owned regular files, strict generated names. Nothing
outside it is mutated, nothing inside it follows symlinks, and references
into it are never caller-supplied paths.

**stable view** — the private hard link of a master inside the book's own
directory that keeps one master version readable and byte-stable under an
extra name while the master path may be atomically replaced. Created,
released and interpreted only by Storage; its strict name carries its
creation time because the link shares the master's inode and can never
carry its own age.

## Media verification

**source contract** — the expectations a normalized candidate or published
master must satisfy, derived once from the owned source and the approved
metadata: the approved codec, container, sample rate and channel layout,
the freshly measured decoded source duration and its encode tolerances,
the loudness and true-peak gates, the exact expected tags, the supported
source chapters and the artwork expectation. Built and checked only
inside the media namespace.

**preservation contract** — the expectations a stream-copy remux must
satisfy against its input plus its one intended change: the compressed
audio byte-identical, the codec, container and layout unchanged, the
supported tags and artwork preserved except an explicit replacement, and
the chapters exactly as written, absent as restored, or unchanged as
copied.
