defmodule SoundShelf.Repo.Migrations.AddYotoAppends do
  @moduledoc """
  The append operation table with its two durable guards.

  `yoto_appends_unsettled_pair` enforces one unsettled operation per
  (audiobook, playlist) pair: a repeat click while pending, appending or
  unconfirmed cannot insert a second row.

  `yoto_appends_single_target_write` enforces one unresolved write per
  target playlist: while any append to a playlist is appending or
  unconfirmed, no other append to that playlist can enter those states.
  """

  use Ecto.Migration

  def up do
    create table(:yoto_appends, primary_key: false) do
      add :id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true
      add :playlist_id, :text, null: false
      add :playlist_title, :text, null: false
      add :owner_user_id, :text, null: false
      add :connection_id, :uuid, null: false
      add :failure_code, :text
      add :claim_chapter_key, :text
      add :claim_track_reference, :text
      add :claim_digest, :text

      add :status, :text, null: false, default: "pending"

      add :inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")

      add :updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")

      add :audiobook_id,
          references(:audiobooks,
            column: :id,
            name: "yoto_appends_audiobook_id_fkey",
            type: :uuid,
            prefix: "public"
          ),
          null: false
    end

    create unique_index(:yoto_appends, [:audiobook_id, :playlist_id],
             name: "yoto_appends_unsettled_pair",
             where: "status IN ('pending', 'appending', 'unconfirmed')"
           )

    create unique_index(:yoto_appends, [:playlist_id],
             name: "yoto_appends_single_target_write",
             where: "status IN ('appending', 'unconfirmed')"
           )

    create constraint(:yoto_appends, :yoto_appends_status_known,
             check: """
               status IN ('pending', 'appending', 'appended', 'refused', 'failed', 'unconfirmed')
             """
           )

    create constraint(:yoto_appends, :yoto_appends_failure_code_safe,
             check: """
               failure_code IS NULL OR failure_code IN (
                 'master_unavailable', 'too_large', 'too_long', 'not_ready',
                 'unknown_duration', 'invalid_media', 'not_found',
                 'reconnect_required', 'not_connected', 'connection_unavailable',
                 'upload_failed', 'transcode_failed', 'transcode_timeout',
                 'target_missing', 'target_foreign', 'target_deleted',
                 'target_owner_changed', 'target_shape', 'target_unmeasurable',
                 'target_unsupported', 'target_full', 'write_rejected'
               )
             """
           )

    create constraint(:yoto_appends, :yoto_appends_playlist_id_shape,
             check: """
               playlist_id ~ '^[A-Za-z0-9]{5}$'
             """
           )

    create constraint(:yoto_appends, :yoto_appends_playlist_title_bounded,
             check: """
               length(playlist_title) BETWEEN 1 AND 140
             """
           )
  end

  def down do
    drop_if_exists constraint(:yoto_appends, :yoto_appends_playlist_title_bounded)
    drop_if_exists constraint(:yoto_appends, :yoto_appends_playlist_id_shape)
    drop_if_exists constraint(:yoto_appends, :yoto_appends_failure_code_safe)
    drop_if_exists constraint(:yoto_appends, :yoto_appends_status_known)

    drop constraint(:yoto_appends, "yoto_appends_audiobook_id_fkey")

    drop_if_exists unique_index(:yoto_appends, [:audiobook_id, :playlist_id],
                     name: "yoto_appends_unsettled_pair"
                   )

    drop_if_exists unique_index(:yoto_appends, [:playlist_id],
                     name: "yoto_appends_single_target_write"
                   )

    drop table(:yoto_appends)
  end
end
