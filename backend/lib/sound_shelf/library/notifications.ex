defmodule SoundShelf.Library.Notifications do
  @moduledoc """
  The subscription boundary of the library's announcements.

  The audiobook resource announces every committed change through
  `Ash.Notifier.PubSub`: an update of a record on the topic of that
  audiobook, and a create or an update on the topic of the whole library.
  The resource's own `audiobook_topic` and `library_topic` actions name
  those two concrete topics; this module subscribes the calling process
  to them through the endpoint, so the subscription contract is defined
  in one place instead of being rebuilt by each subscriber.

  An announcement carries the id of the changed audiobook and nothing
  else: no file reference and no diagnostic. It is a hint and never a
  truth: a subscriber reads the backend again.
  """

  alias SoundShelf.Library
  alias SoundShelfWeb.Endpoint

  @doc """
  Subscribes the calling process to the announcements of one audiobook.

  An id that does not name an audiobook is not subscribed: the naming
  action refuses it and the refusal is returned instead.
  """
  @spec subscribe_audiobook(String.t()) :: :ok | {:error, term()}
  def subscribe_audiobook(audiobook_id) when is_binary(audiobook_id) do
    with {:ok, topic} <- Library.audiobook_topic(audiobook_id) do
      Endpoint.subscribe(topic)
    end
  end

  @doc "Subscribes the calling process to the announcements of the whole library."
  @spec subscribe_library() :: :ok | {:error, term()}
  def subscribe_library do
    Library.library_topic!() |> Endpoint.subscribe()
  end
end
