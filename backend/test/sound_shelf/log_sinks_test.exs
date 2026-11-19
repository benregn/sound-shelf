defmodule SoundShelf.LogSinksTest do
  use ExUnit.Case, async: true

  test "Phoenix request logs filter the URL-bearing parameters" do
    urls = %{
      "playlist_url" => "https://cdn.test/m.m3u8?sig=synthetic",
      "source_url" => "https://card.test/1?sig=synthetic",
      "cover_image_url" => "https://img.test/c.jpg?sig=synthetic",
      "title" => "a harmless title"
    }

    assert Phoenix.Logger.filter_values(urls) == %{
             "playlist_url" => "[FILTERED]",
             "source_url" => "[FILTERED]",
             "cover_image_url" => "[FILTERED]",
             "title" => "a harmless title"
           }
  end
end
