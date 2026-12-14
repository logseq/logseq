(ns electron.app-menu)

(defn extra-zoom-accelerator-items
  "Electron viewMenu zoomIn/zoomOut bind Plus/- to main-row keys only
   (VKEY_OEM_PLUS / VKEY_OEM_MINUS). Extra items register the same roles
   for Ctrl/Cmd+= and the numpad + / - keys (VKEY_ADD / VKEY_SUBTRACT).
   CommandOrControl is Ctrl on Windows/Linux and Cmd on macOS."
  []
  [{:role "zoomin"
    :accelerator "CommandOrControl+="}
   {:role "zoomin"
    :accelerator "CommandOrControl+numadd"
    :visible false}
   {:role "zoomout"
    :accelerator "CommandOrControl+numsub"
    :visible false}])
