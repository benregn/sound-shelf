defmodule SoundShelf.Repo.Migrations.ExpandDeliveryMediaFailureCodes do
  @moduledoc """
  Expands the delivery failure-code constraint for the media validation the
  worker now performs on the exact stable view it uploads.
  """

  use Ecto.Migration

  def up do
    drop_if_exists constraint(:yoto_deliveries, :yoto_deliveries_failure_code_safe)

    create constraint(:yoto_deliveries, :yoto_deliveries_failure_code_safe,
             check: """
               failure_code IS NULL OR failure_code IN (
               'master_unavailable', 'too_large', 'invalid_media', 'unknown_duration',
               'too_long', 'reconnect_required', 'connection_unavailable', 'upload_failed',
               'transcode_failed', 'transcode_timeout', 'invalid_playlist'
             )
             """
           )
  end

  def down do
    drop_if_exists constraint(:yoto_deliveries, :yoto_deliveries_failure_code_safe)

    create constraint(:yoto_deliveries, :yoto_deliveries_failure_code_safe,
             check: """
               failure_code IS NULL OR failure_code IN (
               'master_unavailable', 'too_large', 'reconnect_required',
               'connection_unavailable', 'upload_failed', 'transcode_failed',
               'transcode_timeout', 'invalid_playlist'
             )
             """
           )
  end
end
