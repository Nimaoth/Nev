import std/[os, strutils]
import nuigi

{.push gcsafe.}
{.push raises: [].}

func fileIconSvg(path: string): string =
  "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 16 16\">" &
    "<path fill=\"none\" stroke=\"white\" stroke-width=\"1.2\" " &
    "stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\"" & path & "\"/></svg>"

const
  FolderIcon = fileIconSvg("M1.5 4V2.5H6L7.5 4H14.5V13.5H1.5Z")
  FileIcon = fileIconSvg("M3 1.5H9L13 5.5V14.5H3Z M9 1.5V5.5H13")
  NimIcon = fileIconSvg("M2 5L4 7L5 3L8 6L11 3L12 7L14 5L12 12H4Z M5 14H11")
  PythonIcon = fileIconSvg("M3 5V3Q3 1.5 5 1.5H9Q11 1.5 11 3V8H5V11H2Q1 11 1 9V7Q1 5 3 5H8 M13 11V13Q13 14.5 11 14.5H7Q5 14.5 5 13V8H11V5H14Q15 5 15 7V9Q15 11 13 11H8 M6 3.5H6.1 M10 12.5H10.1")
  JavaScriptIcon = fileIconSvg("M1.5 1.5H14.5V14.5H1.5Z M8 5V10Q8 12 6 12Q4 12 4 10 M12 6Q10 4 10 7Q10 8 11 8Q13 8 12 11Q11 13 10 11")
  TypeScriptIcon = fileIconSvg("M1.5 1.5H14.5V14.5H1.5Z M4 5H9 M6.5 5V12 M12 6Q10 4 10 7Q10 8 11 8Q13 8 12 11Q11 13 10 11")
  CodeIcon = fileIconSvg("M5 4L1 8L5 12 M11 4L15 8L11 12 M9.5 2L6.5 14")
  MarkupIcon = fileIconSvg("M5 5L1.5 8L5 11 M11 5L14.5 8L11 11 M9 3L7 13 M3 14H13")
  StyleIcon = fileIconSvg("M8 1.5L14.5 8L8 14.5L1.5 8Z M5 6H11 M5 8H10 M6 10H9")
  JsonIcon = fileIconSvg("M6 2H5Q3 2 3 4V6Q3 8 1 8Q3 8 3 10V12Q3 14 5 14H6 M10 2H11Q13 2 13 4V6Q13 8 15 8Q13 8 13 10V12Q13 14 11 14H10 M8 6V6.1 M8 10V10.1")
  ConfigIcon = fileIconSvg("M2 4H5 M8 4H14 M2 8H9 M12 8H14 M2 12H4 M7 12H14 M5 2V6H8V2Z M9 6V10H12V6Z M4 10V14H7V10Z")
  MarkdownIcon = fileIconSvg("M1.5 3H14.5V13H1.5Z M4 10V6L6 8L8 6V10 M11.5 6V10 M10 8.5L11.5 10L13 8.5")
  TextIcon = fileIconSvg("M3 1.5H10L13 4.5V14.5H3Z M5.5 6H10.5 M5.5 9H10.5 M5.5 12H9")
  ImageIcon = fileIconSvg("M1.5 2H14.5V14H1.5Z M1.5 12L5.5 8L8 10.5L10.5 7L14.5 11 M6 5A1 1 0 1 1 4 5A1 1 0 1 1 6 5")
  AudioIcon = fileIconSvg("M6 11V3L13 1.5V9.5 M6 5L13 3.5 M6 12A2 1.5 0 1 1 2 12A2 1.5 0 1 1 6 12 M13 10.5A2 1.5 0 1 1 9 10.5A2 1.5 0 1 1 13 10.5")
  VideoIcon = fileIconSvg("M1.5 2H14.5V14H1.5Z M6 5L11 8L6 11Z")
  ArchiveIcon = fileIconSvg("M3 1.5H13V14.5H3Z M7 2V4H9V6H7V8H9 M7 10H9V13H7Z")

func fileIcon*(name: string, isDirectory: bool): string =
  ## Returns the svg (16x16 viewBox, white stroke) for a file or folder name.
  if isDirectory:
    return FolderIcon
  case name.splitFile.ext.toLowerAscii
  of ".nim", ".nims", ".nimble": NimIcon
  of ".py", ".pyw": PythonIcon
  of ".js", ".jsx", ".mjs", ".cjs": JavaScriptIcon
  of ".ts", ".tsx", ".mts", ".cts": TypeScriptIcon
  of ".c", ".h", ".cpp", ".hpp", ".cc", ".cxx", ".cs", ".rs", ".go",
      ".java", ".kt", ".swift", ".rb", ".lua", ".sh", ".ps1", ".sql":
    CodeIcon
  of ".html", ".htm", ".xml", ".vue", ".svelte": MarkupIcon
  of ".css", ".scss", ".sass", ".less": StyleIcon
  of ".json", ".jsonc", ".json5": JsonIcon
  of ".yaml", ".yml", ".toml", ".ini", ".cfg", ".conf": ConfigIcon
  of ".md", ".markdown", ".mdx": MarkdownIcon
  of ".txt", ".log", ".rst": TextIcon
  of ".png", ".jpg", ".jpeg", ".gif", ".svg", ".webp", ".bmp", ".ico": ImageIcon
  of ".mp3", ".wav", ".ogg", ".flac", ".m4a": AudioIcon
  of ".mp4", ".mkv", ".webm", ".avi", ".mov": VideoIcon
  of ".zip", ".tar", ".gz", ".bz2", ".xz", ".7z", ".rar": ArchiveIcon
  else: FileIcon

func fileIconColor*(icon: string, fallback: UiColor): UiColor =
  ## Tint for an icon returned by `fileIcon`; keeps the alpha of `fallback`.
  result = case icon
    of FolderIcon: rgba(0.90, 0.65, 0.30)
    of NimIcon: rgba(0.95, 0.80, 0.35)
    of PythonIcon: rgba(0.40, 0.70, 0.90)
    of JavaScriptIcon: rgba(0.90, 0.85, 0.30)
    of TypeScriptIcon: rgba(0.35, 0.60, 0.95)
    of CodeIcon: rgba(0.40, 0.80, 0.80)
    of MarkupIcon: rgba(0.95, 0.55, 0.35)
    of StyleIcon: rgba(0.70, 0.55, 0.95)
    of JsonIcon: rgba(0.75, 0.80, 0.40)
    of ConfigIcon: rgba(0.60, 0.70, 0.80)
    of MarkdownIcon: rgba(0.50, 0.75, 0.95)
    of ImageIcon: rgba(0.45, 0.80, 0.50)
    of AudioIcon: rgba(0.80, 0.55, 0.90)
    of VideoIcon: rgba(0.95, 0.50, 0.65)
    of ArchiveIcon: rgba(0.75, 0.60, 0.40)
    else: fallback
  result.a = fallback.a

{.pop.}
{.pop.}
