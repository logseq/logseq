(ns logseq.shui.popup.core
  (:require [dommy.core :as d]
            [io.factorhouse.hsx.core :as hsx]
            [logseq.shui.hooks :as hooks]
            [logseq.shui.popup.scrollbar :as scrollbar]
            [logseq.shui.util :as util :refer [use-atom]]
            [medley.core :as medley]))

;; ui
(def button (util/lsui-wrap "Button"))
(def popover (util/lsui-wrap "Popover"))
(def popover-trigger (util/lsui-wrap "PopoverTrigger"))
(def popover-content (util/lsui-wrap "PopoverContent"))
(def popover-arrow (util/lsui-wrap "PopoverArrow"))
(def popover-close (util/lsui-wrap "PopoverClose"))
(def popover-remove-scroll (util/lsui-wrap "PopoverRemoveScroll"))
(def dropdown-menu (util/lsui-wrap "DropdownMenu"))
(def dropdown-menu-trigger (util/lsui-wrap "DropdownMenuTrigger"))
(def dropdown-menu-content (util/lsui-wrap "DropdownMenuContent"))
(def dropdown-menu-arrow (util/lsui-wrap "DropdownMenuArrow"))
(def dropdown-menu-group (util/lsui-wrap "DropdownMenuGroup"))
(def dropdown-menu-item (util/lsui-wrap "DropdownMenuItem"))
(def dropdown-menu-checkbox-item (util/lsui-wrap "DropdownMenuCheckboxItem"))
(def dropdown-menu-radio-group (util/lsui-wrap "DropdownMenuRadioGroup"))
(def dropdown-menu-radio-item (util/lsui-wrap "DropdownMenuRadioItem"))
(def dropdown-menu-label (util/lsui-wrap "DropdownMenuLabel"))
(def dropdown-menu-separator (util/lsui-wrap "DropdownMenuSeparator"))
(def dropdown-menu-shortcut (util/lsui-wrap "DropdownMenuShortcut"))
(def dropdown-menu-portal (util/lsui-wrap "DropdownMenuPortal"))
(def dropdown-menu-sub (util/lsui-wrap "DropdownMenuSub"))
(def dropdown-menu-sub-content (util/lsui-wrap "DropdownMenuSubContent"))
(def dropdown-menu-sub-trigger (util/lsui-wrap "DropdownMenuSubTrigger"))

