# Architecture policy for `mix reach.check --arch`.
#
# `audio` is the FFmpeg/FFprobe substrate: bounded process execution, probing
# and the supported-format allowlist. `SoundShelf.Audio` is its only entry
# point, `media` is the audiobook preparation policy on top of it, `storage`
# owns the local files, `jobs` owns the low-level Oban table shape, and
# `shared` holds the pure rules the domain, Yoto and HLS use.
[
  layers: [
    app: ["SoundShelf", "SoundShelf.Application", "SoundShelf.Mailer", "SoundShelf.Release"],
    web: ["SoundShelfWeb", "SoundShelfWeb.*"],
    domain: ["SoundShelf.Library", "SoundShelf.Library.*"],
    yoto: ["SoundShelf.Yoto", "SoundShelf.Yoto.*"],
    hls: ["SoundShelf.HLS", "SoundShelf.HLS.*"],
    data: ["SoundShelf.Repo"],
    jobs: ["SoundShelf.ObanJobActivity"],
    media: ["SoundShelf.Media", "SoundShelf.Media.*"],
    storage: ["SoundShelf.Storage", "SoundShelf.Storage.*", "SoundShelf.UploadTempDir"],
    audio: ["SoundShelf.Audio", "SoundShelf.Audio.*"],
    shared: ["SoundShelf.HTTPSURL", "SoundShelf.AshError"]
  ],
  deps: [
    mode: :allowlist,
    allowed: [
      app: [:web, :domain, :yoto, :data, :storage],
      web: [:domain, :yoto, :storage, :audio],
      domain: [:hls, :shared, :data, :media, :storage, :audio],
      # Delivery acceptance reuses the library's trusted master resolution and
      # the bounded audio probe; it never reconstructs either policy in Yoto.
      yoto: [:domain, :audio, :jobs, :shared],
      hls: [:shared, :storage, :audio],
      data: [],
      jobs: [:data],
      media: [:storage, :audio],
      storage: [:audio],
      audio: [],
      shared: []
    ]
  ],
  boundaries: [
    public: [
      "SoundShelf.Audio",
      "SoundShelf.Library",
      "SoundShelf.Library.Audiobook",
      # The write policy the chapter page and the write worker must agree
      # on: the chapters the marks become, and whether the queue owns a
      # write. Sharing one derivation keeps the reviewed preview identical
      # to what lands in the file.
      "SoundShelf.Library.ChapterWrite",
      "SoundShelf.Yoto"
    ],
    internal: [
      "SoundShelf.Audio.*",
      "SoundShelf.Yoto.*",
      "SoundShelf.Library.Audiobook.*",
      "SoundShelf.Library.ImportJobEvents"
    ],
    internal_callers: [
      {"SoundShelf.Yoto.*", ["SoundShelf.Yoto", "SoundShelf.Yoto.*", "SoundShelf.Application", "SoundShelfWeb.*"]},
      {"SoundShelf.Audio.*", ["SoundShelf.Audio", "SoundShelf.Audio.*"]},
      {"SoundShelf.Library.Audiobook.*",
       [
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
         "SoundShelf.Audio.Probe",
         "SoundShelf.Audio.Probe.*",
         "SoundShelf.Audio.Runner",
         "SoundShelf.HLS",
         "SoundShelf.HLS.*"
       ]},
      # External processes stay behind Audio/HLS/Storage.
      {["SoundShelfWeb", "SoundShelfWeb.*"], ["System.cmd"]},
      {["SoundShelf.Library", "SoundShelf.Library.*"], ["System.cmd"]},
      {["SoundShelf.Yoto", "SoundShelf.Yoto.*"], ["System.cmd"]}
    ]
  ],
  tests: [
    hints: [
      {"lib/sound_shelf_web/**", ["test/sound_shelf_web"]},
      {"lib/sound_shelf/library/**", ["test/sound_shelf/library"]},
      {"lib/sound_shelf/yoto/**", ["test/sound_shelf/yoto"]},
      {"lib/sound_shelf/media/**", ["test/sound_shelf/media"]},
      {"lib/sound_shelf/audio/**", ["test/sound_shelf/audio"]},
      {"lib/sound_shelf/hls/**", ["test/sound_shelf/hls"]},
      {"lib/sound_shelf/storage.ex", ["test/sound_shelf/storage_test.exs"]}
    ]
  ]
]
