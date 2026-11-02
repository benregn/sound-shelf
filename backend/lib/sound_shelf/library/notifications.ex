defmodule SoundShelf.Library.Notifications do
  @moduledoc """
  The subscription boundary of the library's announcements.

  The audiobook resource announces every committed change through
  `Ash.Notifier.PubSub`: an update of a record on the topic of that
  audiobook, and a create or an update on the topic of the whole library.
  This module names those two concrete topics and subscribes the calling
  process to them through the endpoint, so the announcement contract is
  defined in one place instead of being rebuilt by each subscriber.

  An announcement carries the id of the changed audiobook and nothing
  else: no file reference and no diagnostic. It is a hint and never a
  truth: a subscriber reads the backend again.
  """

  alias Ash.Notifier.PubSub.Info
  alias SoundShelf.Library.Audiobook
  alias SoundShelfWeb.Endpoint

  @doc """
  The topic that announces committed updates of one audiobook.

  The topic is the resource's publication prefix and the id of the
  audiobook, joined with the publication delimiter.
  """
  @spec audiobook_topic(String.t()) :: String.t()
  def audiobook_topic(audiobook_id) when is_binary(audiobook_id) do
    Enum.join([Info.prefix(Audiobook), audiobook_id], Info.delimiter(Audiobook))
  end

  @doc "The topic that announces that a library record was created or updated."
  @spec library_topic() :: String.t()
  def library_topic do
    Enum.join([Info.prefix(Audiobook), "library"], Info.delimiter(Audiobook))
  end

  @doc "Subscribes the calling process to the announcements of one audiobook."
  @spec subscribe_audiobook(String.t()) :: :ok | {:error, term()}
  def subscribe_audiobook(audiobook_id) when is_binary(audiobook_id) do
    audiobook_id |> audiobook_topic() |> Endpoint.subscribe()
  end

  @doc """
  Announces that the import job of one audiobook changed.

  The announcement is the same hint the library's own announcements
  carry: the id of the audiobook and nothing else, no file reference and
  no diagnostic. It is published on the topic of the audiobook and on the
  topic of the library, so a subscriber reads the backend again.
  """
  @spec broadcast_refresh(String.t()) :: :ok
  def broadcast_refresh(audiobook_id) when is_binary(audiobook_id) do
    payload = %{audiobook_id: audiobook_id}

    :ok =
      audiobook_id
      |> audiobook_topic()
      |> Endpoint.broadcast("import_refresh", payload)

    :ok = Endpoint.broadcast(library_topic(), "import_refresh", payload)
  end

  @doc "Subscribes the calling process to the announcements of the whole library."
  @spec subscribe_library() :: :ok | {:error, term()}
  def subscribe_library do
    library_topic() |> Endpoint.subscribe()
  end
end
