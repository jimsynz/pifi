defmodule PiFi.Peripheral.PiTft.ScreenTest do
  use ExUnit.Case, async: true

  alias Emerge.UI.Background
  alias PiFi.Peripheral.PiTft.Screen
  alias PiFi.Screen.{Battery, Network, Style}
  alias PiFi.Test.Drawing
  alias PiFi.Test.Tree

  # One flat red picture of 8 by 8 pixels. A flat colour is what makes a measurement of
  # the pixels mean something: every place that the picture covers holds one value.
  @red_png Base.decode64!(
             "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAICAIAAABLbSncAAAAEUlEQVR4nGO4o6GBFTEMLQkAe3tLAfuiUfAAAAAASUVORK5CYII="
           )

  describe "headline/1" do
    test "a track gives its title, whatever the state" do
      assert Screen.headline(%{Screen.new() | state: :playing, title: "Waiata"}) == "Waiata"
      assert Screen.headline(%{Screen.new() | state: :paused, title: "Waiata"}) == "Waiata"
    end

    test "a device that plays nothing names itself, so a person knows it is awake" do
      assert Screen.headline(Screen.new()) == "PiFi"
      assert Screen.headline(%{Screen.new() | device_name: "Kitchen"}) == "Kitchen"
    end

    test "a state with no title says the state in words" do
      assert Screen.headline(%{Screen.new() | state: :buffering}) == "Buffering"
      assert Screen.headline(%{Screen.new() | state: :playing}) == "Nothing is playing"
    end

    test "a failure says what went wrong, and says Failed when it has no reason" do
      assert Screen.headline(%{Screen.new() | state: :failed, message: "no route"}) == "no route"
      assert Screen.headline(%{Screen.new() | state: :failed}) == "Failed"
    end
  end

  describe "status_text/1" do
    test "tells a person which state the player is in" do
      assert Screen.status_text(%{Screen.new() | state: :playing}) == "Playing"
      assert Screen.status_text(%{Screen.new() | state: :paused}) == "Paused"
      assert Screen.status_text(%{Screen.new() | state: :failed}) == "Failed"
    end

    test "says live for a stream with no end" do
      view = %{Screen.new() | state: :playing, live?: true}

      assert Screen.status_text(view) == "Live"
    end

    test "counts the buffer while it fills" do
      view = %{Screen.new() | state: :buffering, percent: 42}

      assert Screen.status_text(view) == "Buffering 42%"
    end

    test "says paused before it says live, because a person needs the control first" do
      view = %{Screen.new() | state: :paused, live?: true}

      assert Screen.status_text(view) == "Paused"
    end
  end

  describe "stopped/1" do
    # A person who stopped the music reads the name of the device and the charge of the
    # cell. Neither one belongs to the track that went.
    test "it clears the track and keeps the device and the hardware" do
      playing = %{
        Screen.new()
        | state: :playing,
          title: "The Detail",
          position_ms: 512_000,
          duration_ms: 1_284_000,
          battery_percent: 42,
          low_battery?: true,
          device_name: "Kitchen",
          splash_path: "/root/cache/artwork/abc.thumbnail"
      }

      stopped = Screen.stopped(playing)

      assert stopped.state == :stopped
      assert stopped.title == nil
      assert stopped.position_ms == 0
      assert stopped.battery_percent == 42
      assert stopped.low_battery?
      assert stopped.device_name == "Kitchen"
      assert stopped.splash_path == "/root/cache/artwork/abc.thumbnail"
    end
  end

  describe "the picture of the idle screen" do
    setup [:splash_file]

    test "it fills the screen, and the name reads over it", %{path: path, assets: assets} do
      {width, height} = Screen.size()
      view = %{Screen.new() | device_name: "Kitchen", splash_path: path}

      pixels =
        view
        |> Screen.render()
        |> Drawing.pixels(width, height, assets)

      assert byte_size(pixels) == width * height * 4

      # **This one measures the pixels on purpose.** The claim is that light text reads
      # over any picture, and that is a claim about contrast and not about the layout.
      # The picture is one flat red, so a row above the card holds it, and the card at
      # the foot is dark enough to read light text on.
      assert {red, _green, _blue} = pixel(pixels, width, 4, 40)
      assert red > 150

      # The card stands away from the glass by 8, so the picture shows in the margin
      # and the card itself is a few pixels in from it.
      assert {red, green, blue} = pixel(pixels, width, 14, height - 14)
      assert red < 90 and green < 90 and blue < 90
    end

    # A track that plays holds the picture of that track, and the splash belongs to the
    # moment when the device plays nothing.
    test "a track that plays draws the layout of a track", %{path: path, assets: assets} do
      {width, height} = Screen.size()

      view = %{
        Screen.new()
        | state: :playing,
          title: "Tiny Ruins",
          device_name: "Kitchen",
          splash_path: path
      }

      pixels =
        view
        |> Screen.render()
        |> Drawing.pixels(width, height, assets)

      assert {red, green, blue} = pixel(pixels, width, 160, 120)
      assert red < 40 and green < 40 and blue < 40
    end
  end

  describe "the artwork of a track" do
    setup [:splash_file]

    # The size of the cover is the whole point of this layout, so this measures the
    # pixels. The picture is one flat red, and every edge of the glass must show it.
    test "it covers the glass, and the card sits over the foot of it", context do
      {width, height} = Screen.size()

      pixels =
        %{playing() | artwork_path: context.path}
        |> Screen.render()
        |> Drawing.pixels(width, height, context.assets)

      for {x, y} <- [{1, 1}, {width - 2, 1}, {160, 80}, {1, height - 2}, {width - 2, height - 2}] do
        assert {red, _green, _blue} = pixel(pixels, width, x, y)
        assert red > 150, "no artwork at #{x}, #{y}"
      end

      assert {red, green, blue} = pixel(pixels, width, 14, height - 14)
      assert red < 90 and green < 90 and blue < 90
    end

    # `PiFi.Event.Player.MetadataChanged` moves no state, so one that arrives after a stop
    # leaves a stopped view with the title and the cover of the old track.
    test "a device that plays nothing draws neither the cover nor the title" do
      view = %{
        playing()
        | state: :stopped,
          artwork_path: "/cover.png",
          splash_path: "/splash.png"
      }

      tree = Screen.render(%{view | device_name: "Kitchen"})

      assert Tree.find_by(tree, &(&1.attrs[:background] == cover("/splash.png")))
      assert Tree.texts(tree) == ["Kitchen"]
    end

    # A podcast episode has a long title and its show can have a long name, and the card
    # must not grow until it hides the cover and pushes the bar off the glass.
    test "a long title leaves the artwork and the bar on the glass", context do
      {width, height} = Screen.size()
      long = String.duplicate("A long title. ", 40)

      pixels =
        %{playing() | title: long, subtitle: long, artwork_path: context.path}
        |> Screen.render()
        |> Drawing.pixels(width, height, context.assets)

      assert {red, _green, _blue} = pixel(pixels, width, 160, 90)
      assert red > 150

      # The bar is the last thing in the card, 9 pixels tall and 10 above its border.
      assert {red, _green, blue} = pixel(pixels, width, 40, height - 24)
      assert blue > 150 and red < 90
    end

    # Emerge spaces an empty child too, so an empty subtitle and an empty bar would leave
    # a gap under the name.
    test "a card with one line holds no empty part" do
      tree = Screen.render(%{Screen.new() | device_name: "Kitchen"})
      card = Tree.find_by(tree, &(&1.attrs[:background] == Style.panel_over_art()))

      assert [_name] = card.children
    end

    test "a device with no name of its own draws no card over the mark of the product" do
      tree = Screen.render(%{Screen.new() | splash_path: "/splash.png"})

      assert Tree.texts(tree) == []
    end

    defp cover(path) do
      {:background, background} = Background.image({:path, path}, fit: :cover)

      background
    end
  end

  describe "the foot of the card" do
    # The card is 320 less its margin, padding and border, and the bar loses its own
    # border from that.
    test "a track that reached its end fills the bar and no more" do
      tree = Screen.render(%{playing() | position_ms: 9_000_000})

      assert %{attrs: %{width: {:px, 276}}} = filled(tree, Style.cyan())
    end

    test "a track draws the point and the end of it" do
      texts = playing() |> Screen.render() |> Tree.texts()

      assert "8:32" in texts
      assert "21:24" in texts
    end

    test "a live stream draws the time and no bar" do
      tree = Screen.render(%{playing() | live?: true, duration_ms: nil})

      assert "8:32" in Tree.texts(tree)
      refute filled(tree, Style.cyan())
    end

    test "the level takes the place of the times while a person sets it" do
      tree = Screen.render(%{playing() | volume_percent: 40})

      assert "40%" in Tree.texts(tree)
      refute "8:32" in Tree.texts(tree)
      assert filled(tree, Style.amber())
      refute filled(tree, Style.cyan())
    end

    defp filled(tree, colour), do: Tree.find_by(tree, &(&1.attrs[:background] == colour))
  end

  # **A mark that is there at all is the signal**, and the colour says which fault. See
  # `PiFi.Screen.Network`.
  # **A mark that is there at all is the signal.** Which colour belongs to which fault
  # is the business of `PiFi.Screen.Network`, and the test of that module names it, so
  # this asks only whether the screen draws the mark and whether it draws the battery.
  # See `PiFi.Test.Tree`.
  describe "what the hardware says" do
    test "a network that carries the music draws no mark" do
      refute mark?(:internet)
      refute mark?(nil)
    end

    test "a device with no way out of its network draws a mark" do
      assert mark?(:lan)
    end

    test "a device with no network at all draws a mark" do
      assert mark?(:disconnected)
    end

    test "a device with a cell draws the charge of it" do
      assert Tree.shows?(Screen.render(view_with(:internet)), Battery.render(94, false))
    end

    # **A device on the mains draws no battery at all.** It has no gauge, so a battery
    # at 0 would be a lie.
    test "a device with no cell draws no battery" do
      view = %{view_with(:internet) | battery_percent: nil}

      refute Enum.any?(0..100, &Tree.shows?(Screen.render(view), Battery.render(&1, false)))
    end

    # A stop clears the track. What the hardware says is not the track.
    test "a stop keeps what the network says" do
      stopped = Screen.stopped(%{Screen.new() | state: :playing, network: :lan})

      assert stopped.network == :lan
    end

    # A device on the mains has no gauge, and its router can still be off.
    test "the idle screen of a device with no gauge still draws the mark" do
      view = %{
        Screen.new()
        | device_name: "Kitchen",
          splash_path: "/nowhere/splash.thumbnail",
          battery_percent: nil,
          network: :disconnected
      }

      assert Tree.shows?(Screen.render(view), Network.render(:disconnected))
    end

    defp view_with(network) do
      %{
        Screen.new()
        | state: :playing,
          title: "Tiny Ruins",
          battery_percent: 94,
          network: network
      }
    end

    defp mark?(network) do
      tree = network |> view_with() |> Screen.render()

      Enum.any?([:lan, :disconnected], &Tree.shows?(tree, Network.render(&1)))
    end
  end

  # **The menu takes the whole screen**, because a list needs the rows. The event
  # carries the whole level and this screen draws the rows that fit.
  describe "the menu" do
    defp menu_view(rows, index) do
      %{
        Screen.new()
        | menu: %{
            title: "Playlists",
            rows: Enum.map(rows, &%{title: &1, subtitle: nil, kind: :open}),
            index: index,
            depth: 1
          }
      }
    end

    defp menu_pixels(view) do
      {width, height} = Screen.size()

      view
      |> Screen.render()
      |> Drawing.pixels(width, height)
    end

    test "it draws a level at the size of the screen" do
      {width, height} = Screen.size()

      assert byte_size(menu_pixels(menu_view(["Alpha", "Bravo"], 0))) == width * height * 4
    end

    # A person reads this screen across a room, so the row that they are on draws a
    # band and not a colour of the text alone.
    test "the row that a person is on draws a band" do
      first = menu_pixels(menu_view(["Alpha", "Bravo"], 0))
      second = menu_pixels(menu_view(["Alpha", "Bravo"], 1))

      refute first == second
    end

    # **The window holds still while it can.** A list that scrolled on every press would
    # move under a person who is reading it.
    test "a level of more rows than fit draws a window of them" do
      rows = Enum.map(1..40, &"Row #{&1}")

      {width, height} = Screen.size()

      for index <- [0, 5, 20, 39] do
        assert byte_size(menu_pixels(menu_view(rows, index))) == width * height * 4
      end

      refute menu_pixels(menu_view(rows, 0)) == menu_pixels(menu_view(rows, 39))
    end

    test "a level of no rows still draws" do
      {width, height} = Screen.size()

      assert byte_size(menu_pixels(menu_view([], 0))) == width * height * 4
    end

    # A row that leads somewhere, a row that plays and a row that acts on the device
    # each draw their own mark.
    test "each kind of row draws" do
      view = %{
        Screen.new()
        | menu: %{
            title: "Menu",
            rows: [
              %{title: "Now playing", subtitle: nil, kind: :do},
              %{title: "Internet radio", subtitle: nil, kind: :open},
              %{title: "Alpha", subtitle: "MP3, 128 kbps", kind: :play}
            ],
            index: 1,
            depth: 0
          }
      }

      {width, height} = Screen.size()

      assert byte_size(menu_pixels(view)) == width * height * 4
    end

    # **An album is chosen by its artist as much as by its name**, and the source gives
    # the artist as the subtitle of the row.
    test "a row draws its subtitle under the title" do
      texts = album_view(["Moana"], 0) |> Screen.render() |> Tree.texts()

      assert "Moana" in texts
      assert "Artist of Moana" in texts
    end

    # A row with a subtitle takes two lines, so the window holds four of them and not six.
    test "a level with subtitles draws a window of four rows" do
      texts = album_view(Enum.map(1..10, &"Album #{&1}"), 0) |> Screen.render() |> Tree.texts()

      assert "Album 4" in texts
      refute "Album 5" in texts
    end

    test "a level with no subtitles draws a window of six rows" do
      texts = menu_view(Enum.map(1..10, &"Row #{&1}"), 0) |> Screen.render() |> Tree.texts()

      assert "Row 6" in texts
      refute "Row 7" in texts
    end

    test "a level of four rows with subtitles fits the screen" do
      {width, height} = Screen.size()
      view = album_view(Enum.map(1..4, &"Album #{&1}"), 3)

      assert byte_size(menu_pixels(view)) == width * height * 4
    end

    defp album_view(titles, index) do
      rows = Enum.map(titles, &%{title: &1, subtitle: "Artist of #{&1}", kind: :open})

      %{Screen.new() | menu: %{title: "Recently added", rows: rows, index: index, depth: 2}}
    end

    # A title that is longer than the screen must not push the mark off the row.
    test "a title that is far longer than the screen still draws" do
      {width, height} = Screen.size()
      long = String.duplicate("A long name. ", 40)

      assert byte_size(menu_pixels(menu_view([long], 0))) == width * height * 4
    end
  end

  describe "render/1" do
    test "draws every state at the size of the screen" do
      {width, height} = Screen.size()

      for view <- views() do
        pixels =
          view
          |> Screen.render()
          |> Drawing.pixels(width, height)

        assert byte_size(pixels) == width * height * 4
      end
    end

    test "a title that is far longer than the screen still draws" do
      {width, height} = Screen.size()
      view = %{Screen.new() | state: :playing, title: String.duplicate("A long title. ", 40)}

      pixels =
        view
        |> Screen.render()
        |> Drawing.pixels(width, height)

      assert byte_size(pixels) == width * height * 4
    end

    test "a position past the duration does not draw a bar wider than the screen" do
      {width, height} = Screen.size()
      view = %{Screen.new() | state: :playing, position_ms: 900_000, duration_ms: 60_000}

      pixels =
        view
        |> Screen.render()
        |> Drawing.pixels(width, height)

      assert byte_size(pixels) == width * height * 4
    end
  end

  # **The screen reads no colour of the artwork**, so the chip of a state holds one
  # colour whatever the cover is. See `PiFi.Screen.Style.state_colour/1`.
  describe "the chip of the state" do
    test "it says what the player is doing" do
      for {state, word} <- [
            {:playing, "PLAYING"},
            {:paused, "PAUSED"},
            {:failed, "FAILED"}
          ] do
        view = %{Screen.new() | state: state, title: "The Detail"}

        assert word in Tree.texts(Screen.render(view)), "#{state} draws no #{word}"
      end
    end

    # A person who reads this screen across a room reads the block of colour first, so
    # the colour of a chip must not move with the track that plays.
    test "two tracks of the one state draw the one chip" do
      playing = %{Screen.new() | state: :playing, title: "The Detail"}

      assert chip(playing) == chip(%{playing | title: "Black Sheep", subtitle: "RNZ"})
    end

    # The card names the device in that moment, and there is no state to add to it.
    test "a device that plays nothing draws no chip" do
      assert Tree.texts(Screen.render(%{Screen.new() | device_name: "Kitchen"})) == ["Kitchen"]
    end

    defp chip(view) do
      Tree.find_by(
        Screen.render(view),
        &(&1.attrs[:background] == Style.state_colour(view.state))
      )
    end
  end

  defp playing do
    %{
      Screen.new()
      | state: :playing,
        title: "The Detail",
        subtitle: "RNZ",
        position_ms: 512_000,
        duration_ms: 1_284_000
    }
  end

  # Emerge refuses a runtime path by its extension, so the file carries the name that
  # the cache gives a thumbnail. See `PiFi.Screen.Renderer.assets/0`.
  defp splash_file(_context) do
    directory = Path.join(System.tmp_dir!(), "splash_#{:erlang.unique_integer([:positive])}")
    path = Path.join(directory, "splash.thumbnail")

    File.mkdir_p!(directory)
    File.write!(path, @red_png)
    on_exit(fn -> File.rm_rf(directory) end)

    assets = [runtime_paths: [enabled: true, allowlist: [directory], extensions: [".thumbnail"]]]

    %{path: path, assets: assets}
  end

  defp pixel(pixels, width, x, y) do
    offset = (y * width + x) * 4
    <<_::binary-size(^offset), red, green, blue, _alpha, _rest::binary>> = pixels

    {red, green, blue}
  end

  defp views do
    [
      Screen.new(),
      %{Screen.new() | state: :buffering, percent: 42, title: "Concert FM", live?: true},
      %{
        Screen.new()
        | state: :playing,
          title: "RNZ National",
          subtitle: "Checkpoint",
          live?: true
      },
      %{
        Screen.new()
        | state: :playing,
          title: "The Detail",
          subtitle: "RNZ",
          position_ms: 512_000,
          duration_ms: 1_284_000
      },
      %{Screen.new() | state: :paused, title: "The Detail", position_ms: 512_000},
      %{Screen.new() | state: :failed, message: "The stream did not answer"}
    ]
  end
end
