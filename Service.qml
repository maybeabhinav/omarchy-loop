import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland
import qs.Ui
import qs.Commons

// Loop-style radial snap ring. Hold SUPER+CTRL -> ring at cursor; move toward
// a direction -> live preview of the target region; release -> snap; Esc cancel.
Item {
  id: root
  property var shell: null

  property bool open: false
  property string winAddr: ""
  property var mon: null          // {x,y,w,h, ux,uy,uw,uh} usable geometry
  property real originX: 0        // ring center, monitor-local
  property real originY: 0
  property int selected: -1       // 0..7 sectors, 8 = center zone
  property bool sawKeyEvent: false
  property bool modsHeld: true

  // sectors clockwise from top: preset + label glyph rect (mini-layout icon)
  readonly property var presets: [
    { name: "top-half",    fx: 0,    fy: 0,   fw: 1,   fh: 0.5 },
    { name: "quarter-tr",  fx: 0.5,  fy: 0,   fw: 0.5, fh: 0.5 },
    { name: "right-half",  fx: 0.5,  fy: 0,   fw: 0.5, fh: 1 },
    { name: "quarter-br",  fx: 0.5,  fy: 0.5, fw: 0.5, fh: 0.5 },
    { name: "bottom-half", fx: 0,    fy: 0.5, fw: 1,   fh: 0.5 },
    { name: "quarter-bl",  fx: 0,    fy: 0.5, fw: 0.5, fh: 0.5 },
    { name: "left-half",   fx: 0,    fy: 0,   fw: 0.5, fh: 1 },
    { name: "quarter-tl",  fx: 0,    fy: 0,   fw: 0.5, fh: 0.5 }
  ]
  readonly property var extraPresets: ({
    "8":  { name: "almost-max",       fx: 0.05,  fy: 0.05, fw: 0.9,   fh: 0.9 }
  })

  // keyboard cycles: pressing the same direction again steps through widths
  readonly property var kbCycles: ({
    "left":  [ { fx: 0,    fy: 0, fw: 0.5,  fh: 1 }, { fx: 0,    fy: 0, fw: 1/3, fh: 1 }, { fx: 0,   fy: 0, fw: 2/3, fh: 1 } ],
    "right": [ { fx: 0.5,  fy: 0, fw: 0.5,  fh: 1 }, { fx: 2/3,  fy: 0, fw: 1/3, fh: 1 }, { fx: 1/3, fy: 0, fw: 2/3, fh: 1 } ],
    "up":    [ { fx: 0, fy: 0,   fw: 1, fh: 0.5 }, { fx: 0, fy: 0,   fw: 1, fh: 1/3 }, { fx: 0, fy: 0,   fw: 1, fh: 2/3 } ],
    "down":  [ { fx: 0, fy: 0.5, fw: 1, fh: 0.5 }, { fx: 0, fy: 2/3, fw: 1, fh: 1/3 }, { fx: 0, fy: 1/3, fw: 1, fh: 2/3 } ],
    "ret":   [ { fx: 0, fy: 0, fw: 1, fh: 1 }, { fx: 0.05, fy: 0.05, fw: 0.9, fh: 0.9 },
               { fx: 1/6, fy: 0, fw: 2/3, fh: 1 }, { fx: 1/3, fy: 0, fw: 1/3, fh: 1 } ]
  })
  property string kbDir: ""
  property int kbStep: 0
  property var kbPreset: null

  function kbSelect(dir) {
    if (kbDir === dir) kbStep = (kbStep + 1) % kbCycles[dir].length
    else { kbDir = dir; kbStep = 0 }
    kbPreset = kbCycles[dir][kbStep]
    selected = -2   // keyboard mode marker
  }

  function presetFor(i) {
    if (i === -2) return kbPreset
    return i >= 8 ? extraPresets[String(i)] : (i >= 0 ? presets[i] : null)
  }

  function targetRect(i) {
    const p = presetFor(i)
    if (!p || !mon) return null
    return { x: mon.ux + p.fx * mon.uw, y: mon.uy + p.fy * mon.uh,
             w: p.fw * mon.uw, h: p.fh * mon.uh }
  }

  GlobalShortcut {
    appid: "athena-loop"
    name: "open"
    onPressed: if (!root.open) openProc.running = true
  }

  Repeater {
    model: [
      { n: "sel-left", dir: "left" }, { n: "sel-right", dir: "right" },
      { n: "sel-up",   dir: "up" },   { n: "sel-down",  dir: "down" },
      { n: "sel-max",  dir: "ret" },
      { n: "sel-tl", s: 7 }, { n: "sel-tr", s: 1 },
      { n: "sel-bl", s: 5 }, { n: "sel-br", s: 3 },
      { n: "sel-almost", s: 8 }
    ]
    Item {
      id: selDelegate
      required property var modelData
      GlobalShortcut {
        appid: "athena-loop"
        name: selDelegate.modelData.n
        onPressed: {
          if (!root.open) return
          root.sawKeyEvent = true; root.modsHeld = true
          if (selDelegate.modelData.dir) root.kbSelect(selDelegate.modelData.dir)
          else { root.kbDir = ""; root.selected = selDelegate.modelData.s }
        }
      }
    }
  }

  GlobalShortcut {
    appid: "athena-loop"
    name: "cancel"
    onPressed: if (root.open) root.cancel()
  }

  Process {
    id: openProc
    command: ["sh", "-c", "hyprctl -j activewindow; echo @@@; hyprctl -j monitors; echo @@@; hyprctl cursorpos"]
    stdout: StdioCollector {
      onStreamFinished: {
        const parts = text.split("@@@")
        let aw = null, mons = []
        try { aw = JSON.parse(parts[0]) } catch (e) {}
        try { mons = JSON.parse(parts[1]) } catch (e) { return }
        const cur = (parts[2] || "0, 0").trim().split(",")
        const cx = Number(cur[0]), cy = Number(cur[1])
        if (!aw || !aw.address) return
        let m = mons.find(mm => mm.id === aw.monitor) || mons[0]
        if (!m) return
        const scale = m.scale || 1
        const w = m.width / scale, h = m.height / scale
        const r = m.reserved || [0, 0, 0, 0]
        root.mon = { name: m.name, x: m.x, y: m.y, w: w, h: h,
                     ux: r[0], uy: r[1], uw: w - r[0] - r[2], uh: h - r[1] - r[3] }
        root.winAddr = aw.address
        root.originX = Math.min(Math.max(cx - m.x, 140), w - 140)
        root.originY = Math.min(Math.max(cy - m.y, 140), h - 140)
        root.selected = -1
        root.sawKeyEvent = false
        root.modsHeld = true
        Hyprland.dispatch('hl.dsp.submap("loop")')
        root.open = true
      }
    }
  }

  function apply() {
    Hyprland.dispatch('hl.dsp.submap("reset")')
    const t = targetRect(selected)
    const addr = "address:" + winAddr
    root.open = false
    if (!t || !winAddr) return
    Hyprland.dispatch('hl.dsp.window.float({ action = "on", window = "' + addr + '" })')
    Hyprland.dispatch('hl.dsp.window.resize({ x = ' + Math.round(t.w) + ', y = ' + Math.round(t.h) + ', window = "' + addr + '" })')
    Hyprland.dispatch('hl.dsp.window.move({ x = ' + Math.round(root.mon.x + t.x) + ', y = ' + Math.round(root.mon.y + t.y) + ', window = "' + addr + '" })')
  }

  function cancel() {
    Hyprland.dispatch('hl.dsp.submap("reset")')
    root.open = false
  }

  // Direct PanelWindow with visible:root.open. A LazyLoader{ active }
  // wrapping a PanelWindow stopped instantiating the overlay in
  // quickshell 0.3.1; the visible-bound form maps/unmaps reliably.
  PanelWindow {
    id: panel
    visible: root.open
    // never resolve to null — fall back to the first live screen so a stale
    // screen list after a monitor hotplug can't leave the ring homeless
    screen: Quickshell.screens.find(s => s.name === (root.mon ? root.mon.name : "")) || Quickshell.screens[0] || null
    Component.onDestruction: Hyprland.dispatch('hl.dsp.submap("reset")')
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive
    WlrLayershell.namespace: "athena-loop"
    exclusionMode: ExclusionMode.Ignore
    color: "transparent"
    anchors { top: true; bottom: true; left: true; right: true }

    // fast-release race: chord let go before grab delivered any event.
    // Gate on root.open — the PanelWindow is always instantiated now, so an
    // ungated Timer would poll hyprctl every 150ms for the whole session.
    Timer {
      interval: 150; repeat: true; running: root.open
      onTriggered: {
        if (root.sawKeyEvent) { stop(); return }
        modCheck.running = true
      }
    }
    Process {
      id: modCheck
      command: ["hyprctl", "eval",
        'error(tostring((hl.is_key_down("Control_L") or hl.is_key_down("Control_R")) and (hl.is_key_down("Super_L") or hl.is_key_down("Super_R"))))']
      stdout: StdioCollector {
        onStreamFinished: {
          if (!root.open || root.sawKeyEvent) return
          if (!text.trim().endsWith("true")) {
            if (root.selected >= 0 || root.selected === -2) root.apply(); else root.cancel()
          }
        }
      }
    }

    Item {
      anchors.fill: parent
      focus: true

      Keys.onPressed: (event) => {
        root.sawKeyEvent = true
        if (event.key === Qt.Key_Escape) { root.cancel(); event.accepted = true }
      }
      Keys.onReleased: (event) => {
        root.sawKeyEvent = true
        const ctrlUp = event.key === Qt.Key_Control
        const superUp = event.key === Qt.Key_Meta || event.key === Qt.Key_Super_L || event.key === Qt.Key_Super_R
        const ctrlHeld = (event.modifiers & Qt.ControlModifier) && !ctrlUp
        const superHeld = (event.modifiers & Qt.MetaModifier) && !superUp
        if (!ctrlHeld || !superHeld) {
          if (root.selected >= 0 || root.selected === -2) root.apply(); else root.cancel()
        }
      }

      MouseArea {
        anchors.fill: parent
        hoverEnabled: true
        acceptedButtons: Qt.LeftButton | Qt.RightButton
        onPositionChanged: (mouse) => {
          const dx = mouse.x - root.originX
          const dy = mouse.y - root.originY
          const dist = Math.sqrt(dx * dx + dy * dy)
          root.kbDir = ""
          if (dist < 22) { root.selected = -1 }
          else if (dist < 46) { root.selected = 8 }
          else {
            let ang = Math.atan2(dx, -dy) * 180 / Math.PI   // 0 = up, clockwise
            if (ang < 0) ang += 360
            root.selected = Math.round(ang / 45) % 8
          }
          ring.requestPaint()
        }
        onClicked: (mouse) => {
          if (mouse.button === Qt.RightButton) { root.cancel(); return }
          if (root.selected >= 0 || root.selected === -2) root.apply(); else root.cancel()
        }
      }

      // live target preview
      Rectangle {
        id: preview
        visible: root.selected >= 0 || root.selected === -2
        // reference kbPreset + kbStep so cycling re-evaluates the binding
        property var t: (root.selected === -2 && root.kbPreset && root.kbStep >= 0)
          ? root.targetRect(-2)
          : (root.selected >= 0 ? root.targetRect(root.selected) : null)
        x: t ? t.x : 0
        y: t ? t.y : 0
        width: t ? t.w : 0
        height: t ? t.h : 0
        color: Qt.alpha(Color.accent, 0.22)
        border.color: Color.accent
        border.width: 3
        radius: 10
        Behavior on x { NumberAnimation { duration: 90 } }
        Behavior on y { NumberAnimation { duration: 90 } }
        Behavior on width { NumberAnimation { duration: 90 } }
        Behavior on height { NumberAnimation { duration: 90 } }
      }

      // the ring
      Canvas {
        id: ring
        width: 240; height: 240
        x: root.originX - 120
        y: root.originY - 120
        onPaint: {
          const c = getContext("2d")
          c.reset()
          const cx = 120, cy = 120, r0 = 42, r1 = 112
          for (let i = 0; i < 8; i++) {
            const a0 = ((i * 45) - 112.5) * Math.PI / 180
            const a1 = ((i * 45) - 67.5) * Math.PI / 180
            c.beginPath()
            c.arc(cx, cy, r1, a0, a1)
            c.arc(cx, cy, r0, a1, a0, true)
            c.closePath()
            c.fillStyle = i === root.selected ? Qt.alpha(Color.accent, 0.85) : Qt.alpha(Color.background, 0.82)
            c.fill()
            c.strokeStyle = Qt.alpha(Color.foreground, 0.25)
            c.lineWidth = 1
            c.stroke()
            // mini layout icon
            const mid = ((i * 45) - 90) * Math.PI / 180
            const ix = cx + Math.cos(mid) * 77, iy = cy + Math.sin(mid) * 77
            const p = root.presets[i]
            const mw = 26, mh = 17
            c.fillStyle = i === root.selected ? Qt.alpha(Color.background, 0.9) : Qt.alpha(Color.foreground, 0.35)
            c.fillRect(ix - mw / 2, iy - mh / 2, mw, mh)
            c.fillStyle = i === root.selected ? Color.background : Color.accent
            c.fillRect(ix - mw / 2 + p.fx * mw, iy - mh / 2 + p.fy * mh, p.fw * mw, p.fh * mh)
          }
          // center zone (almost-max)
          c.beginPath()
          c.arc(cx, cy, r0 - 6, 0, 2 * Math.PI)
          c.fillStyle = root.selected === 8 ? Qt.alpha(Color.accent, 0.85) : Qt.alpha(Color.background, 0.82)
          c.fill()
          c.strokeStyle = Qt.alpha(Color.foreground, 0.25)
          c.stroke()
          c.fillStyle = root.selected === 8 ? Color.background : Qt.alpha(Color.foreground, 0.5)
          c.fillRect(cx - 11, cy - 7, 22, 14)
        }
        Connections { target: root; function onSelectedChanged() { ring.requestPaint() } }
      }
    }
  }
}
