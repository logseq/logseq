(ns logseq.shui.popup.scrollbar
  "Overlay scrollbars for popups and opted-in areas.

  Scrollers inside a host (a Radix popper wrapper, or any element marked
  `data-overlay-scrollbars`) hide the native bar (see shui.css), so nothing
  reserves a gutter and rows keep the same inset on both sides. This draws a
  thin thumb over the scroller's edge while it is hovered, scrolled or
  dragged. The thumb lives in the host, which is positioned and never
  scrolls, so it neither scrolls with the list nor adds to its overflow.")

(def ^:private host-selector
  "[data-radix-popper-content-wrapper], [data-overlay-scrollbars]")
(def ^:private thumb-class "ui__overlay-scrollbar")
(def ^:private edge-inset 2)
(def ^:private min-thumb-size 24)
(def ^:private idle-ms 900)

(defonce ^:private *state
  (atom {:scroller nil
         :host nil
         :hovered? false
         :shown? false
         :drag nil
         :hide-timer nil
         :frame nil
         :observers nil}))

(defn- axis-props
  [axis]
  (if (= axis :y)
    {:client "clientHeight" :scroll-size "scrollHeight" :scroll-pos "scrollTop"
     :size-style "height" :overflow "overflowY" :pointer "clientY"}
    {:client "clientWidth" :scroll-size "scrollWidth" :scroll-pos "scrollLeft"
     :size-style "width" :overflow "overflowX" :pointer "clientX"}))

(defn- scrollable?
  "Whether `el` scrolls along `axis` with its native bar hidden. Scrollers that
  keep a native bar (block content such as tables and code blocks in a page
  preview, see shui.css) are left to it."
  [^js el axis]
  (let [{:keys [client scroll-size overflow]} (axis-props axis)
        style (js/getComputedStyle el)
        overflow-value (aget style overflow)
        bar-width (.-scrollbarWidth style)]
    (and (contains? #{"auto" "scroll"} overflow-value)
         (or (nil? bar-width) (= "none" bar-width))
         (> (aget el scroll-size) (inc (aget el client))))))

(defn- scroller-for
  "Nearest scrollable ancestor of `el` inside its host."
  [^js el]
  (when-let [host (some-> el (.closest host-selector))]
    (loop [^js node el]
      (cond
        (or (nil? node) (identical? node host)) nil
        (or (scrollable? node :y) (scrollable? node :x)) node
        :else (recur (.-parentElement node))))))

(defn- ensure-thumb!
  [^js host axis]
  (let [selector (str ":scope > ." thumb-class "[data-axis=\"" (name axis) "\"]")]
    (or (.querySelector host selector)
        (let [thumb (js/document.createElement "div")]
          (set! (.-className thumb) thumb-class)
          (.setAttribute thumb "data-axis" (name axis))
          (.setAttribute thumb "aria-hidden" "true")
          (.appendChild host thumb)
          thumb))))

(defn- host-thumbs
  [^js scroller]
  (when-let [host (some-> scroller (.closest host-selector))]
    {:host host
     :y (ensure-thumb! host :y)
     :x (ensure-thumb! host :x)}))

(defn- set-visible!
  [^js thumb visible?]
  (when thumb
    (if visible?
      (.setAttribute thumb "data-visible" "")
      (.removeAttribute thumb "data-visible"))))

(defn- thumb-geometry
  "Track length, thumb length and thumb offset along `axis`, in px."
  [^js scroller axis]
  (let [{:keys [client scroll-size scroll-pos]} (axis-props axis)
        client-size (aget scroller client)
        content-size (aget scroller scroll-size)
        track (- client-size (* 2 edge-inset))
        size (min track (max min-thumb-size (* track (/ client-size content-size))))
        max-scroll (- content-size client-size)
        progress (if (pos? max-scroll) (/ (aget scroller scroll-pos) max-scroll) 0)]
    {:track track
     :size size
     :offset (* (- track size) (min 1 (max 0 progress)))}))

(defn- place-thumb!
  "Positions the thumb; shows it only while `shown?` (hovered, scrolled or
  dragged), so a list that merely changes size doesn't bring it back."
  [^js thumb ^js scroller ^js host axis shown?]
  (let [visible? (scrollable? scroller axis)]
    (if-not visible?
      (set-visible! thumb false)
      (let [rect (.getBoundingClientRect scroller)
            origin (.getBoundingClientRect host)
            {:keys [size offset]} (thumb-geometry scroller axis)
            ;; Padding-box edges of the scroller, relative to the host's
            ;; padding box (the thumb's containing block).
            left (- (+ (.-left rect) (.-clientLeft scroller))
                    (+ (.-left origin) (.-clientLeft host)))
            top (- (+ (.-top rect) (.-clientTop scroller))
                   (+ (.-top origin) (.-clientTop host)))
            thickness (.-offsetWidth thumb)
            [x y] (if (= axis :y)
                    [(- (+ left (.-clientWidth scroller)) edge-inset thickness)
                     (+ top edge-inset offset)]
                    [(+ left edge-inset offset)
                     (- (+ top (.-clientHeight scroller)) edge-inset (.-offsetHeight thumb))])
            style (.-style thumb)]
        (aset style (:size-style (axis-props axis)) (str size "px"))
        (set! (.-transform style) (str "translate(" x "px," y "px)"))
        (set-visible! thumb shown?)))))

(defn- disconnect-observers!
  []
  (doseq [^js o (:observers @*state)]
    (.disconnect o))
  (swap! *state assoc :observers nil))

(defn- hide-thumbs!
  [^js host]
  (when host
    (doseq [^js thumb (.querySelectorAll host (str ":scope > ." thumb-class))]
      (set-visible! thumb false))))

(defn- update!
  []
  (swap! *state assoc :frame nil)
  (let [{:keys [scroller host]} @*state]
    (if-not (some-> ^js scroller .-isConnected)
      ;; The list was replaced or its popup closed: drop its thumb with it.
      (do (hide-thumbs! host)
          (doseq [^js thumb (some-> host (.querySelectorAll "[data-dragging]") array-seq)]
            (.removeAttribute thumb "data-dragging"))
          (disconnect-observers!)
          (swap! *state assoc :scroller nil :host nil :hovered? false :shown? false :drag nil))
      (let [{:keys [host x y]} (host-thumbs scroller)
            shown? (:shown? @*state)]
        (place-thumb! y scroller host :y shown?)
        (place-thumb! x scroller host :x shown?)))))

(defn- schedule-update!
  []
  (when-not (:frame @*state)
    (swap! *state assoc :frame (js/requestAnimationFrame update!))))

(defn- clear-hide-timer!
  []
  (some-> (:hide-timer @*state) js/clearTimeout)
  (swap! *state assoc :hide-timer nil))

(defn- schedule-hide!
  []
  (clear-hide-timer!)
  (swap! *state assoc :hide-timer
         (js/setTimeout
          (fn []
            (let [{:keys [host hovered? drag]} @*state]
              (when-not (or hovered? drag)
                (swap! *state assoc :shown? false)
                (hide-thumbs! host))))
          idle-ms)))

(defn- observe!
  "Keep the thumb in step while the list filters, the popup resizes or the
  list is replaced."
  [^js scroller ^js host]
  (let [resize (js/ResizeObserver. schedule-update!)
        mutation (js/MutationObserver. schedule-update!)]
    (.observe resize scroller)
    (some->> (.-firstElementChild scroller) (.observe resize))
    (.observe mutation host #js {:childList true :subtree true})
    ;; Removing the host or any ancestor (the popup closing) is a child
    ;; change one level up: catch it so the observers and the detached
    ;; nodes they hold are released right away, not on the next activation.
    (loop [^js node (.-parentNode host)]
      (when node
        (.observe mutation node #js {:childList true})
        (recur (.-parentNode node))))
    (swap! *state assoc :observers [resize mutation])))

(defn- activate!
  [^js scroller]
  (let [current (:scroller @*state)
        host (.closest scroller host-selector)]
    (when-not (identical? current scroller)
      (hide-thumbs! (:host @*state))
      (disconnect-observers!)
      (swap! *state assoc :scroller scroller :host host)
      (observe! scroller host))
    (swap! *state assoc :shown? true)
    (schedule-update!)))

(defn- thumb-axis
  [^js el]
  (when (and el (.. el -classList (contains thumb-class)))
    (keyword (.getAttribute el "data-axis"))))

(defn- on-scroll
  [^js e]
  (let [target (.-target e)]
    (when (and (.-isTrusted e)
               (instance? js/Element target)
               (.closest target host-selector)
               ;; not e.g. a search field scrolling its long query
               (or (identical? target (:scroller @*state))
                   (scrollable? target :y)
                   (scrollable? target :x)))
      (activate! target)
      (when-not (:hovered? @*state)
        (schedule-hide!)))))

(defn- on-pointer-over
  [^js e]
  (let [target (.-target e)
        {:keys [scroller drag]} @*state]
    ;; A touch has no hover: it would keep the thumb up after a touch scroll.
    (when-not (or drag (= "touch" (.-pointerType e)))
      (cond
        (thumb-axis target)
        (do (swap! *state assoc :hovered? true)
            (clear-hide-timer!))

        (some-> target (.closest host-selector))
        (if-let [scroller' (scroller-for target)]
          (do (swap! *state assoc :hovered? true)
              (clear-hide-timer!)
              (activate! scroller'))
          (do (swap! *state assoc :hovered? false)
              (when scroller (schedule-hide!))))

        (:hovered? @*state)
        (do (swap! *state assoc :hovered? false)
            (schedule-hide!))))))

(defn- on-pointer-down
  [^js e]
  (when-let [axis (and (zero? (.-button e)) (thumb-axis (.-target e)))]
    (when-let [^js scroller (:scroller @*state)]
      ;; Keep focus in the combobox input and keep Radix from treating the
      ;; press as outside the popup.
      (.preventDefault e)
      (.stopPropagation e)
      (.setPointerCapture (.-target e) (.-pointerId e))
      (.setAttribute (.-target e) "data-dragging" "")
      (let [{:keys [pointer scroll-pos]} (axis-props axis)]
        (swap! *state assoc :drag {:axis axis
                                   :start (aget e pointer)
                                   :start-scroll (aget scroller scroll-pos)})))))

(defn- on-pointer-move
  [^js e]
  (when-let [{:keys [axis start start-scroll]} (:drag @*state)]
    (when-let [^js scroller (:scroller @*state)]
      (let [{:keys [pointer client scroll-size scroll-pos]} (axis-props axis)
            {:keys [track size]} (thumb-geometry scroller axis)
            max-scroll (- (aget scroller scroll-size) (aget scroller client))
            free-track (- track size)]
        (when (pos? free-track)
          (aset scroller scroll-pos
                (+ start-scroll (* (- (aget e pointer) start) (/ max-scroll free-track)))))))))

(defn- on-pointer-up
  [^js e]
  (when (:drag @*state)
    (swap! *state assoc :drag nil)
    (some-> (.-target e) (.removeAttribute "data-dragging"))
    (schedule-hide!)))

(defn install!
  "Installs the document listeners once; returns an uninstall fn."
  []
  (let [listeners [["scroll" on-scroll #js {:capture true :passive true}]
                   ["pointerover" on-pointer-over #js {:passive true}]
                   ["pointerdown" on-pointer-down #js {:capture true}]
                   ["pointermove" on-pointer-move #js {:passive true}]
                   ["pointerup" on-pointer-up #js {:capture true}]
                   ["pointercancel" on-pointer-up #js {:capture true}]]]
    (doseq [[event f opts] listeners]
      (.addEventListener js/document event f opts))
    (fn []
      (doseq [[event f opts] listeners]
        (.removeEventListener js/document event f opts))
      (disconnect-observers!)
      (clear-hide-timer!))))
