(
  (context image)

  (inject (self ImageDocumentEditor))

  (active-command resetZoom [] () "Reset image zoom and pan to fit the view")
  (active-command zoomFit [] () "Zoom so the whole image fits the editor body")
  (active-command zoomActual [] () "Zoom so the image renders at its original pixel resolution (1:1)")
  (active-command zoomIn [(factor float 1.2)] () "Zoom in on the image about the view center")
  (active-command zoomOut [(factor float 1.2)] () "Zoom out on the image about the view center")
)
