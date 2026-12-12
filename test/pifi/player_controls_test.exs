defmodule PiFi.PlayerControlsTest do
  @moduledoc """
  The controls of the player: pause, next, previous, and skip.

  `PiFi.Source.InternetRadio` and `PiFi.Source.Podcasts` hold their own tests of
  the order that next and previous move through. This one holds what the player does
  with the answer, so it uses a source of three tracks and a pipeline that makes no
  sound.
  """

  use PiFi.DataCase, async: false

  alias PiFi.Event
  alias PiFi.Event.Hint
  alias PiFi.Event.Player, as: Events
  alias PiFi.Playback
  alias PiFi.Player
  alias PiFi.Test.PlayingPipeline
  alias PiFi.Test.SilentOutput

  defmodule Episodes do
    @moduledoc """
    A source of three tracks in the catalogue, in one order.

    The player holds items now, so this source writes real ones and resolves them.
    `holds/1` gives the shape of the playable, so one test can take a control away and
    read what the player then answers.
    """

    @behaviour PiFi.Source

    alias PiFi.Playback

    @slug "episodes"

    @impl PiFi.Source
    def title, do: "Episodes"

    # This source is one that the player uses, and no page browses it.
    @impl PiFi.Source
    def kinds, do: [track: "Episodes"]

    @impl PiFi.Source
    def roots, do: []

    @impl PiFi.Source
    def icon, do: :library

    @impl PiFi.Source
    def capabilities, do: option(:capabilities, [:skip])

    @impl PiFi.Source
    def resolve(item) do
      {:ok,
       %{
         uri: "https://example.test/#{item.source_ref}.mp3",
         headers: [],
         transport: option(:transport, :download),
         container: option(:container, :none),
         format: option(:format, :mp3),
         live?: option(:live?, false),
         position_ms: option(:position_ms, 0),
         key: item.source_ref,
         position_bytes: option(:position_bytes, 0)
       }}
    end

    @doc "The three episodes of this source, in order, written into the catalogue."
    @spec episodes() :: [PiFi.Playback.Item.t()]
    def episodes do
      for number <- 1..3 do
        Playback.upsert_item!(%{
          source: @slug,
          source_ref: "episode-#{number}",
          title: "Episode #{number}",
          kind: :track,
          duration_ms: 600_000,
          # An episode keeps the place that a person stopped at, and a song doesn't.
          # See `PiFi.Playback.Item.Changes.KeepPlaceOnly`.
          keeps_place?: option(:keeps_place?, true)
        })
      end
    end

    @doc "Change what this source holds, for one test."
    @spec holds(keyword()) :: :ok
    def holds(options) do
      Application.put_env(:pifi, :episodes_options, options)
    end

    def forget, do: Application.delete_env(:pifi, :episodes_options)

    defp option(name, default) do
      Application.get_env(:pifi, :episodes_options, []) |> Keyword.get(name, default)
    end
  end

  setup do
    PlayingPipeline.use_it()
    SilentOutput.use_it()
    Application.put_env(:pifi, :sources, [Episodes])
    Episodes.forget()
    Playback.clear_queue!()
    Event.subscribe(:player)

    on_exit(fn ->
      Player.stop()
      Player.standby(false)
      Episodes.forget()
      Application.delete_env(:pifi, :sources)

      Playback.clear_queue!()

      for key <- ["last_item", "output_device", "standby"] do
        case PiFi.Settings.fetch(key) do
          {:ok, setting} -> PiFi.Settings.delete!(setting)
          {:error, _reason} -> :ok
        end
      end
    end)

    :ok
  end

  # A person presses a track of a list, and the whole list goes in the queue. `number`
  # is the episode that they pressed, counting from 1.
  defp playing(number) do
    episodes = Episodes.episodes()

    assert {:ok, :ok} =
             Playback.play(Enum.map(episodes, & &1.id), %{playing_index: number - 1})

    assert_receive %Events.Started{}, 2000

    Enum.at(episodes, number - 1)
  end

  # **Sound is the proof for the history.** A stream that never arrives builds a
  # pipeline each time, and a person heard none of those. See the `:mark_started` action
  # of `PiFi.Playback.Item`.
  describe "the history of what a person heard" do
    test "a track that makes a sound goes into the history" do
      one = playing(1)

      assert %{last_started_at: %DateTime{}} = Playback.get_item!(one.id)
    end

    test "a track that this device never played holds no time" do
      [_first, second | _rest] = Episodes.episodes()

      playing(1)

      assert %{last_started_at: nil} = Playback.get_item!(second.id)
    end

    # A person is not done with a track that they started, so the column of the podcast
    # rule must stay empty. See `PiFiWeb.HistoryLive`.
    test "it writes no mark of a track that a person is done with" do
      one = playing(1)

      assert %{last_played_at: nil, played?: false} = Playback.get_item!(one.id)
    end
  end

  # **A reader must never wait for the player.** The work of a play runs in a continue —
  # a resolve that reads a service, an old pipeline that takes up to 5 seconds to stop —
  # and a call sits behind all of it. A board logged four seconds of `The player did not
  # say what it is doing` on 2026-10-08, and every reader drew `PiFi.Playback.Player.idle/0`
  # for that time: the screens showed a device out of standby, and the AirPlay monitor
  # read a telephone's `TEARDOWN` as nothing playing.
  describe "what the player is doing" do
    # `:sys.suspend/1` stops the player serving its mailbox, which is what a long
    # continue does to every caller behind it.
    test "a player that answers nothing still says what it was doing" do
      playing(1)

      :sys.suspend(Player)

      try do
        assert %{playing?: true, item: %{title: "Episode 1"}} = Playback.state!()
        assert catch_exit(Player.state(100))
      after
        :sys.resume(Player)
      end
    end

    # One description, built in one place, so the table and the player cannot disagree.
    #
    # **Except for the clock.** Each reader works out `position_ms` from the monotonic
    # clock as it reads, so two reads of a playing track straddle a millisecond about one
    # time in a hundred. CI failed that way with 0 on the left and 1 on the right. The
    # table is read first, so its position can be behind the player's but never ahead.
    test "the table and the player say the same thing" do
      playing(1)

      {table_position, table} = Map.pop!(Playback.state!(), :position_ms)
      {player_position, player} = Map.pop!(Player.state(), :position_ms)

      assert table == player
      assert table_position <= player_position
    end

    # A page reads the table when it hears an event, so the table must already say what
    # the event means. `Started` went out before the player wrote that the track plays,
    # and a page that read the table at once drew a title without "Playing" in it.
    #
    # The player usually writes the table before a reader gets to it, so the race only
    # showed on a loaded CI runner. The handler below holds the player inside the callback
    # that starts the sound, which is where the event used to go out early.
    test "the table says a track plays by the time `Started` arrives" do
      handler = "slow-sound-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:pifi, :player, :sound],
        fn _event, _measurements, _metadata, _config -> Process.sleep(200) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      episodes = Episodes.episodes()
      assert {:ok, :ok} = Playback.play(Enum.map(episodes, & &1.id), %{playing_index: 0})
      assert_receive %Events.Started{}, 2000

      assert %{playing?: true, item: %{title: "Episode 1"}} = Playback.state!()
    end

    test "a stop reaches the table" do
      playing(1)
      assert :ok = Player.stop()
      assert_receive %Events.Stopped{}, 2000

      assert %{playing?: false, item: nil, source: nil} = Playback.state!()
    end
  end

  describe "a pause" do
    test "it stops the audio and it keeps the track" do
      playing(1)

      assert :ok = Player.pause(true)
      assert_receive %Events.Paused{}, 2000

      assert %{paused?: true, playing?: false, item: %{title: "Episode 1"}} = Player.state()
    end

    test "it writes the place, so a play begins there" do
      one = playing(1)

      assert :ok = Player.pause(true)
      assert_receive %Events.Paused{}, 2000

      # `position_bytes` is nil until a write, so a 0 there is what says that the place
      # was written. The time is whatever the test took, which is not always 0 ms.
      assert %{position_bytes: 0} = Playback.get_item!(one.id)
    end

    test "a play starts the track again" do
      playing(1)
      assert :ok = Player.pause(true)
      assert_receive %Events.Paused{}, 2000

      assert :ok = Player.pause(false)
      assert_receive %Events.Started{track: %{title: "Episode 1"}}, 2000

      assert %{paused?: false, playing?: true} = Player.state()
    end

    test "a play of a track that already plays changes nothing" do
      playing(1)

      assert :ok = Player.pause(false)

      refute_receive %Events.Started{}, 500
      assert %{paused?: false, playing?: true} = Player.state()
    end

    test "a play with nothing selected gives an error" do
      assert {:error, :nothing_selected} = Player.pause(false)
    end

    # A pause holds a track for a person, and a device with nothing selected holds
    # none.
    test "a pause with nothing selected changes nothing" do
      assert :ok = Player.pause(true)
      assert %{paused?: false, playing?: false, item: nil} = Player.state()
    end

    test "a pause of a track that plays no more keeps it paused" do
      playing(1)
      assert :ok = Player.pause(true)
      assert_receive %Events.Paused{}, 2000

      assert :ok = Player.pause(true)
      assert %{paused?: true, playing?: false, item: %{title: "Episode 1"}} = Player.state()
    end

    # A stop leaves the device with nothing selected. A pause leaves the track in
    # front of the person, and this is the difference between the two controls.
    test "a stop clears the track and the pause" do
      playing(1)
      assert :ok = Player.pause(true)
      assert_receive %Events.Paused{}, 2000

      assert :ok = Player.stop()

      assert %{paused?: false, item: nil, source: nil} = Player.state()
    end

    test "leaving standby holds a track that a person paused" do
      playing(1)
      assert :ok = Player.pause(true)
      assert_receive %Events.Paused{}, 2000
      assert :ok = Player.standby(true)
      assert_receive %Events.Standby{entered?: true}, 2000

      assert :ok = Player.standby(false)
      assert_receive %Events.Standby{entered?: false}, 2000

      # A person who paused a track and then pressed standby did not ask for music.
      refute_receive %Events.Started{}, 500
      assert %{paused?: true, playing?: false} = Player.state()
    end

    test "a play leaves standby, because a person asked for music" do
      playing(1)
      assert :ok = Player.standby(true)
      assert_receive %Events.Standby{entered?: true}, 2000

      assert :ok = Player.pause(false)

      assert_receive %Events.Standby{entered?: false}, 2000
      assert_receive %Events.Started{}, 2000
      assert %{standby?: false, playing?: true} = Player.state()
    end

    # A device in standby made sound and stayed in standby, because this path took the
    # state as it found it and every other control woke it. The screen then stayed dark
    # over a track that played, and the automatic standby read a device that plays and
    # never went quiet. The test above covers `pause/1` and not this.
    test "a play of a row leaves standby as well, and not the resume alone" do
      playing(1)
      assert :ok = Player.standby(true)
      assert_receive %Events.Standby{entered?: true}, 2000

      assert :ok = Player.play(Enum.at(Episodes.episodes(), 1))

      assert_receive %Events.Standby{entered?: false}, 2000
      assert_receive %Events.Started{}, 2000
      assert %{standby?: false, playing?: true} = Player.state()
    end

    # A person who asks for music that the device cannot play asked for nothing, so the
    # device stays as quiet as they found it.
    test "a play that cannot happen holds the device in standby" do
      item = playing(1)
      assert :ok = Player.standby(true)
      assert_receive %Events.Standby{entered?: true}, 2000

      assert :ok = Player.enable_source(Episodes, false)
      on_exit(fn -> Player.enable_source(Episodes, true) end)

      assert {:error, :source_not_in_use} = Player.play(item)

      refute_receive %Events.Standby{entered?: false}, 500
      assert %{standby?: true} = Player.state()
    end
  end

  # **A song keeps no place in its row**, so the place that the player holds is the
  # only one a play after a pause can start from. A Plex track started again from the
  # top before this. The skip puts the held place far from 0, and the pipeline of the
  # test reports the byte it moved to as the time it moved.
  describe "a play after a pause" do
    test "a song goes on from the paused place" do
      Episodes.holds(keeps_place?: false)
      one = playing(1)
      paused_at_30_seconds()

      assert :ok = Player.pause(false)

      assert_receive %Events.Started{position_ms: position}, 2000
      assert position >= 30_000
      assert %{position_bytes: 30_000, position_ms: ^position} = :sys.get_state(Player).playable
      assert Player.state().position_ms >= 30_000

      # The place came from the player, and not from the row.
      assert %{position_bytes: nil} = Playback.get_item!(one.id)
    end

    test "a song goes on from the place it had when the device went into standby" do
      Episodes.holds(keeps_place?: false)
      playing(1)
      at_30_seconds()

      assert :ok = Player.standby(true)
      assert_receive %Events.Standby{entered?: true}, 2000
      assert Player.state().position_ms >= 30_000

      assert :ok = Player.standby(false)

      assert_receive %Events.Started{position_ms: position}, 2000
      assert position >= 30_000
      assert %{position_bytes: 30_000} = :sys.get_state(Player).playable
    end

    # The place in the row and the place in the player are the same place, so the
    # episode goes on from where the pause stopped and not from where this listen began.
    test "an episode goes on from the paused place, and the row agrees" do
      one = playing(1)
      paused_at_30_seconds()

      assert %{position_bytes: 30_000, position_ms: stored} = Playback.get_item!(one.id)
      assert stored >= 30_000

      assert :ok = Player.pause(false)

      # The pause reads the clock once, before it waits for the pipeline to go quiet, so
      # the row and the player hold the same place to the millisecond.
      assert_receive %Events.Started{position_ms: ^stored}, 2000
      assert %{position_bytes: 30_000} = :sys.get_state(Player).playable
    end

    test "a live stream opens again where the source says" do
      Episodes.holds(live?: true, keeps_place?: false)
      playing(1)
      read_to_byte(30_000)

      paused_and_played()

      assert %{position_bytes: 0, position_ms: 0} = :sys.get_state(Player).playable
    end

    # `Membrane.HLS.Source` reads a playlist from its first segment, so a track that the
    # server converts starts from the top, and the count says so.
    test "a converted track starts again from the top" do
      Episodes.holds(transport: :hls, keeps_place?: false)
      playing(1)
      read_to_byte(30_000)

      paused_and_played()

      assert %{position_bytes: 0, position_ms: 0} = :sys.get_state(Player).playable
    end

    # A codec with no frame reader can't start part way through a file:
    # `PiFi.Player.FileSource` gives Ogg Vorbis no head of the stream.
    test "a format with no frame reader starts again from the top" do
      Episodes.holds(format: :vorbis, keeps_place?: false)
      playing(1)
      read_to_byte(30_000)

      paused_and_played()

      assert %{position_bytes: 0, position_ms: 0} = :sys.get_state(Player).playable
    end

    # A move clears the place of the track that went, so the next one starts where its
    # source says and not at the place of the one before it.
    test "a move after a pause starts the next track where its source says" do
      Episodes.holds(keeps_place?: false)
      playing(1)
      paused_at_30_seconds()

      assert :ok = Player.next()

      assert_receive %Events.Started{track: %{title: "Episode 2"}, position_ms: 0}, 2000
      assert %{position_bytes: 0} = :sys.get_state(Player).playable
    end
  end

  # A change of output and the start after a failure build the pipeline of the same
  # track again, so a song goes on from the place that the player holds, as a play
  # after a pause does. Each of these started a song from the top.
  describe "a pipeline built again for the same track" do
    test "a change of output goes on from the held place" do
      Episodes.holds(keeps_place?: false)
      playing(1)
      at_30_seconds()

      assert :ok = Player.select_output(SilentOutput.device!().id)

      assert_receive %Events.Started{position_ms: position}, 2000
      assert position >= 30_000
      assert %{position_bytes: 30_000, position_ms: ^position} = :sys.get_state(Player).playable
      assert Player.state().position_ms >= 30_000
    end

    # **The count stops while the player waits to try again.** The pipeline that died
    # left `started_at` behind, so the count ran on through the wait and a page read a
    # track that still played.
    test "the start after a failure goes on from the held place" do
      Episodes.holds(keeps_place?: false)
      playing(1)
      at_30_seconds()

      died()
      restarts(1)

      assert %{playing?: false, position_ms: held} = Player.state()
      assert held >= 30_000
      Process.sleep(200)
      assert Player.state().position_ms == held

      assert_receive %Events.Started{position_ms: ^held}, 4000
      assert %{position_bytes: 30_000, position_ms: ^held} = :sys.get_state(Player).playable
    end

    test "a live stream starts again where the source says" do
      Episodes.holds(live?: true, keeps_place?: false)
      playing(1)
      read_to_byte(30_000)

      died()

      assert_receive %Events.Started{position_ms: 0}, 4000
      assert %{position_bytes: 0, position_ms: 0} = :sys.get_state(Player).playable
    end

    # Each start that fails reads ahead before it dies, and none of it was heard. See
    # `PiFi.Test.PlayingPipeline.fails/1`.
    test "starts that fail in a row don't move the place" do
      Episodes.holds(keeps_place?: false)
      playing(1)
      at_30_seconds()

      PlayingPipeline.fails(true)
      died()
      restarts(1)
      held = Player.state().position_ms

      restarts(2)
      PlayingPipeline.fails(false)

      assert_receive %Events.Started{position_ms: ^held}, 4000
      assert %{position_bytes: 30_000, position_ms: ^held} = :sys.get_state(Player).playable
    end

    test "a track that failed before it made a sound starts where its source says" do
      Episodes.holds(keeps_place?: false, position_ms: 30_000, position_bytes: 30_000)
      PlayingPipeline.fails(true)
      assert {:ok, :ok} = Playback.play([hd(Episodes.episodes()).id])

      restarts(2)
      PlayingPipeline.fails(false)

      assert_receive %Events.Started{position_ms: 30_000}, 4000
      assert %{position_bytes: 30_000, position_ms: 30_000} = :sys.get_state(Player).playable
    end

    # A headset that goes takes the sink with it, so the pipeline dies before
    # `PiFi.Player.outputs_changed/0` says anything. The count of the paused track ran on
    # from there, and the headset that came back started the song ahead of where it
    # stopped.
    test "a track whose output died with its pipeline holds its place until the output is back" do
      Episodes.holds(keeps_place?: false)
      assert :ok = Player.select_output(SilentOutput.device!().id)
      playing(1)
      at_30_seconds()

      SilentOutput.vanish()
      died()

      assert_receive %Events.Paused{position_ms: held}, 2000
      assert held >= 30_000
      Process.sleep(200)
      assert %{paused?: true, position_ms: ^held} = Player.state()

      SilentOutput.appear()
      Player.outputs_changed()

      assert_receive %Events.Started{position_ms: ^held}, 2000
      assert %{position_bytes: 30_000} = :sys.get_state(Player).playable
    end
  end

  # The way a stream that the network dropped ends: the pipeline stops by itself.
  defp died do
    send(:sys.get_state(Player).pipeline, :die)
  end

  defp restarts(count, attempts \\ 200) do
    cond do
      :sys.get_state(Player).restarts == count -> :ok
      attempts == 0 -> flunk("The player never reached #{count} restarts.")
      true -> Process.sleep(25) && restarts(count, attempts - 1)
    end
  end

  defp at_30_seconds do
    assert :ok = Player.skip(30_000)
    assert_receive %Events.Progress{position_ms: position} when position >= 30_000, 2000
  end

  defp paused_at_30_seconds do
    at_30_seconds()
    assert :ok = Player.pause(true)
    assert_receive %Events.Paused{position_ms: position} when position >= 30_000, 2000
  end

  # `PiFi.Player.FileSource` reports the byte it read, and a transport that reads no
  # file reports none. This sends one anyway, so a held byte is there to be ignored.
  defp read_to_byte(bytes) do
    send(Player, {:pipeline_position_bytes, :sys.get_state(Player).pipeline, bytes})
    assert %{position_bytes: ^bytes} = :sys.get_state(Player)
  end

  defp paused_and_played do
    assert :ok = Player.pause(true)
    assert_receive %Events.Paused{}, 2000

    assert :ok = Player.pause(false)
    assert_receive %Events.Started{position_ms: 0}, 2000
  end

  describe "next and previous" do
    test "next plays the track after this one" do
      playing(1)

      assert :ok = Player.next()

      assert_receive %Events.Started{track: %{title: "Episode 2"}}, 2000
    end

    test "previous plays the track before this one" do
      playing(2)

      assert :ok = Player.previous()

      assert_receive %Events.Started{track: %{title: "Episode 1"}}, 2000
    end

    # The place of the track that plays goes to its source first. A person who moves
    # to another track must find this one where they left it.
    test "a move writes the place of the track that played" do
      two = playing(2)

      assert :ok = Player.next()
      assert_receive %Events.Started{track: %{title: "Episode 3"}}, 2000

      assert %{position_bytes: 0} = Playback.get_item!(two.id)
    end

    test "the end of the list gives an error, and the track keeps playing" do
      playing(3)

      assert {:error, :no_more} = Player.next()

      refute_receive %Events.Started{}, 500
      assert %{item: %{title: "Episode 3"}, playing?: true} = Player.state()
    end

    test "the start of the list gives an error" do
      playing(1)

      assert {:error, :no_more} = Player.previous()
    end

    # An empty queue holds no row to move to, and the mark is what a move reads.
    test "a move with an empty queue gives no more" do
      assert {:error, :no_more} = Player.next()
      assert {:error, :no_more} = Player.previous()
    end

    test "a move of a paused track plays it" do
      playing(1)
      assert :ok = Player.pause(true)
      assert_receive %Events.Paused{}, 2000

      assert :ok = Player.next()

      assert_receive %Events.Started{track: %{title: "Episode 2"}}, 2000
      assert %{paused?: false, playing?: true} = Player.state()
    end
  end

  # A stream that fails schedules a start, and a person who chooses something else
  # inside those two seconds must not meet that start. Two pipelines mean two `aplay`
  # programs, and the second one finds the sound card busy.
  describe "a stream that failed, and a person who moves on" do
    test "a play cancels the start that the fault scheduled" do
      PlayingPipeline.fails(true)
      assert {:ok, :ok} = Playback.play([hd(Episodes.episodes()).id])

      # Two of these: the play, and then the fault that schedules a start.
      assert_receive %Events.Buffering{}, 2000
      assert_receive %Events.Buffering{}, 2000

      PlayingPipeline.fails(false)

      assert {:ok, :ok} =
               Playback.play(Enum.map(Episodes.episodes(), & &1.id), %{playing_index: 1})

      assert_receive %Events.Started{track: %{title: "Episode 2"}}, 2000

      # The stale start would build a second pipeline beside the one that plays, and
      # it would say that it began.
      refute_receive %Events.Started{}, 3000
      assert %{item: %{title: "Episode 2"}, playing?: true} = Player.state()
    end

    # A timer that has already fired cannot be cancelled, so the message reaches the
    # player whatever it does. On the board this left a pipeline that held `aplay` and
    # kept the room loud: the notices of that pipeline reached a player that no longer
    # knew it, the page held the buffering state for ever, and a stop stopped nothing.
    test "a start that arrives after the person moved on builds no second pipeline" do
      playing(1)
      pipeline = :sys.get_state(Player).pipeline

      send(Player, :restart)
      Process.sleep(200)

      assert :sys.get_state(Player).pipeline == pipeline
      assert Process.alive?(pipeline)
      refute_receive %Events.Started{}, 500
    end

    test "a start that arrives while the player is paused makes no sound" do
      playing(1)
      assert :ok = Player.pause(true)
      assert_receive %Events.Paused{}, 2000

      send(Player, :restart)
      Process.sleep(200)

      assert %{paused?: true, playing?: false} = Player.state()
      refute_receive %Events.Started{}, 500
    end
  end

  describe "a skip" do
    test "it moves the count that a person reads" do
      playing(1)

      assert :ok = Player.skip(30_000)

      # The player publishes a progress event each second as well, so the guard is
      # what tells the one that the skip caused from a tick that came before it.
      assert_receive %Events.Progress{position_ms: position} when position >= 30_000, 2000
    end

    test "a backward skip moves the count back" do
      playing(1)
      assert :ok = Player.skip(60_000)
      assert_receive %Events.Progress{position_ms: forward} when forward >= 60_000, 2000

      assert :ok = Player.skip(-15_000)

      # A tick of one second that came before the first skip still holds a count near
      # zero, so the guard names the band that the second skip lands in.
      assert_receive %Events.Progress{position_ms: back} when back >= 40_000 and back < 60_000,
                     2000

      assert back < forward
    end

    # The source measures the audio that it stepped over, and the player follows that
    # number. Nothing here turns a byte into a time.
    test "the count follows the source, and not the request" do
      playing(1)
      PlayingPipeline.moves(12_345)

      assert :ok = Player.skip(30_000)

      # A tick of one second carries a count near zero, so the guard names the band
      # that the source measured and the tick cannot reach.
      assert_receive %Events.Progress{position_ms: position}
                     when position >= 12_345 and position < 30_000,
                     2000
    end

    test "a live stream holds no skip" do
      Episodes.holds(live?: true)
      playing(1)

      assert {:error, :cannot_skip} = Player.skip(30_000)
    end

    test "a source that holds no skip gives an error" do
      Episodes.holds(capabilities: [:next, :previous])
      playing(1)

      assert {:error, :cannot_skip} = Player.skip(30_000)
    end

    # `PiFi.Player.AdtsFrame` reads AAC, so a track of that codec moves in the same
    # way that an episode of MP3 does.
    test "a track of AAC takes a skip" do
      Episodes.holds(format: :aac)
      playing(1)

      assert :ok = Player.skip(30_000)
    end

    # `PiFi.Player.FlacFrame` bisects the file, because a FLAC header names the
    # sample that its frame begins at and never the length of the frame.
    test "a track of FLAC takes a skip" do
      Episodes.holds(format: :flac)
      playing(1)

      assert :ok = Player.skip(30_000)
    end

    # **`flac` reads one stream from its own beginning**, so the reader cannot move
    # under it. A skip of such a codec builds the pipeline again, and the buffering
    # state is what a person sees while it does. See
    # `PiFi.Player.Pipeline.decoder_holds_stream?/1`.
    test "a skip of FLAC builds the pipeline again" do
      Episodes.holds(format: :flac)
      playing(1)

      assert :ok = Player.skip(30_000)

      assert_receive %Events.Buffering{}, 2000
      assert_receive %Events.Started{}, 2000
      assert %{playing?: true} = Player.state()
    end

    # MP3 keeps the pipeline, because `Membrane.MP3.MAD.Decoder` finds the next frame
    # by itself. A restart would cost a person the silence of a start for nothing.
    test "a skip of MP3 keeps the pipeline" do
      playing(1)

      # The play published one of these before the sound began, and `playing/1` waits
      # for the sound and leaves it. A second one would be the pipeline of a restart.
      assert_received %Events.Buffering{}

      assert :ok = Player.skip(30_000)

      refute_receive %Events.Buffering{}, 500
    end

    # `PiFi.Player.Skip.frames/1` names the codecs that this firmware reads the
    # frames of, and Ogg Vorbis is not one of them.
    test "a format that holds no frame reader gives an error" do
      Episodes.holds(format: :vorbis)
      playing(1)

      assert {:error, :cannot_skip} = Player.skip(30_000)
    end

    # A live stream has no file to move inside, and `PiFi.Player.FileSource` is the
    # element that moves.
    test "a transport that reads no file gives an error" do
      Episodes.holds(transport: :http)
      playing(1)

      assert {:error, :cannot_skip} = Player.skip(30_000)
    end

    test "a track that makes no sound holds no skip" do
      playing(1)
      assert :ok = Player.pause(true)
      assert_receive %Events.Paused{}, 2000

      assert {:error, :not_playing} = Player.skip(30_000)
    end

    test "nothing selected holds no skip" do
      assert {:error, :not_playing} = Player.skip(30_000)
    end
  end

  # A jog wheel goes limp when there is nothing to move through, so the player says
  # when a skip could land and when it no longer can. See `PiFi.Event.Hint.Scrub`.
  describe "the scrub hint" do
    setup do
      :ok = Event.subscribe(:hint)
      :ok
    end

    test "a track that takes a skip says so, and a pause takes it away" do
      playing(1)

      assert_receive %Hint.Scrub{available?: true}, 2000
      assert Player.scrubbable?()

      assert :ok = Player.pause(true)
      assert_receive %Hint.Scrub{available?: false}, 2000
      refute Player.scrubbable?()
    end

    test "a live stream takes no skip, so it never says one could land" do
      Episodes.holds(live?: true)
      playing(1)

      refute_receive %Hint.Scrub{available?: true}, 500
      refute Player.scrubbable?()
    end

    # The progress events of a track that plays run through the same place, and a knob
    # must not wake once a second for an answer that didn't change.
    test "it says it once, and not on each progress event" do
      playing(1)
      assert_receive %Hint.Scrub{available?: true}, 2000

      refute_receive %Hint.Scrub{}, 2500
    end
  end
end
