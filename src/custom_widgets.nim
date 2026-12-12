import std/[math, strutils]
import nuigi
from nuigi/widgets import button
from nuigi/layout/flex import flex

{.push gcsafe.}
{.push raises: [].}

const
  SmallIconSvgOpen* = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\">" &
    "<path fill=\"none\" stroke=\"white\" stroke-width=\"1.8\" " &
    "stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\""
  SmallIconSvgClose* = "\"/></svg>"

proc smallIconSvg*(path: string): string =
  ## Wraps stroke path data (24x24 viewBox) into an svg usable by `smallIconButton`.
  SmallIconSvgOpen & path & SmallIconSvgClose

proc smallIconButton*(builder: var UiBuilder, label, svgSource, fallback: string,
    iconSize = 14.0'f32, width = 22.0'f32, height = 18.0'f32): bool =
  ## Icon-only button: transparent until hovered, icon centered in a fixed-size hit area.
  ## Falls back to a text button on the terminal backend and a text glyph if the
  ## svg can't be rendered.
  if builder.backendType == UiBackendType.Terminal:
    return builder.button(fallback)
  builder.node("small-icon-button-" & label.toLowerAscii().replace(' ', '-')):
    discard builder.size(width, height).flex(0, 0).semanticLabel(label)
      .noChildHover().cornerRadius(3)
    let hovered = builder.wasHovered()
    if hovered:
      discard builder.fillBackground().backgroundColor(
        builder.themeStyle(UiStyleIndexButtonHover)[].fillColor)
    let textStyle = if hovered: UiStyleIndexButtonHoverText else: UiStyleIndexDefaultText
    builder.node:
      discard builder.textStyleIndex(int(textStyle))
      if builder.svg(svgSource, iconSize, iconSize, builder.themeTextStyle(textStyle).textColor):
        discard builder.position(floor((width - iconSize) * 0.5'f32),
          floor((height - iconSize) * 0.5'f32))
      else:
        discard builder.fit().text(fallback)
    result = builder.wasClicked()

{.pop.}
{.pop.}
