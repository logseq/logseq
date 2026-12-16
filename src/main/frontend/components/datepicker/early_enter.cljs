(ns frontend.components.datepicker.early-enter
  "Holds an Enter pressed right after a command that opens a date picker
  (/Date picker, /Scheduled, /Deadline) until the picker is ready, so a fast
  Enter confirms the picker's default date as an Enter after waiting would.

  Between choosing the command and the picker's input taking focus, an Enter
  lands in the block editor (the picker isn't open yet) or in the popup's
  frame (the picker hasn't focused its input yet), and neither does anything
  with it.

  The hold belongs to the editor the command ran in: leaving it (a click or
  focus elsewhere, the editor closing) ends the hold, and an Enter anywhere
  else is left alone."
  (:require [frontend.util :as util]))

(def ^:private hold-ms
  "Gives up holding after this long if no picker took the Enter."
  3000)

(def ^:private capture-opts #js {:capture true})

(def ^:private modifier-keys #{"Shift" "Control" "Alt" "Meta"})

(def ^:private popup-selector "[data-radix-popper-content-wrapper]")

;; While held: {:input editor element, :root picker root or nil,
;;              :pressed? bool, :on-enter fn or nil, :stop! fn}
(defonce ^:private *hold (atom nil))

(defn release!
  "Stops holding and forgets a held Enter. The picker calls it once its own
  keys take over."
  []
  (when-let [{:keys [stop!]} @*hold]
    (reset! *hold nil)
    (stop!)))

(defn- in-context?
  "Whether `target` is in the editor that ran the command or in the popup the
  picker opens in: any popup until the picker has opened, then the one
  holding it."
  [{:keys [^js input ^js root]} ^js target]
  (boolean
   (when (and target input (.-isConnected input))
     (or (.contains input target)
         (and root (.contains root target))
         (when-let [^js popup (when (fn? (.-closest target)) (.closest target popup-selector))]
           (or (nil? root) (.contains popup root)))))))

(defn- on-key-down
  [^js e]
  (let [k (.-key e)
        hold @*hold]
    (cond
      (and (= "Enter" k)
           (not (.-isComposing e))
           (not (or (.-shiftKey e) (.-ctrlKey e) (.-altKey e) (.-metaKey e)))
           (in-context? hold (.-target e)))
      (let [{:keys [on-enter]} hold]
        (util/stop e)
        (if on-enter
          (do (release!) (on-enter))
          (swap! *hold assoc :pressed? true)))

      ;; Shift etc. alone may start a key combo; wait for it.
      (contains? modifier-keys k)
      nil

      ;; Any other key, or Enter elsewhere, means the Enter wouldn't be
      ;; "right after" the command any more.
      :else
      (release!))))

(defn- on-leave
  "pointerdown or focusin anywhere outside the hold's context ends it."
  [^js e]
  (when-not (in-context? @*hold (.-target e))
    (release!)))

(defn- on-focus-out
  "The editor losing focus to nothing (it closed, or the window lost focus)
  ends the hold."
  [^js e]
  (when (and (identical? (.-target e) (:input @*hold))
             (nil? (.-relatedTarget e)))
    (release!)))

(defn hold!
  "Called when a command in the editor `input` is about to open a date
  picker. Until a picker `take!`s it, Enter (without modifiers) in `input` or
  in the popup the picker opens in is stopped and remembered."
  [^js input]
  (release!)
  (when input
    (let [timer (js/setTimeout release! hold-ms)
          listeners [["keydown" on-key-down]
                     ["pointerdown" on-leave]
                     ["focusin" on-leave]
                     ["focusout" on-focus-out]]]
      (doseq [[type f] listeners]
        (.addEventListener js/window type f capture-opts))
      (reset! *hold {:input input
                     :root nil
                     :pressed? false
                     :on-enter nil
                     :stop! (fn []
                              (js/clearTimeout timer)
                              (doseq [[type f] listeners]
                                (.removeEventListener js/window type f capture-opts)))}))))

(defn take!
  "Called by a picker with its `root` element when it opens. Runs `on-enter`
  now if Enter was pressed while it was opening and the editor is still
  there, or on the next Enter until `release!`. Returns a function that stops
  holding for this picker (for its unmount)."
  [^js root on-enter]
  (when-let [{:keys [^js input pressed?]} @*hold]
    (cond
      (not (.-isConnected input))
      (release!)

      pressed?
      (do (release!) (on-enter))

      :else
      (swap! *hold assoc :root root :on-enter on-enter)))
  (fn []
    (when (identical? on-enter (:on-enter @*hold))
      (release!))))
