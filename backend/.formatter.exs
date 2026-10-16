[
  import_deps: [:ash_postgres, :ash_phoenix, :ash, :reactor, :ecto, :ecto_sql, :phoenix],
  subdirectories: ["priv/*/migrations"],
  plugins: [Spark.Formatter, Phoenix.LiveView.HTMLFormatter, Quokka],
  inputs: ["*.{heex,ex,exs}", "{config,lib,test}/**/*.{heex,ex,exs}", "priv/*/seeds.exs"],
  quokka: [
    only: [
      # Config-driven autosort for maps, defstructs, and schemas
      :autosort,
      # Changes to blocks of code
      :blocks,
      # Minimizes function heads
      :defs,
      # Converts deprecations
      :deprecations,
      # SPECIAL CASE: excludes all modules and only does newline fixups
      :line_length,
      # Fixes for imports, aliases, etc.
      :module_directives,
      # Various fixes for pipes
      :pipes,
      # Inefficient function rewrites, large numbers get underscores, etc.
      # Basically anything that doesn't fit into the categories above
      :single_node,
      # Rewrites test assertions to be more efficient and idiomatic
      :tests
    ]
  ]
]
