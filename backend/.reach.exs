# Architecture policy for `mix reach.check --arch`.
#
# The layer graph is acyclic at this granularity:
#
#   app    -> web, domain, data, media
#   web    -> domain, media
#   domain -> hls, shared, data, media
#   hls    -> shared, media
#   data   -> (nothing)
#   media  -> (nothing)
#   shared -> (nothing)
#
# `Media` and `Storage` stay in one `media` layer because they call each
# other. Split them only after the shared audio primitives are extracted.
[
  layers: [
    app: ["SoundShelf", "SoundShelf.Application", "SoundShelf.Mailer"],
    web: ["SoundShelfWeb", "SoundShelfWeb.*"],
    domain: ["SoundShelf.Library", "SoundShelf.Library.*"],
    hls: ["SoundShelf.HLS", "SoundShelf.HLS.*"],
    data: ["SoundShelf.Repo"],
    media: [
      "SoundShelf.Media",
      "SoundShelf.Media.*",
      "SoundShelf.Storage",
      "SoundShelf.UploadTempDir"
    ],
    shared: ["SoundShelf.HTTPSURL"]
  ],
  deps: [
    mode: :allowlist,
    allowed: [
      app: [:web, :domain, :data, :media],
      web: [:domain, :media],
      domain: [:hls, :shared, :data, :media],
      hls: [:shared, :media],
      data: [],
      media: [],
      shared: []
    ]
  ],
  boundaries: [
    public: ["SoundShelf.Library", "SoundShelf.Library.Audiobook"],
    internal: [
      "SoundShelf.Library.Audiobook.*",
      "SoundShelf.Library.ImportJobEvents"
    ],
    internal_callers: [
      {"SoundShelf.Library.Audiobook.*",
       [
         "SoundShelf.Library",
         "SoundShelf.Library.Audiobook",
         "SoundShelf.Library.Audiobook.*"
       ]},
      {"SoundShelf.Library.ImportJobEvents",
       [
         "SoundShelf.Application",
         "SoundShelf.Library",
         "SoundShelf.Library.Audiobook.*"
       ]}
    ]
  ],
  checks: [
    # Keep test/support out of the architecture scope; mix ci runs in MIX_ENV=test.
    source_paths: ["lib"],
    layer_coverage: [
      require_all_modules: true,
      forbid_multiple_matches: true,
      ignore: ["Reach.Templates.*"]
    ]
  ],
  calls: [
    forbidden: [
      # Only the Ash pub_sub notifier may name the web endpoint.
      {["SoundShelf.Library", "SoundShelf.Library.*"], ["SoundShelfWeb.*"], except: ["SoundShelf.Library.Audiobook"]},
      # The web layer must not invoke FFmpeg/HLS plumbing directly.
      {["SoundShelfWeb", "SoundShelfWeb.*"],
       [
         "SoundShelf.Media.Probe",
         "SoundShelf.Media.Probe.*",
         "SoundShelf.Media.Runner",
         "SoundShelf.HLS",
         "SoundShelf.HLS.*"
       ]},
      # External processes stay behind Media/HLS/Storage.
      {["SoundShelfWeb", "SoundShelfWeb.*"], ["System.cmd"]},
      {["SoundShelf.Library", "SoundShelf.Library.*"], ["System.cmd"]}
    ]
  ],
  tests: [
    hints: [
      {"lib/sound_shelf_web/**", ["test/sound_shelf_web"]},
      {"lib/sound_shelf/library/**", ["test/sound_shelf/library"]},
      {"lib/sound_shelf/media/**", ["test/sound_shelf/media"]},
      {"lib/sound_shelf/hls/**", ["test/sound_shelf/hls"]},
      {"lib/sound_shelf/storage.ex", ["test/sound_shelf/storage_test.exs"]}
    ]
  ]
]
