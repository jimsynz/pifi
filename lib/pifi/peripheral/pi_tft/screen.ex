defmodule PiFi.Peripheral.PiTft.Screen do
  @moduledoc """
  The now playing view of the PiTFT, as an Emerge tree.

  This module owns the layout of a 320 by 240 screen and nothing else. It reads a
  `t:view/0`, which is what `PiFi.Peripheral.PiTft` builds from the events of the
  `:player` topic, and it returns a tree. It talks to no hardware and it runs no
  process, so a test draws it to a PNG and a person looks at the file.

  **The artwork fills the screen, and a card across the foot carries the words.** You
  read this screen from a chair, across a room. An earlier version drew the cover as a
  thumbnail of 118 pixels beside the title. That was fine on a bench, and from across
  the room nobody could make the cover out.

  `PiFi.Peripheral.PirateAudio.Screen` draws the same layout on a square glass, and its
  moduledoc says why the card is flat and near opaque. The idle screen is this layout as
  well, with the splash in the place of the cover. See `PiFi.Screen.Style` for the
  colours, the type and the edges that every part of this screen takes.

  A level of the menu comes from `PiFi.DeviceUi`, which owns the list and the selected
  index. This module draws the rows of it that fit.
  """

  use Emerge.UI

  alias Emerge.UI.{Background, Border, Font}
  alias PiFi.Device.Identity
  alias PiFi.Screen.{Badge, Bar, Battery, Clock, Network, Row, Style}

  @width 320
  @height 240

  # **How many rows of a level this panel draws.** A row is 19 pixels of text in a band
  # of 5 above and below, and the head takes 21 of the 240. Six rows leave the list
  # reading as a list and each line reading from a chair.
  #
  # **A row with a subtitle takes a second line, so a level that has one draws four.**
  # An album with no artist beside it is a name that a person can't choose by, and a
  # level of albums is where the menu is used most. A level with no subtitle at all, such
  # as the root, keeps the six.
  @menu_rows 6
  @menu_rows_with_subtitles 4

  # The card stands this far from the edge of the glass, and the offset shadow falls into
  # that space.
  @card_margin 8

  # The space between the border of the card and the words inside it.
  @card_padding 10

  # What Emerge gives one line of the title and one of the subtitle, in pixels. A change
  # of either font size needs a new measurement.
  @title_line 22
  @subtitle_line 20

  @typedoc """
  What the screen draws.

  `state` decides the whole picture. `:stopped` shows the name of the device,
  because a person who sees nothing else needs to know that the device is awake.

  `device_name` is that name, and `splash_path` is the disk path of the picture that a
  person chose for that moment, or `nil` for a device with none. A device with a
  picture draws it over the whole screen, and the name sits in a card at the foot of
  it. See `PiFi.Device.Identity`.

  `artwork_path` is the disk path of a thumbnail image, or `nil` for no artwork.
  The path must be absolute and allowed by Emerge's runtime paths configuration.

  **This screen reads no colour of the artwork.** The palette of the product holds six
  colours and each one means one thing, so a bar that took the colour of the cover
  would mean nothing at all. `PiFi.Artwork.Accent` stays for the web page, which has
  the room to give a colour a place of its own. See `PiFi.Screen.Style`.
  """
  @type view :: %{
          state: :stopped | :buffering | :playing | :paused | :failed,
          device_name: String.t(),
          splash_path: String.t() | nil,
          title: String.t() | nil,
          subtitle: String.t() | nil,
          message: String.t() | nil,
          artwork_path: String.t() | nil,
          live?: boolean(),
          battery_percent: 0..100 | nil,
          low_battery?: boolean(),
          percent: 0..100,
          position_ms: non_neg_integer(),
          duration_ms: pos_integer() | nil,
          network: Network.connection() | nil,
          volume_percent: 0..100 | nil,
          menu: menu() | nil
        }

  @typedoc """
  The level of the menu that a person is on, or `nil` for a screen that draws what
  plays.

  It is `PiFi.Event.View.MenuShown` as this screen keeps it. **The event carries the
  whole level, and this screen draws the rows that fit**, because the number that fits
  is a fact about this panel and about no other one.
  """
  @type menu :: %{
          title: String.t(),
          rows: [PiFi.Event.View.MenuShown.row()],
          index: non_neg_integer(),
          depth: non_neg_integer()
        }

  @doc "The size that this screen draws at."
  @spec size() :: {pos_integer(), pos_integer()}
  def size, do: {@width, @height}

  @doc "A view that shows nothing playing."
  @spec new() :: view()
  def new do
    %{
      state: :stopped,
      device_name: Identity.default_name(),
      splash_path: nil,
      title: nil,
      subtitle: nil,
      message: nil,
      artwork_path: nil,
      live?: false,
      battery_percent: nil,
      low_battery?: false,
      percent: 0,
      position_ms: 0,
      duration_ms: nil,
      network: nil,
      volume_percent: nil,
      menu: nil
    }
  end

  @doc """
  The view that a stop leaves.

  A stop clears the track. It clears neither what the hardware says nor what the device
  is called, so the charge of the cell, the name and the picture stay.
  """
  @spec stopped(view()) :: view()
  def stopped(view) do
    %{
      new()
      | battery_percent: view.battery_percent,
        low_battery?: view.low_battery?,
        device_name: view.device_name,
        splash_path: view.splash_path,
        network: view.network,
        volume_percent: view.volume_percent,
        menu: view.menu
    }
  end

  @doc "Draw one view."
  @spec render(view()) :: Emerge.tree()
  def render(%{menu: %{} = menu} = view), do: menu(view, menu)

  def render(view) do
    el(
      [width(px(@width)), height(px(@height)), field(view)],
      column([width(fill()), height(fill())], [top_row(view), spacer(), panel(view)])
    )
  end

  # **The menu takes the whole screen, because a list needs the rows.** A person in a
  # list is choosing, and the track that plays is one press away.
  #
  # The head names the level, so a person who moved three levels down reads where they
  # are. The battery and the network sit beside it, because the hardware says the same
  # thing wherever a person is.
  defp menu(view, menu) do
    column(
      [
        width(px(@width)),
        height(px(@height)),
        padding(12),
        spacing(8),
        Background.color(Style.ground())
      ],
      [menu_head(view, menu), menu_rows(menu)]
    )
  end

  defp menu_head(view, menu) do
    Row.ends(
      [
        el(
          Style.display(13) ++ [Font.color(Style.ink_dim())],
          text(String.upcase(menu.title))
        )
      ],
      [network(view), battery(view)],
      spacing: 8
    )
  end

  # **The window moves with the row that a person is on, and it holds still while it
  # can.** A list that scrolled on every press would move under a person who is reading
  # it, so the row stays where it is until it reaches the last line of the window.
  defp menu_rows(menu) do
    window = window_of(menu.rows)
    start = start_of(menu, window)

    column(
      [width(fill()), height(fill()), spacing(2)],
      menu.rows
      |> Enum.slice(start, window)
      |> Enum.with_index(start)
      |> Enum.map(fn {row, index} -> menu_row(row, index == menu.index) end)
    )
  end

  defp window_of(rows) do
    if Enum.any?(rows, & &1.subtitle), do: @menu_rows_with_subtitles, else: @menu_rows
  end

  defp start_of(%{rows: rows, index: index}, window) do
    last = Kernel.max(length(rows) - window, 0)

    index |> Kernel.-(window - 2) |> Kernel.max(0) |> Kernel.min(last)
  end

  # The row that a person is on draws a block of colour, because a colour of the text
  # alone is not enough for a person who reads this screen across a room.
  #
  # **The block is cyan, which this firmware gives the thing that a person acts on.**
  # The hard border and the offset shadow lift that one row off the list, which is what
  # the style of the product does for a control of a web page. See `PiFi.Screen.Style`.
  defp menu_row(row, on?) do
    Row.ends(
      [
        column([width(fill()), spacing(2)], [
          el(
            Style.display(15) ++ [Font.color(if(on?, do: Style.ground(), else: Style.ink()))],
            text(row.title)
          ),
          menu_subtitle(row.subtitle, on?)
        ])
      ],
      [menu_mark(row.kind, on?)],
      spacing: 8
    )
    |> then(fn line -> el(menu_row_style(on?), line) end)
  end

  # The dim ink of a subtitle on the cyan band of the row that a person is on would be
  # cyan on cyan, so that row draws it in the ground colour as it does its title.
  defp menu_subtitle(nil, _on?), do: none()

  defp menu_subtitle(subtitle, on?) do
    el(
      [Font.size(12), Font.color(if(on?, do: Style.ground(), else: Style.ink_dim()))],
      text(subtitle)
    )
  end

  defp menu_row_style(true) do
    [width(fill()), padding_xy(7, 4), Background.color(Style.cyan())] ++
      Style.edge() ++ [Style.offset(size: :sm)]
  end

  defp menu_row_style(false) do
    [width(fill()), padding_xy(7, 4), Border.width(2), Border.color(color_rgba(0, 0, 0, 0))]
  end

  # A row that leads somewhere draws a chevron, a row that plays draws a triangle, and a
  # row that acts on the device draws nothing: the word is the whole of it.
  defp menu_mark(:open, on?) do
    el([Font.size(15), Font.color(mark_colour(on?))], text(">"))
  end

  defp menu_mark(:play, on?) do
    el([Font.size(15), Font.color(mark_colour(on?))], text("\u25B6"))
  end

  defp menu_mark(_kind, _on?), do: none()

  defp mark_colour(true), do: Style.ground()
  defp mark_colour(false), do: Style.ink_dim()

  @doc """
  The word in the chip at the head of the screen.

  A live stream says so, because a duration cannot say it and a person wants to
  know that there is nothing to skip.
  """
  @spec status_text(view()) :: String.t()
  def status_text(%{state: :failed}), do: "Failed"
  def status_text(%{state: :buffering, percent: percent}), do: "Buffering #{percent}%"
  def status_text(%{state: :paused}), do: "Paused"
  def status_text(%{live?: true}), do: "Live"
  def status_text(_view), do: "Playing"

  @doc """
  The line that a person reads first.

  A track gives its title. A track with none, and a device that plays nothing, say the
  state in words instead, because an empty card tells a person nothing at all.
  """
  @spec headline(view()) :: String.t()
  def headline(%{state: :stopped} = view), do: view.device_name
  def headline(%{title: title}) when is_binary(title), do: title
  def headline(%{state: :failed} = view), do: view.message || "Failed"
  def headline(%{state: :buffering}), do: "Buffering"
  def headline(_view), do: "Nothing is playing"

  # **A cover is square and this glass is not**, so `:cover` cuts an eighth of it from
  # the top and from the foot. The card hides the foot in any case, and a cover that fit
  # the height would leave a strip of ground down each side.
  #
  # The splash comes first, because metadata that arrives after a stop can put the cover
  # of the old track back in the view.
  defp field(%{state: :stopped, splash_path: path}) when is_binary(path),
    do: Background.image({:path, path}, fit: :cover)

  defp field(%{artwork_path: path}) when is_binary(path),
    do: Background.image({:path, path}, fit: :cover)

  defp field(_view), do: Background.color(Style.ground())

  # The picture takes every row that the words leave.
  defp spacer, do: el([width(fill()), height(fill())], none())

  # The chip sits on the left and what the hardware says on the right. The two marks of
  # the hardware sit bare on the picture, for the reason that `PiFi.Screen.Badge` gives.
  defp top_row(view) do
    Row.ends([status(view)], [network(view), battery(view)],
      padding: {12, 10},
      spacing: 8
    )
  end

  # **A device that plays nothing draws no chip.** The card or the mark of the product
  # names the device in that moment, and there is no state to add to it.
  defp status(%{state: :stopped}), do: none()

  defp status(view) do
    Badge.render(
      el(
        Style.display(12) ++ [Font.color(Style.ground())],
        text(String.upcase(status_text(view)))
      ),
      fill: Style.state_colour(view.state),
      padding: {7, 2}
    )
  end

  # **A network that carries the music draws nothing.** A person whose music plays needs
  # no mark that says so. `PiFi.Screen.Network` gives nothing for that state,
  # so this needs no test of its own.
  #
  # It sits beside the battery, because both say what the hardware is doing and a person
  # looks in one place for that.
  defp network(view) do
    el([center_y()], Network.render(view.network))
  end

  # **A device on the mains draws no battery at all.** It has no gauge, so it publishes
  # no charge, and a battery at 0 would be a lie. See `PiFi.Peripheral.Battery`.
  defp battery(%{battery_percent: nil}), do: none()

  defp battery(view) do
    el([center_y()], Battery.render(view.battery_percent, view.low_battery?))
  end

  # **A device that no person named draws no card over the mark of the product.** The
  # mark carries the name of the product already, so a card would write the same word
  # twice and cut the mark in half while it did. See
  # `PiFi.Peripheral.PirateAudio.Screen`, which leaves it out for the same reason.
  defp panel(%{state: :stopped, splash_path: path} = view) when is_binary(path) do
    if view.device_name == Identity.default_name(), do: none(), else: card(view)
  end

  defp panel(view), do: card(view)

  # The card stands away from three edges of the glass, so the offset shadow has room to
  # fall.
  defp card(view) do
    el(
      [width(fill()), padding_each(0, @card_margin, @card_margin, @card_margin)],
      column(
        [
          width(fill()),
          padding(@card_padding),
          spacing(5),
          Background.color(Style.panel_over_art())
        ] ++ Style.edge() ++ [Style.offset()],
        parts(view)
      )
    )
  end

  # Emerge puts the spacing of a column around an empty child too, so a card that kept
  # the parts it has no words for would show a gap at the foot.
  defp parts(view) do
    Enum.reject([title(view), subtitle(view), progress(view)], &(&1 == none()))
  end

  # `paragraph/2` wraps, and `el/2` with `text/1` does not. A title of a podcast
  # episode is long, and a title that does not wrap goes past the edge of the glass.
  # **A title keeps the case that the track gave it, and a label is in capitals.** The
  # display face is wide, and a capital of it is wider still: `Superheavy,
  # Supercritical` in capitals at this size runs off the glass, where the same words in
  # the case of the track fit the card. Capitals are for `PLAYING` and `VOLUME`,
  # which this module writes and which are short by rule.
  defp title(view) do
    at_most(
      title_lines(view) * @title_line,
      paragraph([width(fill()), Font.color(Style.ink())] ++ Style.display(20), [
        text(headline(view))
      ])
    )
  end

  # A fault with no track puts its reason here, and the end of a reason is often the
  # useful part. Six lines is the most that fits under the chip with the volume showing.
  defp title_lines(%{title: nil}), do: 6
  defp title_lines(_view), do: 2

  defp subtitle(%{state: :stopped}), do: none()
  defp subtitle(%{subtitle: nil}), do: none()

  defp subtitle(view) do
    at_most(
      @subtitle_line,
      paragraph([width(fill()), Font.size(16), Font.color(Style.ink_dim())], [
        text(view.subtitle)
      ])
    )
  end

  # **The card grows up from the foot, so its words need a limit.** The title of a
  # podcast episode can run to six lines, and with no limit it hid the artwork and pushed
  # the bar off the glass. Emerge cuts what falls outside a bounded height. It has no
  # ellipsis, so the text stops at the end of a line.
  defp at_most(pixels, words) do
    el([width(fill()), height(min(px(pixels), shrink()))], words)
  end

  # **The times sit with the bar and not in the row at the head.** The bar says how much
  # of the track is left at a glance, and the numbers say how much that is, so a person
  # who wants the second reads it where they already looked for the first. An earlier
  # version put them beside the battery, three rows away from the thing that they
  # measure.
  #
  # **The level takes the place of the whole of that while a person sets it.** A person
  # holding a button is looking for the number, and a second bar would ask them which
  # one moved. The progress comes back when the level goes.
  #
  # Amber is the second colour of the mark, where the place of the track takes cyan, so
  # a person reads at a glance that this bar is not the place of the track.
  defp progress(%{volume_percent: percent}) when is_integer(percent) do
    column([width(fill()), spacing(5)], [
      Row.ends([label("VOLUME")], [label("#{percent}%")]),
      bar(percent / 100, Style.amber())
    ])
  end

  # A device that plays nothing has no time to show, and a fault has none that means
  # anything.
  defp progress(%{state: :stopped}), do: none()
  defp progress(%{state: :failed}), do: none()

  # A live stream shows the time from the start of it, and it has no end and no bar.
  defp progress(%{duration_ms: nil} = view), do: label(Clock.text(view.position_ms))

  defp progress(view) do
    column([width(fill()), spacing(5)], [times(view), bar(played(view), Style.cyan())])
  end

  defp times(view) do
    Row.ends([label(Clock.text(view.position_ms))], [label(Clock.text(view.duration_ms))])
  end

  # The times and the word `VOLUME` are labels and not prose, so they take the display
  # face, in the way that the labels of the website do.
  defp label(words) do
    el(Style.display(12) ++ [Font.color(Style.ink_dim())], text(words))
  end

  # The bar sits inside the padding and the border of the card, and the card inside the
  # margin of the glass, so it is that much narrower than the glass. `PiFi.Screen.Bar`
  # draws the two rectangles and it sets the least width of the part that is full.
  defp bar(part, colour) do
    Bar.render(part,
      width: @width - 2 * (@card_margin + @card_padding + 2),
      height: 9,
      track: Style.ground(),
      fill: colour
    )
  end

  # `use Emerge.UI` brings its own `min/2`, which builds a layout constraint and not a
  # number, so this names the `Kernel` one.
  defp played(view), do: Kernel.min(view.position_ms, view.duration_ms) / view.duration_ms
end
