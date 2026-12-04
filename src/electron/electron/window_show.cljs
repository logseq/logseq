(ns electron.window-show
  "Shows a window created with `:show false` exactly once, without depending on
  `ready-to-show` alone.")

(def fallback-ms
  "Longest wait before the window is shown even if no load event arrived."
  3000)

(defn show-once!
  "Shows `win` on the first of `ready-to-show`, its page's `did-finish-load`, or
  `fallback-ms`, calling `on-show` just before. `ready-to-show` waits for the first
  paint, and on X11 without a compositor (e.g. spectrwm) Chromium may not paint an
  unmapped window, so waiting on it alone can leave the window unmapped forever."
  ([^js win on-show]
   (show-once! win on-show fallback-ms))
  ([^js win on-show wait-ms]
   (let [shown? (atom false)
         timer (atom nil)
         show! (fn [& _]
                 (js/clearTimeout @timer)
                 (when (and (compare-and-set! shown? false true)
                            (not (.isDestroyed win)))
                   (on-show)
                   (.show win)))]
     (reset! timer (js/setTimeout show! wait-ms))
     (.once win "ready-to-show" show!)
     (.once (.-webContents win) "did-finish-load" show!)
     nil)))
