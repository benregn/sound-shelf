defmodule SoundShelf.Library.ObanConfigTest do
  use SoundShelf.DataCase, async: true

  test "configures one consumer per queue, rescues stuck jobs and schedules the sweeps" do
    config = Application.fetch_env!(:sound_shelf, Oban)

    assert config[:queues] == [imports: 1, chapters: 1, yoto: 1, maintenance: 1]
    assert config[:lifeline] == [rescue_after: {24, :hours}]

    normalized =
      Oban.Config.new(repo: config[:repo], lifeline: config[:lifeline], cron: config[:cron])

    assert {Oban.Lifeline, [rescue_after: {24, :hours}]} in normalized.plugins

    assert {Oban.Cron,
            [
              crontab: [
                {"0 0 1 * *", SoundShelf.Library.ChapterBackupSweepWorker},
                {"*/15 * * * *", SoundShelf.Yoto.AppendSweepWorker}
              ]
            ]} in normalized.plugins
  end

  test "boots the application queue in manual mode against the application repo" do
    assert is_pid(Oban.whereis(Oban))
    assert %{repo: SoundShelf.Repo, testing: :manual, queues: []} = Oban.config()
  end
end