;; {:id :open? false :content nil :position [0 0] :root-props nil :content-props nil}
(defonce ^:private *popups (atom []))
(defonce ^:private *id (atom 0))
(defonce ^:private gen-id #(reset! *id (inc @*id)))
(def *opened-sub-menus (atom #{}))

(defn get-popup
  [id]
  (when id
    (some->> (medley/indexed @*popups)
             (filter #(= id (:id (second %)))) (first))))

(defn get-popups [] @*popups)
(defn get-last-popup [] (last @*popups))

(defn upsert-popup!
  [config]
  (when-let [id (:id config)]
    (if-let [[index config'] (get-popup id)]
      (swap! *popups assoc index (merge config' config))
      (swap! *popups conj config)) id))

(defn update-popup!
  [id ks val]
  (when-let [[index config] (get-popup id)]
    (let [ks (if (coll? ks) ks [ks])
          config (if (nil? val)
                   (medley/dissoc-in config ks)
                   (assoc-in config ks val))]
      (swap! *popups assoc index config))))

(defn detach-popup!
  [id]
  (let [[index config] (get-popup id)]
    (when index
      (swap! *popups #(->> % (medley/remove-nth index) (vec)))
      (let [{:keys [auto-focus? target trigger-id]} config]
        (when (and auto-focus? target)
          (when-let [target (if trigger-id (js/document.getElementById trigger-id) target)]
            (d/add-class! target "ls-popup-closed")
            (.focus target)))))))

(defn show!
  "`:target` names the element a popup belongs to when `event` is a position
  vector rather than an element or a mouse event (e.g. the editing input for
  caret popups); it decides the popup's `[data-popup-boundary]`.

  `:make-room?` lets a popup inside a `[data-popup-boundary]` scroll that
  boundary (smoothly, or at once under reduced motion) just far enough to show
  the popup whole when it opens and whenever it grows, instead of scrolling
  inside itself; see `make-room-plan`. Outside a boundary it scrolls the
  `[data-popup-scroller]` it is in (the page), fitting it within the window.
  As the window or the container it scrolls resizes, it plans again and
  scrolls at once. When no scroll can fit it, the popup scrolls inside as
  usual. It can be turned on while the popup is open (`update-popup!`)."
  [^js event content & {:keys [id as-mask? as-dropdown? as-content?
                               focus-trigger? align root-props content-props
                               on-before-hide on-after-hide trigger-id target] :as opts}]
  (let [id (or id (gen-id))
        *target (volatile! nil)
        browser-event (or (some-> event .-nativeEvent) event)
        position (cond
                   (vector? event) event

                   (or (and (exists? js/MouseEvent)
                            (instance? js/MouseEvent browser-event))
                       (instance? js/goog.events.BrowserEvent event))
                   (do (vreset! *target (.-target browser-event))
                       [(.-clientX event) (.-clientY event)])

                   (and (exists? js/Element)
                        (instance? js/Element event))
                   (let [^js rect (.getBoundingClientRect event)
                         left (.-left rect)
                         width (.-width rect)
                         height (.-height rect)
                         bottom (.-bottom rect)]
                     (vreset! *target event)
                     [(+ left (case (keyword align)
                                :start 0
                                :end width
                                (/ width 2)))
                      (- (- bottom height)
                        ;; minus default offset
                         (if as-mask? 6 0))
                      width (if as-mask? 1 height)])
                   (and (vector event) (= (count event) 2) (every? integer? event))
                   event
                   :else [0 0])]
    (some-> @*target (d/set-attr! "data-popup-active" (if (keyword? id) (name id) (str id))))
    (let [on-before-hide (fn [^js e]
                           (when-let [^js trigger (and (not (false? focus-trigger?))
                                                       (some-> @*target (.closest "[tabindex='0']")))]
                             (js/setTimeout #(.focus trigger) 16))
                           (some-> on-before-hide (apply [e])))]
      (upsert-popup!
       (merge opts
              {:id id :target (or (deref *target) target)
               :trigger-id trigger-id
               :open? true :content content :position position
               :as-dropdown? as-dropdown?
               :as-content? as-content?
               :root-props root-props
               :on-before-hide on-before-hide
               :on-after-hide on-after-hide
               :content-props (cond-> content-props
                                (not (nil? align))
                                (assoc :align (name align)))})))))

(defn hide!
  ([] (when-let [id (some-> (get-popups) (last) :id)] (hide! id 0)))
  ([id] (hide! id 0 {}))
  ([id delay] (hide! id delay {}))
  ([id delay {:keys [_all? ^js event]}]
   (when-let [popup (get-popup id)]
     (let [config (last popup)
           target (:target config)
           f (fn []
               (detach-popup! id)
               (some-> (:on-after-hide config) (apply [])))]
       (when (not (false? (some-> (:on-before-hide config) (apply [event]))))
         (some-> target (d/remove-attr! "data-popup-active"))
         (if (and (number? delay) (> delay 0))
           (js/setTimeout f delay)
           (f)))))))

(defn hide-all!
  []
  (doseq [{:keys [id]} @*popups]
    (hide! id 0 {:all? true})))

(defn popup-boundary
  "The `[data-popup-boundary]` a popup anchored at `el` has to stay in. A popup
  opened from inside another popup inherits that popup's boundary."
  [^js el]
  (loop [^js el el
         seen #{}]
    (when el
      (or (.closest el "[data-popup-boundary]")
          (let [owner-id (some-> (.closest el "[data-popup-id]")
                                 (.getAttribute "data-popup-id"))]
            (when (and owner-id (not (contains? seen owner-id)))
              (recur (some->> @*popups
                              (some #(when (= owner-id (str (:id %))) %))
                              :target)
                     (conj seen owner-id))))))))

(defn- room-scroller
  "The container a `:make-room?` popup anchored at `el` scrolls: its boundary,
  or outside one the `[data-popup-scroller]` its anchor is in (the page),
  which scrolls without bounding the popup. A popup opened from inside
  another popup there has none: its anchor isn't on the page."
  [^js el]
  (or (popup-boundary el)
      (some-> el (.closest "[data-popup-scroller]"))))

(def ^:private min-popup-room
  "Below this much room on its better side a popup is too cramped to use."
  160)

(defn- popup-side
  "Which side of its anchor (`y`, `height`) a popup opens on, given the room
  between `top` and `bottom`: below when there is plenty of room there, above
  when there is more room above by `flip-margin` or too little below to be
  usable. A dialog body is short, so it flips with a smaller margin than the
  window does."
  [[top bottom] y height flip-margin]
  (let [above (- y top)
        below (- bottom (+ y height))]
    (cond
      (> below 280) "bottom"
      (> (- above below) flip-margin) "top"
      (and (< below min-popup-room) (> above below)) "top"
      :else "bottom")))

(defn- roomy-boundary
  "`boundary` when a popup anchored at `y`/`height` has usable room inside it
  on at least one side; otherwise nil, so a popup in a cramped window may
  overlap the footer rather than shrink to a sliver."
  [^js boundary y height]
  (when boundary
    (let [rect (.getBoundingClientRect boundary)]
      (when (>= (max (- y (.-top rect))
                     (- (.-bottom rect) (+ y height)))
                min-popup-room)
        boundary))))

(defn- boundary-side
  "`popup-side` within `boundary`, or the window without one."
  [^js boundary y height]
  (if boundary
    (let [rect (.getBoundingClientRect boundary)]
      (popup-side [(.-top rect) (.-bottom rect)] y height 40))
    (popup-side [0 js/window.innerHeight] y height 100)))

(defn auto-side
  "The side a popup that picks its own (`:auto-side?`) opens on, anchored at
  `y`/`height` and belonging to `target`: what it would do, for a caller that
  places it otherwise when that is above."
  [^js target y height]
  (boundary-side (roomy-boundary (popup-boundary target) y height) y height))

;; ---------------------------------------------------------------------------
;; Making room: a `:make-room?` popup scrolls its boundary (or the page) to
;; fit whole.

(def ^:private side-reserve
  "Room a popup takes beyond its own height, its side offset and its collision
  padding on the side it opens on: what shui.css keeps free under the
  available height (`.ui__dropdown-menu-content` 10px below and 20px above,
  `.ui__popover-content` 20px and 40px)."
  {:dropdown {"bottom" 10 "top" 20}
   :popover {"bottom" 20 "top" 40}})

(def ^:private collision-padding
  "Kept between a popup and its boundary's edges, and the window's once it
  made room past them."
  8)

(defn- side-reserves
  "`side-reserve` for a popup of `kind` placed `side-offset` px from its anchor
  (the 4px shui's popup contents default to, or its own, negative when it lies
  over its anchor), kept `padding` px from the edges it collides with."
  [kind side-offset padding]
  (into {}
        (map (fn [[side px]] [side (+ px side-offset padding)]))
        (side-reserve kind)))

(defn- side-offset
  [content-props]
  (or (:sideOffset content-props) (:side-offset content-props) 4))

(defn- room-delta
  "How far (px, positive = down) a scroll container has to scroll so a popup
  needing `need` px fits within `area` ([top bottom]) on `side` of its anchor
  (`anchor` [top bottom], which moves with the scroll), with the anchor kept
  inside the container's visible box `view` ([top bottom]). 0 when it fits
  already, nil when no scroll fits it. Scrolling up stops at `scroll-top` 0;
  scrolling down never runs out, as the caller adds room at the end."
  [{:keys [side need area view anchor scroll-top]}]
  (let [[area-top area-bottom] area
        [view-top view-bottom] view
        [anchor-top anchor-bottom] anchor]
    (if (= side "top")
      (let [d (js/Math.floor (min 0 (- anchor-top area-top need)))]
        (cond
          (zero? d) 0
          (and (<= (- anchor-bottom d) view-bottom)
               (>= (+ scroll-top d) 0)) d))
      (let [d (js/Math.ceil (max 0 (- need (- area-bottom anchor-bottom))))]
        (cond
          (zero? d) 0
          (>= (- anchor-top d) view-top) d)))))

(defn make-room-plan
  "Where a `:make-room?` popup of natural `height` goes when it doesn't fit on
  `side` (\"top\" or \"bottom\") within `area` (:boundary or :window), the
  places it is bounded by now. Tries its side, then the other side unless its
  side is `fixed-side?`, first within the boundary (`boundary`, the visible box
  [top bottom]; nil outside one) and then within the window (`window` [top
  bottom], so it may overlap a dialog footer), and returns the first a scroll
  of the container it is in fits it in as `{:side :area :delta}`, `:delta`
  being the scroll in px (positive = down). nil when it fits where it is or
  nowhere, so it keeps scrolling inside. `view` is that container's visible
  box, the boundary's by default: the anchor stays in it. `reserves` maps a
  side to the room the popup takes beyond its height."
  [{:keys [height side fixed-side? area reserves boundary view window anchor scroll-top]}]
  (let [delta (fn [area side]
                (room-delta {:side side
                             :need (+ height (get reserves side))
                             :area (if (= area :window) window boundary)
                             :view (or view boundary)
                             :anchor anchor
                             :scroll-top scroll-top}))
        sides (if fixed-side?
                [side]
                [side (if (= side "top") "bottom" "top")])]
    (when-not (= 0 (delta area side))
      (some (fn [[area side]]
              (when-let [d (delta area side)]
                {:side side :area area :delta d}))
            (for [area (if boundary [:boundary :window] [:window])
                  side sides]
              [area side])))))

(defn- boundary-room
  "Room (px) a `:make-room?` popup added at the end of `boundary`."
  [^js boundary]
  (let [room (js/parseFloat (.getPropertyValue (.-style boundary) "--popup-room"))]
    (if (js/isNaN room) 0 room)))

(defn- set-room-style!
  [^js boundary px]
  (if (pos? px)
    (do (.setProperty (.-style boundary) "--popup-room" (str px "px"))
        (.setAttribute boundary "data-popup-room" ""))
    (do (.removeProperty (.-style boundary) "--popup-room")
        (.removeAttribute boundary "data-popup-room"))))

(defn- content-height
  "Scroll height of `boundary` without the room popups added, also when its
  content is shorter than the boundary, where scrollHeight stops at
  clientHeight. Read with more room than the boundary is tall, so the
  content plus room always overflows; growing the room never moves the
  scroll position, and the room is back before anything paints."
  [^js boundary]
  (let [room (boundary-room boundary)
        probe (+ room (.-clientHeight boundary))]
    (set-room-style! boundary probe)
    (let [height (- (.-scrollHeight boundary) probe)]
      (set-room-style! boundary room)
      height)))

(defn- room-needed
  "Room `boundary` needs at its end to scroll to `scroll-top`."
  [^js boundary scroll-top]
  (if (pos? scroll-top)
    (max 0 (js/Math.ceil (- (+ scroll-top (.-clientHeight boundary))
                            (content-height boundary))))
    0))

(defonce ^:private *trimmed-boundaries (js/WeakSet.))

(defonce ^:private *room-scrolls
  ;; Boundary -> stops its `scroll-making-room!` under way, which holds the
  ;; room it added until it gets there.
  (js/WeakMap.))

(declare trim-room!)

(defn- set-boundary-room!
  "Adds `px` of room at the end of `boundary` (drawn by shui.css; the page
  draws its own), so it can scroll past its content, and trims it as the
  boundary scrolls back."
  [^js boundary px]
  (set-room-style! boundary px)
  (if (pos? px)
    (when-not (.has *trimmed-boundaries boundary)
      (.add *trimmed-boundaries boundary)
      (.addEventListener boundary "scroll" trim-room! #js {:passive true}))
    (do
      (.delete *trimmed-boundaries boundary)
      (.removeEventListener boundary "scroll" trim-room! #js {:passive true}))))

(defn- trim-room!
  "Once no open popup holds the room at the end of a boundary, drops all of it
  that is out of view below, so the content never moves; scrolling back up
  drops the rest. Takes the boundary or its scroll event."
  [^js boundary-or-event]
  (let [^js boundary (if (instance? js/Event boundary-or-event)
                       (.-currentTarget boundary-or-event)
                       boundary-or-event)
        room (boundary-room boundary)]
    (when (and (pos? room)
               (not (.has *room-scrolls boundary))
               (not-any? #(identical? boundary (get-in % [:room :scroller])) @*popups))
      (let [needed (room-needed boundary (.-scrollTop boundary))]
        (when (< needed room)
          (set-boundary-room! boundary needed))))))

(defn- scroll-behavior
  []
  (if (.-matches (js/window.matchMedia "(prefers-reduced-motion: reduce)"))
    "instant"
    "smooth"))

(defn- popup-content-el
  [id]
  (js/document.querySelector (str "[data-popup-id=\"" (js/CSS.escape (str id)) "\"]")))

(defn- make-room!
  "Scrolls `scroller`, the popup's boundary or the page, so the popup `id`
  (rendered as `content`) fits whole, when `make-room-plan` finds a place for
  it, and records that place in the popup's `:room`. It keeps that place while
  it fits there.

  After the window or `scroller` resized (`resized?`) it plans as a popup
  opened now would, from the boundary if that has room, and scrolls at once,
  so it keeps up while the window is dragged. Where it fits as it is, or
  nowhere, it takes the area a popup opened now would have."
  [id ^js content ^js scroller *target resized?]
  (when-let [[_ {:keys [position force-popover? room target auto-side? content-props]}] (get-popup id)]
    (let [[_ y _ height] position
          anchor [y (+ y (or height 0))]
          boundary (popup-boundary target)
          rect (.getBoundingClientRect scroller)
          view-top (+ (.-top rect) (.-clientTop scroller))
          view [view-top (+ view-top (.-clientHeight scroller))]
          scroll-top (.-scrollTop scroller)
          area (if (and room (not resized?))
                 (:area room)
                 (if (roomy-boundary boundary y height) :boundary :window))
          plan (make-room-plan
                {:height (+ (.-scrollHeight content)
                            (- (.-offsetHeight content) (.-clientHeight content)))
                 :side (or (.getAttribute content "data-side") "bottom")
                 ;; It names its own side: making room on the other would
                 ;; move it there.
                 :fixed-side? (false? auto-side?)
                 :area area
                 ;; A page has no padding at the window's edges.
                 :reserves (side-reserves (if force-popover? :popover :dropdown)
                                          (side-offset content-props)
                                          (if boundary collision-padding 0))
                 :boundary (when boundary view)
                 :view view
                 :window [0 js/window.innerHeight]
                 :anchor anchor
                 :scroll-top scroll-top})]
      (if plan
        (let [target (+ scroll-top (:delta plan))
              needed (room-needed scroller target)]
          (update-popup! id :room (assoc (select-keys plan [:side :area]) :scroller scroller))
          (when (> needed (boundary-room scroller))
            (set-boundary-room! scroller needed))
          (cond
            resized?
            (do (vreset! *target target)
                (.scrollTo scroller #js {:top target :behavior "instant"}))

            ;; A smooth scroll already on its way there isn't restarted.
            (not= target @*target)
            (do (vreset! *target target)
                (.scrollTo scroller #js {:top target :behavior (scroll-behavior)}))))
        (when (and room (not= area (:area room)))
          (update-popup! id [:room :area] area))))))

(defn- anchor-corner
  "Where `el`, a popup's anchor, is on screen ([left top]); nil once it has
  left the page."
  [^js el]
  (when (some-> el .-isConnected)
    (let [rect (.getBoundingClientRect el)]
      [(.-left rect) (.-top rect)])))

(def ^:private popup-nesting
  "How many popups anchored within each other `refresh-popup-positions!` has
  follow each other within the frame: two for a property's toolbar and the
  list of the select in it, and one more."
  3)

(defn- refresh-popup-positions!
  "Has floating-ui place the open popups again. It measures a popup's
  collision boundary only as the popup's anchor moves, the popup resizes, or
  the window or the visual viewport scrolls or resizes. A dialog body easing
  to its new height after the window resized does none of those, so its
  popups would keep the room they had then; a scroll of the visual viewport,
  which floating-ui listens to for every popup, has them measure it again.
  They move within the frame (`ReactDOM.flushSync`), each where its anchor
  was as they measured: a popup anchored in another one, as a select in a
  property's toolbar is, would stay where that one was until something else
  had it measure again. So until the frame is painted, as any popup moves,
  they all measure again, for up to `popup-nesting` popups within each other."
  []
  (when-let [^js viewport (.-visualViewport js/window)]
    (let [refresh! #(.dispatchEvent viewport (js/Event. "scroll"))
          *rounds (volatile! 0)
          moved? (fn [^js record]
                   (not= (.-oldValue record) (.getAttribute (.-target record) "style")))
          observer (js/MutationObserver.
                    (fn [records ^js observer]
                      (when (some moved? records)
                        (if (< (vswap! *rounds inc) popup-nesting)
                          (refresh!)
                          (.disconnect observer)))))]
      (doseq [^js wrapper (array-seq (.querySelectorAll js/document "[data-radix-popper-content-wrapper]"))]
        (.observe observer wrapper #js {:attributeFilter #js ["style"] :attributeOldValue true}))
      (refresh!)
      (js/requestAnimationFrame #(.disconnect observer)))))

(defn making-room?
  "Whether a `scroll-making-room!` is under way in `boundary`."
  [^js boundary]
  (.has *room-scrolls boundary))

(def ^:private room-scroll-ms
  "How long `scroll-making-room!` takes: short, as the popup it makes room for
  is open meanwhile. It ends on the first frame after, so it is seen to move
  for up to a frame longer."
  180)

(defn scroll-making-room!
  "Scrolls `boundary` down by `delta` px, adding room at its end where its
  content runs out, as `:make-room?` popups do: for a popup that makes its own
  room, instead of `:make-room?`. Eases out over `room-scroll-ms`, or goes at
  once with reduced motion. After each step it calls `on-step`, then has the
  open popups place themselves: they measure their room and move within the
  frame (`refresh-popup-positions!`). It holds the room until it
  gets there; afterwards the room goes only as the boundary scrolls back
  (`trim-room!`), so the content stays where it was taken. Starting another
  on the same boundary stops this one where it is. Returns a fn that stops
  it."
  [^js boundary delta on-step]
  (some-> (.get *room-scrolls boundary) (apply []))
  (let [from (.-scrollTop boundary)
        target (+ from delta)
        needed (room-needed boundary target)
        step! (fn [top]
                ;; Each step at once, whatever the boundary's own
                ;; `scroll-behavior`.
                (.scrollTo boundary #js {:top top :behavior "instant"})
                (some-> on-step (apply []))
                (refresh-popup-positions!))]
    (when (> needed (boundary-room boundary))
      (set-boundary-room! boundary needed))
    (if (= "instant" (scroll-behavior))
      (do (step! target)
          (constantly nil))
      (let [start (js/performance.now)
            *frame (volatile! nil)
            stop! (fn stop! []
                    (some-> @*frame js/cancelAnimationFrame)
                    (when (identical? stop! (.get *room-scrolls boundary))
                      (.delete *room-scrolls boundary)))
            frame (fn frame [now]
                    (let [p (-> (- now start) (/ room-scroll-ms) (max 0) (min 1))]
                      ;; Ease out (quadratic): it moves most in its first frames.
                      (step! (+ from (* delta (- 1 (* (- 1 p) (- 1 p))))))
                      (if (< p 1)
                        (vreset! *frame (js/requestAnimationFrame frame))
                        (stop!))))]
        (.set *room-scrolls boundary stop!)
        (vreset! *frame (js/requestAnimationFrame frame))
        stop!))))

(defn- watch-room!
  "While the `:make-room?` popup `id` is open: makes room when it opens (or
  turns `:make-room?` on) and whenever its content grows, and moves it with
  its anchor as the container it makes room in scrolls. As the window or that
  container resizes, which a dialog body does over a few frames, it moves the
  popup with its anchor and plans again, once a frame: a shorter window needs
  more room, and a taller one has the popup measure its room again. Returns
  the cleanup."
  [id]
  (when-let [[_ {anchor-el :target position :position}] (get-popup id)]
    (when-let [^js scroller (room-scroller anchor-el)]
      (let [*last-top (volatile! (.-scrollTop scroller))
            *size (volatile! [(.-clientWidth scroller) (.-clientHeight scroller)])
            *target (volatile! nil)
            *frame (volatile! nil)
            *content (volatile! nil)
            *resized? (volatile! false)
            *observer (volatile! nil)
            ;; How far the popup's position is from its anchor's corner. A
            ;; resize can move the anchor without a scroll (a dialog
            ;; re-centring, the page's content reflowing), and the popup
            ;; keeps this distance.
            offset (when-let [[left top] (anchor-corner anchor-el)]
                     (let [[x y] position]
                       [(- x left) (- y top)]))
            ;; The anchor scrolls with the container; the popup's position
            ;; follows it.
            follow! (fn []
                      (let [top (.-scrollTop scroller)
                            dy (- top @*last-top)]
                        (vreset! *last-top top)
                        (when-not (zero? dy)
                          (when-let [[_ config] (get-popup id)]
                            (update-popup! id :position (update (:position config) 1 - dy))))))
            re-anchor! (fn []
                         (when-let [[left top] (and offset (anchor-corner anchor-el))]
                           (when-let [[_ config] (get-popup id)]
                             (let [[dx dy] offset
                                   [x y] (:position config)
                                   x' (+ left dx)
                                   y' (+ top dy)]
                               (when-not (and (== x x') (== y y'))
                                 (update-popup! id :position
                                                (assoc (:position config) 0 x' 1 y')))))))
            check! (fn []
                     (vreset! *frame nil)
                     (when-let [^js content @*content]
                       (follow!)
                       (let [resized? @*resized?]
                         (vreset! *resized? false)
                         (when resized? (re-anchor!))
                         (make-room! id content scroller *target resized?)
                         (when resized?
                           ;; It scrolled at once: follow now, not a frame
                           ;; later, as the window is dragged.
                           (follow!)
                           (refresh-popup-positions!)))))
            schedule! (fn []
                        (when-not @*frame
                          (vreset! *frame (js/requestAnimationFrame check!))))
            on-window-resize! (fn [_]
                                (vreset! *resized? true)
                                (schedule!))
            ;; The content's children keep their natural size while the
            ;; content itself is capped by its max-height. The scroller is
            ;; observed for its size: its first report is no resize.
            on-resize! (fn [entries]
                         (when (some #(identical? scroller (.-target ^js %)) entries)
                           (let [size [(.-clientWidth scroller) (.-clientHeight scroller)]]
                             (when (not= size @*size)
                               (vreset! *size size)
                               (vreset! *resized? true))))
                         (schedule!))
            observe! (fn observe! [tries]
                       (vreset! *frame nil)
                       (if-let [^js content (popup-content-el id)]
                         (let [observer (js/ResizeObserver. on-resize!)]
                           (vreset! *content content)
                           (vreset! *observer observer)
                           (doseq [child (array-seq (.-children content))]
                             (.observe observer child))
                           (.observe observer scroller))
                         (when (pos? tries)
                           (vreset! *frame (js/requestAnimationFrame #(observe! (dec tries)))))))]
        (.addEventListener scroller "scroll" follow! #js {:passive true})
        (.addEventListener js/window "resize" on-window-resize!)
        (observe! 30)
        (fn []
          (some-> @*frame js/cancelAnimationFrame)
          (some-> ^js @*observer .disconnect)
          (.removeEventListener scroller "scroll" follow! #js {:passive true})
          (.removeEventListener js/window "resize" on-window-resize!)
          (trim-room! scroller))))))

(defonce ^:private *escape-events (js/WeakSet.))

(defn mark-escape-handled!
  "Marks an Escape keydown as consumed by a layer inside a dialog, so the
  dialog leaves it alone (`escape-handled?`). Popups mark theirs; anything
  else that Esc closes inside a dialog (e.g. a property's value editor) can
  too. Takes a DOM event or React's wrapper of one."
  [^js e]
  (.add *escape-events (or (.-nativeEvent e) e)))

(defn escape-handled?
  "Whether a popup consumed this Escape keydown, so the dialog it was opened
  from must leave it alone: a popup handled it (caret popups keep focus in
  the editor), or it was pressed inside one (e.g. a Radix select menu)."
  [^js e]
  (or (.has *escape-events (or (.-nativeEvent e) e))
      (and (.-defaultPrevented e)
           (let [target (.-target e)]
             (and (some? target)
                  (fn? (.-closest target))
                  (some? (.closest target "[data-radix-popper-content-wrapper]")))))))

(defn escape-pending?
  "For Escape handlers that run before popups see the key (document capture
  phase): whether an open popup is about to take it, so the handler should
  leave it to the popup."
  [^js e]
  (or (boolean (some #(not (false? (:open? %))) @*popups))
      (let [target (.-target e)]
        (and (some? target)
             (fn? (.-closest target))
             (some? (.closest target "[data-radix-popper-content-wrapper]"))))))

(hsx/defc x-popup
  [{:keys [id open? content position as-dropdown? as-content? force-popover?
           auto-side? as-mask? _auto-focus? target root-props content-props
           make-room? room _on-before-hide _on-after-hide]
    :as _props}]
  (hooks/use-effect!
   (fn [] (when (and make-room? open?) (watch-room! id)))
   [id make-room? open?])
  (when-let [[x y _ height] position]
    (let [popup-root (if (not force-popover?) dropdown-menu popover)
          popup-trigger (if (not force-popover?) dropdown-menu-trigger popover-trigger)
          popup-content (if (not force-popover?) dropdown-menu-content popover-content)
          ;; A container can mark itself as the area its popups must stay in
          ;; (e.g. a dialog body above its footer). The popup then sizes,
          ;; flips and shifts against it instead of the window. A popup that
          ;; made room (`:make-room?`) keeps the side and area it made room
          ;; in.
          ^js boundary (case (:area room)
                         :boundary (popup-boundary target)
                         :window nil
                         (roomy-boundary (popup-boundary target) y height))
          auto-side-fn #(boundary-side boundary y height)
          auto-side? (if (boolean? auto-side?) auto-side? true)
          content-props (cond-> (assoc content-props :data-popup-id (str id))
                          (and (not as-mask?) auto-side?) (assoc :side (auto-side-fn))
                          (:side room) (assoc :side (:side room))
                          (and boundary (not (contains? content-props :collision-boundary)))
                          (assoc :collision-boundary boundary
                                 :collision-padding collision-padding)
                          (and (= :window (:area room)) (popup-boundary target))
                          (assoc :collision-padding collision-padding)
                          ;; Its anchor moves while the boundary (or page) scrolls
                          ;; to make room; place it every frame so it keeps up.
                          (and make-room? (room-scroller target))
                          (assoc :update-position-strategy "always"))
          handle-key-escape! (fn [^js e]
                               (mark-escape-handled! e)
                               (when-not (false? (some-> content-props (:onEscapeKeyDown) (apply [e])))
                                 (hide! id 1 {:event e})))
          handle-pointer-outside! (fn [^js e]
                                    (when-not (false? (some-> content-props (:onPointerDownOutside) (apply [e])))
                                      (hide! id 1 {:event e})))]
      (popup-root
       (merge root-props {:open open?})
       (popup-trigger
        {:as-child true}
        (button {:class "overflow-hidden fixed p-0 opacity-0"
                 :style {:height (if (and (number? height)
                                          (> height 0))
                                   height 1)
                         :width 1
                         :top y
                         :left x}} ""))
       (let [content-props (cond-> (merge content-props {:onEscapeKeyDown handle-key-escape!
                                                         :onPointerDownOutside handle-pointer-outside!})
                             as-mask?
                             (assoc :data-as-mask true)

                             (and (not force-popover?)
                                  (not as-dropdown?))
                             (assoc :on-key-down (fn [^js e]
                                                   (some-> content-props :on-key-down (apply [e]))
                                                   (set! (. e -defaultPrevented) true))
                                    :on-pointer-move #(set! (. % -defaultPrevented) true)))
             content (if (fn? content)
                       (content (cond-> {:id id}
                                  as-content?
                                  (assoc :content-props content-props))) content)]
         (if as-content?
           content
           (popup-content content-props content)))))))

(hsx/defc install-popups
  []
  (let [[popups _set-popups!] (use-atom *popups)]
    (hooks/use-effect! scrollbar/install! [])
    [:<>
     (for [config popups
           :when (and (map? config) (:id config) (not (:all? config)))]
       ^{:key (:id config)}
       [x-popup config])]))
