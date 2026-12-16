(ns frontend.components.datepicker.early-enter
  "Holds an Enter pressed right after a command that opens a date picker
  (/Date picker, /Scheduled, /Deadline) until the picker is ready, so a fast
  Enter confirms the picker's default date as an Enter after waiting would.

  Between choosing the command and the picker's input taking focus, an Enter
  lands in the block editor (the picker isn't open yet) or in the popup's
  frame (the picker hasn't focused its input yet), and neither does anything
  with it."
  (:require [frontend.util :as util]))

(def ^:private hold-ms
  "Gives up holding after this long if no picker took the Enter."
  3000)

(def ^:private capture-opts #js {:capture true})

(def ^:private modifier-keys #{"Shift" "Control" "Alt" "Meta"})

;; While held: {:pressed? bool, :on-enter fn or nil, :stop! fn}
(defonce ^:private *hold (atom nil))

(defn release!
  "Stops holding. The picker calls it once its own keys take over."
  []
  (when-let [{:keys [stop!]} @*hold]
    (reset! *hold nil)
    (stop!)))

(defn- on-key-down
  [^js e]
  (let [k (.-key e)]
    (cond
      (and (= "Enter" k)
           (not (.-isComposing e))
           (not (or (.-shiftKey e) (.-ctrlKey e) (.-altKey e) (.-metaKey e))))
      (let [{:keys [on-enter]} @*hold]
        (util/stop e)
        (if on-enter
          (do (release!) (on-enter))
          (swap! *hold assoc :pressed? true)))

      ;; Shift etc. alone may start a key combo; wait for it.
      (contains? modifier-keys k)
      nil

      ;; Any other key means the Enter wouldn't be "right after" any more.
      :else
      (release!))))

(defn hold!
  "Called when a command is about to open a date picker. Until a picker
  `take!`s it, Enter (without modifiers) is stopped and remembered."
  []
  (release!)
  (let [timer (js/setTimeout release! hold-ms)]
    (.addEventListener js/window "keydown" on-key-down capture-opts)
    (reset! *hold {:pressed? false
                   :on-enter nil
                   :stop! (fn []
                            (js/clearTimeout timer)
                            (.removeEventListener js/window "keydown" on-key-down capture-opts))})))

(defn take!
  "Called by a picker when it opens. Runs `on-enter` now if Enter was pressed
  while it was opening, or on the next Enter until `release!`. Returns a
  function that stops holding for this picker (for its unmount)."
  [on-enter]
  (when-let [{:keys [pressed?]} @*hold]
    (if pressed?
      (do (release!) (on-enter))
      (swap! *hold assoc :on-enter on-enter)))
  (fn []
    (when (identical? on-enter (:on-enter @*hold))
      (release!))))
