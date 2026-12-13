# Third-Party Notices

HarmonyEngine3D bindet keinen Fremdcode ein: Das Swift-Package hat keine
externen Abhängigkeiten, alle Quellen unter `Sources/` und `Tests/` sind
eigene Arbeit. Verwendet werden ausschließlich Apple-Systemframeworks
(SwiftUI, SceneKit, AVFoundation, CoreMIDI, GameController).

Die beiden SoundFont-Dateien `Sources/HarmonyEngine3D/Resources/minimal.sf2`
und `testpad.sf2` sind kleine selbst erzeugte Testklänge ohne Fremdsamples.

Wird künftig Code aus den Schwesterprojekten FIRSTofFIFTH oder Planarium
übernommen (beide GPLv3, derselbe Autor), steht das hier mit Herkunft.
Fremdmaterial mit eigener Lizenz (z. B. Signalsmith Stretch, MIT) wird hier
mit Lizenztext genannt, bevor es ins Repository kommt.

## Übernommen aus Planarium (GPLv3, derselbe Autor)

- `Sources/HarmonyEngine3D/StudioMaterials.swift`: Materialbausteine
  (Bürstungstextur, Metall, Glas, Kunststoff, Notaus-Kappe) nach
  Planarium `Sources/Planarium/StudioMaterials.swift` und
  `HelmutChannelSurface.swift`; Farbwerte nach FIRSTofFIFTH
  `Docs/GUI_DESIGN_SYSTEM.md`.
- `Sources/HarmonyEngine3D/ControlsOverlay.swift` (`PS5Diagram`):
  Gehäuseumriss, Tastenlage und Lichtführung nach Planarium
  `Sources/Planarium/ControllerStageView.swift`.
- `Sources/HarmonyEngine3D/ChannelStripPanel.swift` (`StudioSlotRow`):
  Gestaltung nach Planarium `StudioInsertRow`.
