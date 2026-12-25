defmodule SoundShelf.Yoto.Append.Validations.EvidenceShape do
  @moduledoc """
  The mode-specific shape of verification evidence recorded before a write.

  Whole-book appends keep the original one-chapter evidence pair. Marked
  appends carry only the suffix count and digest plus the shared preserved-
  prefix digest; mixing the two evidence forms is invalid.
  """

  use Ash.Resource.Validation

  # The evidence arguments are static inputs and the segmentation column is
  # immutable after acceptance, so the same shape validation is atomic. That
  # keeps the claim's appending-state guard inside the update statement.
  @impl Ash.Resource.Validation
  def atomic(changeset, opts, context), do: validate(changeset, opts, context)

  @impl Ash.Resource.Validation
  def validate(changeset, _opts, _context) do
    marked? = is_list(Ash.Changeset.get_attribute(changeset, :marked_positions_ms))

    evidence = %{
      chapter_key: Ash.Changeset.get_argument(changeset, :claim_chapter_key),
      track_reference: Ash.Changeset.get_argument(changeset, :claim_track_reference),
      suffix_count: Ash.Changeset.get_argument(changeset, :claim_suffix_count),
      suffix_digest: Ash.Changeset.get_argument(changeset, :claim_suffix_digest)
    }

    if valid_evidence?(marked?, evidence) do
      :ok
    else
      evidence_error(marked?)
    end
  end

  defp valid_evidence?(true, evidence) do
    evidence.chapter_key == nil and evidence.track_reference == nil and
      is_integer(evidence.suffix_count) and is_binary(evidence.suffix_digest)
  end

  defp valid_evidence?(false, evidence) do
    is_binary(evidence.chapter_key) and is_binary(evidence.track_reference) and
      evidence.suffix_count == nil and evidence.suffix_digest == nil
  end

  defp evidence_error(true) do
    {:error, field: :claim_suffix_digest, message: "marked append evidence is incomplete"}
  end

  defp evidence_error(false) do
    {:error, field: :claim_chapter_key, message: "whole-book append evidence is incomplete"}
  end
end
