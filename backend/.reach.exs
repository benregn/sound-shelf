# Architecture policy for `mix reach.check --arch`.
#
# `audio` is the FFmpeg/FFprobe substrate: bounded process execution, probing
# and the supported-format allowlist. `SoundShelf.Audio` is its only entry
# point, `media` is the audiobook preparation policy on top of it, `storage`
# owns the local files, `jobs` owns the low-level Oban table shape,
# `infrastructure` owns non-raising process, publication and settlement
# boundaries, and `shared` holds the pure rules the domain, Yoto and HLS use.
[
  layers: [
    app: ["SoundShelf", "SoundShelf.Application", "SoundShelf.Mailer", "SoundShelf.Release"],
    web: ["SoundShelfWeb", "SoundShelfWeb.*"],
    domain: ["SoundShelf.Library", "SoundShelf.Library.*"],
    yoto: ["SoundShelf.Yoto", "SoundShelf.Yoto.*"],
    hls: ["SoundShelf.HLS", "SoundShelf.HLS.*"],
    data: ["SoundShelf.Repo"],
    jobs: ["SoundShelf.ObanJobActivity"],
    infrastructure: [
      "SoundShelf.Isolated",
      "SoundShelf.PubSubBroadcast",
      "SoundShelf.ObanJobSettlement"
    ],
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
      domain: [:hls, :shared, :data, :jobs, :infrastructure, :media, :storage, :audio],
      # Delivery acceptance reuses the library's trusted master resolution,
      # and Yoto media preparation reuses the media layer's strict interval
      # extraction and chapter comparison; neither policy is reconstructed in
      # the Yoto layer.
      yoto: [:domain, :media, :audio, :jobs, :infrastructure, :shared, :storage],
      hls: [:shared, :storage, :audio],
      data: [],
      jobs: [:data],
      infrastructure: [],
      media: [:storage, :audio],
      storage: [:audio, :infrastructure],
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
      # The probe-gate pieces of the owned master read: the readability rule
      # and the probe adaptation the chapter-write eligibility and the
      # delivery validation both compose, so the rule has exactly one home
      # no matter which feature orders what around it.
      "SoundShelf.Library.MasterProbeGate",
      # The media facade and the cover operations already exposed through its
      # contract. The preparation and verification result structs are nested
      # inside the facade itself; the implementation modules stay internal.
      "SoundShelf.Media",
      "SoundShelf.Media.Cover",
      # The strict interval extraction contract consumed by the Yoto upload
      # pipeline. Keeping it public makes that cross-layer dependency explicit
      # while the FFmpeg argument construction remains inside the media layer.
      "SoundShelf.Media.YotoTracks",
      # The storage facade and the reference/descriptor modules that already
      # cross its public contract.
      "SoundShelf.Storage",
      "SoundShelf.Storage.CandidateAttempt",
      "SoundShelf.Storage.Source",
      "SoundShelf.Yoto"
    ],
    internal: [
      "SoundShelf.Audio.*",
      "SoundShelf.Yoto.*",
      "SoundShelf.Library.Audiobook.*",
      "SoundShelf.Library.ImportJobEvents",
      "SoundShelf.Library.ChapterWriteJobEvents"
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
       ]},
      {"SoundShelf.Library.ChapterWriteJobEvents", ["SoundShelf.Application"]}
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
      {"lib/sound_shelf/media.ex", ["test/sound_shelf/media"]},
      {"lib/sound_shelf/media/**", ["test/sound_shelf/media"]},
      {"lib/sound_shelf/audio/**", ["test/sound_shelf/audio"]},
      {"lib/sound_shelf/hls/**", ["test/sound_shelf/hls"]},
      {"lib/sound_shelf/storage.ex", ["test/sound_shelf/storage_test.exs"]},
      {"lib/sound_shelf/storage/**", ["test/sound_shelf/storage"]}
    ]
  ]
]
