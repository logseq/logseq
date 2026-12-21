(ns frontend.components.popup-test
  (:require [cljs.test :refer [deftest is testing]]
            [logseq.shui.dialog.core :as shui-dialog]
            [logseq.shui.popup.core :as shui-popup]
            [logseq.shui.popup.scrollbar :as scrollbar]
            [logseq.shui.select.core :as shui-select]))

(deftest popup-without-anchor-event-test
  (let [id :popup-without-anchor]
    (is (= id (shui-popup/show! nil (fn [] [:div "Downloading"]) {:id id})))
    (is (some? (shui-popup/get-popup id)))
    (shui-popup/hide! id)))

(defn- fake-el
  "A stand-in for a DOM element: `closest` answers from `closest-map`, a map of
  selector to element."
  [closest-map & {:keys [attrs]}]
  #js {:closest (fn [selector] (get closest-map selector))
       :getAttribute (fn [k] (get attrs k))
       :removeAttribute (fn [_k])})

(deftest popup-boundary-test
  (let [popup-boundary #'shui-popup/popup-boundary
        dialog-body (fake-el {})]
    (testing "no boundary outside a marked container"
      (is (nil? (popup-boundary nil)))
      (is (nil? (popup-boundary (fake-el {})))))
    (testing "the nearest marked container bounds the popup"
      (is (identical? dialog-body
                      (popup-boundary (fake-el {"[data-popup-boundary]" dialog-body})))))
    (testing "a popup opened from inside another popup inherits its boundary"
      (let [id :popup-boundary-owner
            owner-target (fake-el {"[data-popup-boundary]" dialog-body})
            popup-content (fake-el {} :attrs {"data-popup-id" (str id)})
            nested-target (fake-el {"[data-popup-id]" popup-content})]
        (shui-popup/show! [10 10] (fn [] [:div "Choose"]) {:id id :target owner-target})
        (is (identical? dialog-body (popup-boundary nested-target)))
        (shui-popup/hide! id)
        (is (nil? (popup-boundary nested-target))
            "no boundary once the owner popup is gone")))
    (testing "popups opened from each other don't loop"
      (let [content-a (fake-el {} :attrs {"data-popup-id" (str :popup-cycle-a)})
            content-b (fake-el {} :attrs {"data-popup-id" (str :popup-cycle-b)})
            target-a (fake-el {"[data-popup-id]" content-b})
            target-b (fake-el {"[data-popup-id]" content-a})]
        (shui-popup/show! [10 10] (fn [] [:div "A"]) {:id :popup-cycle-a :target target-a})
        (shui-popup/show! [10 10] (fn [] [:div "B"]) {:id :popup-cycle-b :target target-b})
        (is (nil? (popup-boundary target-a)))
        (shui-popup/hide! :popup-cycle-a)
        (shui-popup/hide! :popup-cycle-b)))))

(deftest popup-side-test
  (let [popup-side #'shui-popup/popup-side]
    (testing "opens below when there is plenty of room there"
      (is (= "bottom" (popup-side [0 760] 400 20 100))))
    (testing "a dialog body flips to the roomier side with a smaller margin than the window"
      ;; 290px above, 208px below
      (is (= "top" (popup-side [126 649] 416 25 40)))
      (is (= "bottom" (popup-side [126 649] 416 25 100))))
    (testing "flips when the room below is too small to use"
      (is (= "top" (popup-side [0 400] 200 60 100))))
    (testing "stays below when above isn't roomier"
      (is (= "bottom" (popup-side [0 400] 150 20 40))))))

(deftest roomy-boundary-test
  (let [roomy-boundary #'shui-popup/roomy-boundary
        boundary #js {:getBoundingClientRect (fn [] #js {:top 100 :bottom 400})}]
    (is (nil? (roomy-boundary nil 200 20)))
    (testing "a boundary with usable room on one side bounds the popup"
      (is (identical? boundary (roomy-boundary boundary 300 20))))
    (testing "a cramped boundary is dropped so the popup uses the window"
      (is (nil? (roomy-boundary boundary 220 40))))))

(deftest make-room-plan-test
  ;; A 1280x760 dialog body spans 126-649 on screen; the window is 760 tall.
  (let [plan (fn [opts]
               (shui-popup/make-room-plan
                (merge {:reserves {"bottom" 22 "top" 32}
                        :area :boundary
                        :boundary [126 649]
                        :window [0 760]
                        :scroll-top 0}
                       opts)))]
    (testing "a popup that fits where it is leaves the boundary alone"
      (is (nil? (plan {:height 300 :side "bottom" :anchor [200 224]}))))
    (testing "scrolls down just enough to fit below the anchor in the boundary"
      ;; 398 + 22 needed, 649 - 368 = 281 there
      (is (= {:side "bottom" :area :boundary :delta 139}
             (plan {:height 398 :side "bottom" :anchor [344 368]})))
      (is (= {:side "bottom" :area :boundary :delta 140}
             (plan {:height 398.5 :side "bottom" :anchor [344 368]}))
          "rounds up, so no sub-pixel inner scroll is left"))
    (testing "scrolls up to fit above the anchor"
      (is (= {:side "top" :area :boundary :delta -56}
             (plan {:height 398 :side "top" :anchor [500 524] :scroll-top 300}))))
    (testing "can't scroll above the top: takes the other side instead"
      (is (= {:side "bottom" :area :boundary :delta 37}
             (plan {:height 398 :side "top" :anchor [242 266] :scroll-top 40}))))
    (testing "too tall for the boundary: fits within the window, past the footer"
      ;; Repeat expanded after the first scroll: the anchor sits at 205
      (is (= {:side "bottom" :area :window :delta 9}
             (plan {:height 518 :side "bottom" :anchor [205 229] :scroll-top 139})))
      ;; 1024x640: the body (126-559) opened it above its anchor
      (is (= {:side "bottom" :area :window :delta 148}
             (plan {:height 398 :side "top" :anchor [344 368]
                    :boundary [126 559] :window [0 640]}))))
    (testing "planned again after the window shrinks: as much scroll as opening there"
      ;; Opened at 1280x760 it scrolled 139 (above), which left its anchor at
      ;; 205. At 1280x600 the body spans 126-529: room in it would take the
      ;; anchor out of view, so it fits within the window, past the footer.
      (let [shrunk {:boundary [126 529] :window [0 600]}]
        (is (= {:side "bottom" :area :window :delta 49}
               (plan (merge shrunk {:height 398 :side "bottom" :anchor [205 229]
                                    :scroll-top 139}))))
        (is (= {:side "bottom" :area :window :delta 188}
               (plan (merge shrunk {:height 398 :side "bottom" :anchor [344 368]})))
            "opened there: 139 + 49")))
    (testing "keeps the place it made room in while it fits there"
      (is (nil? (plan {:height 518 :side "bottom" :area :window :anchor [196 220]}))))
    (testing "nowhere to fit it (a 480px window): nil, so it scrolls inside"
      (is (nil? (plan {:height 398 :side "bottom" :area :window :anchor [270 294]
                       :boundary [126 439] :window [0 480]})))
      (is (nil? (plan {:height 518 :side "bottom" :anchor [344 368]
                       :boundary [126 559] :window [0 640]}))))
    (testing "popovers keep more room free than dropdowns"
      (is (= {:side "bottom" :area :boundary :delta 149}
             (plan {:height 398 :side "bottom" :anchor [344 368]
                    :reserves {"bottom" 32 "top" 52}}))))
    (testing "a popup that names its own side makes room on it only"
      (is (= {:side "bottom" :area :boundary :delta 139}
             (plan {:height 398 :side "bottom" :anchor [344 368] :fixed-side? true})))
      (is (nil? (plan {:height 398 :side "top" :anchor [242 266] :scroll-top 40
                       :fixed-side? true}))
          "where it can't, it scrolls inside rather than take the other side"))
    (testing "on a page, with no boundary, it fits within the window"
      ;; A 1280x600 page scrolls in 48-600 under the header.
      (is (= {:side "bottom" :area :window :delta 41}
             (plan {:height 443 :side "bottom" :area :window :fixed-side? true
                    :reserves {"bottom" -18} :anchor [188 216]
                    :boundary nil :view [48 600] :window [0 600]})))
      (is (nil? (plan {:height 443 :side "bottom" :area :window :fixed-side? true
                       :reserves {"bottom" -18} :anchor [188 216]
                       :boundary nil :view [48 480] :window [0 480]}))
          "the anchor would leave the page's view: it scrolls inside"))))

(defn- with-globals
  "Runs `f` with the JS globals in `m` (name -> value) set, then restores them."
  [m f]
  (let [g js/globalThis
        saved (into {} (map (fn [k] [k (aget g k)])) (keys m))]
    (doseq [[k v] m] (aset g k v))
    (try (f)
         (finally
           (doseq [[k v] saved]
             (if (undefined? v) (js-delete g k) (aset g k v)))))))

;; A 523px dialog body at y 126 (or a `client-height` scroller at `top`)
;; holding `content-height` px of content. Its
;; scroll height stops at its own height when the content is shorter, it
;; draws the room popups add (shui.css) only while marked, and `scrollTo`
;; clamps like a browser. Its `clientHeight` can be set, as a resize would,
;; and it records its listeners (`listeners`, type -> fns) and the behavior
;; of each scroll (`behaviors`).
(defn- fake-boundary
  [content-height & {:keys [top client-height] :or {top 126 client-height 523}}]
  (let [props (atom {})
        attrs (atom #{})
        listeners (atom {})
        behaviors (atom [])
        ^js b #js {:clientHeight client-height :clientWidth 896 :clientTop 0 :scrollTop 0
                   :listeners listeners :behaviors behaviors}
        room #(if (contains? @attrs "data-popup-room")
                (js/parseFloat (get @props "--popup-room"))
                0)]
    (js/Object.defineProperty b "scrollHeight"
                              #js {:get #(max (.-clientHeight b) (+ content-height (room)))})
    (set! (.-style b) #js {:getPropertyValue (fn [k] (get @props k ""))
                           :setProperty (fn [k v] (swap! props assoc k v))
                           :removeProperty (fn [k] (swap! props dissoc k))})
    (set! (.-setAttribute b) (fn [k _] (swap! attrs conj k)))
    (set! (.-removeAttribute b) (fn [k] (swap! attrs disj k)))
    (set! (.-addEventListener b) (fn [k f & _] (swap! listeners update k (fnil conj #{}) f)))
    (set! (.-removeEventListener b) (fn [k f & _] (swap! listeners update k disj f)))
    (set! (.-getBoundingClientRect b) (fn [] #js {:top top :bottom (+ top (.-clientHeight b))}))
    (set! (.-scrollTo b) (fn [^js opts]
                           (swap! behaviors conj (.-behavior opts))
                           (set! (.-scrollTop b)
                                 (max 0 (min (.-top opts) (- (.-scrollHeight b) (.-clientHeight b)))))))
    b))

(deftest make-room-scrolls-boundary-test
  (let [make-room! #'shui-popup/make-room!
        trim-room! #'shui-popup/trim-room!
        boundary-room #'shui-popup/boundary-room
        id :make-room-test
        ;; A 400px picker (398 + borders) capped at 259px below its anchor.
        content #js {:scrollHeight 398 :offsetHeight 259 :clientHeight 257
                     :getAttribute (fn [_] "bottom")}
        open! (fn [boundary]
                (shui-popup/show! [323 344 560 24] (fn [] [:div "Picker"])
                                  {:id id :make-room? true
                                   :target (fake-el {"[data-popup-boundary]" boundary})})
                (with-globals {"window" #js {:innerHeight 760
                                             :matchMedia (fn [_] #js {:matches false})}}
                  #(make-room! id content boundary (volatile! nil) false)))]
    (testing "content shorter than the body: the room also covers the gap below it"
      (let [boundary (fake-boundary 300)]
        (open! boundary)
        ;; 400 + 22 needed below the anchor, 281 there
        (is (= 141 (.-scrollTop boundary)))
        (is (= 364 (boundary-room boundary)))
        (is (= {:side "bottom" :area :boundary}
               (select-keys (:room (second (shui-popup/get-popup id))) [:side :area])))
        (testing "after close the room in view stays, so nothing jumps"
          (shui-popup/hide! id)
          (trim-room! boundary)
          (is (= 364 (boundary-room boundary))))
        (testing "scrolling back up drops it"
          (set! (.-scrollTop boundary) 40)
          (trim-room! boundary)
          (is (= 263 (boundary-room boundary)))
          (set! (.-scrollTop boundary) 0)
          (trim-room! boundary)
          (is (zero? (boundary-room boundary))))))
    (testing "content taller than the body: room only for the part past its end"
      (let [boundary (fake-boundary 570)]
        (open! boundary)
        (is (= 141 (.-scrollTop boundary)))
        (is (= 94 (boundary-room boundary)))
        (shui-popup/hide! id)))
    (testing "content long enough to scroll that far: no room"
      (let [boundary (fake-boundary 900)]
        (open! boundary)
        (is (= 141 (.-scrollTop boundary)))
        (is (zero? (boundary-room boundary)))
        (shui-popup/hide! id)))))

(deftest make-room-over-anchor-test
  ;; Add property's combobox lies over its 28px row (side offset -28) and
  ;; keeps its side; at its value step a datetime picker (441px + borders)
  ;; takes it over.
  (let [make-room! #'shui-popup/make-room!
        id :make-room-over-anchor
        content #js {:scrollHeight 441 :offsetHeight 300 :clientHeight 298
                     :getAttribute (fn [_] "bottom")}
        open! (fn [target scroller row-top window-height]
                (shui-popup/show! [245 row-top 136 28] (fn [] [:div "Picker"])
                                  {:id id :make-room? true :auto-side? false
                                   :content-props {:sideOffset -28}
                                   :target target})
                (with-globals {"window" #js {:innerHeight window-height
                                             :matchMedia (fn [_] #js {:matches false})}}
                  #(make-room! id content scroller (volatile! nil) false)))]
    (testing "in a 1280x760 dialog body: the row's height counts once"
      ;; 443 - 28 + 8 + 10 needed below the row's bottom (242), 407 there
      (let [boundary (fake-boundary 900)]
        (open! (fake-el {"[data-popup-boundary]" boundary}) boundary 214 760)
        (is (= 26 (.-scrollTop boundary)))
        (is (= {:side "bottom" :area :boundary}
               (select-keys (:room (second (shui-popup/get-popup id))) [:side :area])))
        (shui-popup/hide! id)))
    (testing "on a short 1280x600 page: the page scrolls, past its content"
      ;; No padding at the window's edges: 443 - 28 + 10 needed below the
      ;; row's bottom (216), 384 there
      (let [page (fake-boundary 470 :top 48 :client-height 552)]
        (open! (fake-el {"[data-popup-scroller]" page}) page 188 600)
        (is (= 41 (.-scrollTop page)))
        (is (= 123 (#'shui-popup/boundary-room page)))
        (is (= {:side "bottom" :area :window}
               (select-keys (:room (second (shui-popup/get-popup id))) [:side :area])))
        (shui-popup/hide! id)))
    (testing "a popup opened from inside another popup on the page has nothing to scroll"
      (let [room-scroller #'shui-popup/room-scroller
            owner-id :make-room-owner
            page (fake-el {})
            on-page (fake-el {"[data-popup-scroller]" page})
            owner-content (fake-el {} :attrs {"data-popup-id" (str owner-id)})]
        (shui-popup/show! [10 10] (fn [] [:div "Owner"]) {:id owner-id :target on-page})
        (is (identical? page (room-scroller on-page)))
        (is (nil? (room-scroller (fake-el {"[data-popup-id]" owner-content}))))
        (shui-popup/hide! owner-id)))))

;; The 400px picker above, opened at 1280x760 under an anchor at 344 in a
;; 523px dialog body holding 900px of content, then the window resized with
;; it open. At 1280x600 the body is 403px tall (126-529).
(defn- resized-picker
  []
  #js {:scrollHeight 398 :offsetHeight 259 :clientHeight 257
       :getAttribute (fn [_] "bottom")})

(defn- popup-room
  [id]
  (select-keys (:room (second (shui-popup/get-popup id))) [:side :area]))

(defn- move-popup!
  "Moves the popup `id`'s anchor by `dy`, as following a scroll does."
  [id dy]
  (shui-popup/update-popup! id :position
                            (update (:position (second (shui-popup/get-popup id))) 1 + dy)))

(deftest make-room-after-resize-test
  (let [make-room! #'shui-popup/make-room!
        id :make-room-resized
        boundary (fake-boundary 900)
        content (resized-picker)
        room! (fn [window-height resized?]
                (with-globals {"window" #js {:innerHeight window-height
                                             :matchMedia (fn [_] #js {:matches false})}}
                  #(make-room! id content boundary (volatile! nil) resized?)))]
    (shui-popup/show! [323 344 560 24] (fn [] [:div "Picker"])
                      {:id id :make-room? true
                       :target (fake-el {"[data-popup-boundary]" boundary})})
    (room! 760 false)
    (is (= 141 (.-scrollTop boundary)))
    (is (= ["smooth"] @(.-behaviors boundary)))
    (move-popup! id -141)
    (testing "a shorter window: it scrolls on at once, as far as opening there would"
      (set! (.-clientHeight boundary) 403)
      (room! 600 true)
      ;; Opened at 1280x600: 422 needed below 368, 232 there in the window
      (is (= 190 (.-scrollTop boundary)))
      (is (= "instant" (last @(.-behaviors boundary))))
      (is (= {:side "bottom" :area :window} (popup-room id))))
    (move-popup! id -49)
    (testing "the taller window again: it fits in the body, and is bounded by it again"
      (set! (.-clientHeight boundary) 523)
      (room! 760 true)
      (is (= 190 (.-scrollTop boundary)) "fitting, it doesn't move")
      (is (= {:side "bottom" :area :boundary} (popup-room id))))
    (testing "without a resize it keeps the place it made room in"
      (shui-popup/update-popup! id [:room :area] :window)
      (room! 760 false)
      (is (= {:side "bottom" :area :window} (popup-room id))))
    (shui-popup/hide! id)))

(deftest watch-room-on-resize-test
  (let [watch-room! #'shui-popup/watch-room!
        id :watch-room-resized
        boundary (fake-boundary 900)
        child #js {}
        content (doto (resized-picker) (aset "children" #js [child]))
        *anchor (atom {:left 323 :top 344})
        anchor (doto (fake-el {"[data-popup-boundary]" boundary})
                 (aset "isConnected" true)
                 (aset "getBoundingClientRect" #(clj->js @*anchor)))
        *frames (atom [])
        run-frame! (fn []
                     (let [frames @*frames]
                       (reset! *frames [])
                       (doseq [f frames] (f 16))))
        *observer (atom nil)
        report! (fn [& targets]
                  ((:callback @*observer) (into-array (map #(js-obj "target" %) targets))))
        *window-listeners (atom {})
        *viewport-events (atom [])
        window #js {:innerHeight 760
                    :matchMedia (fn [_] #js {:matches false})
                    :addEventListener (fn [k f] (swap! *window-listeners assoc k f))
                    :removeEventListener (fn [k f]
                                           (when (identical? f (get @*window-listeners k))
                                             (swap! *window-listeners dissoc k)))
                    :visualViewport #js {:dispatchEvent
                                         (fn [^js e] (swap! *viewport-events conj (.-type e)))}}
        scrolled! (fn [dy]
                    ;; The anchor scrolls with the body, and the browser tells
                    ;; its listeners.
                    (swap! *anchor update :top - dy)
                    (doseq [f (get @(.-listeners boundary) "scroll")] (f boundary)))
        position #(vec (take 2 (:position (second (shui-popup/get-popup id)))))]
    (shui-popup/show! [323 344 560 24] (fn [] [:div "Picker"])
                      {:id id :make-room? true :target anchor})
    (with-globals
      {"window" window
       "requestAnimationFrame" (fn [f] (swap! *frames conj f) (count @*frames))
       "cancelAnimationFrame" (fn [_])
       "ResizeObserver" (fn [callback]
                          (let [observed (atom [])]
                            (reset! *observer {:callback callback :observed observed})
                            #js {:observe #(swap! observed conj %)
                                 :disconnect #(swap! *observer assoc :disconnected? true)}))
       "MutationObserver" (fn [_] #js {:observe (fn [_ _]) :disconnect (fn [])})
       "document" #js {:querySelector (fn [_] content)
                       :querySelectorAll (fn [_] #js [])}
       "CSS" #js {:escape identity}}
      (fn []
        (let [cleanup (watch-room! id)]
          (testing "it watches the content's children, the body and the window"
            (is (= [child boundary] @(:observed @*observer)))
            (is (fn? (get @*window-listeners "resize"))))
          (testing "the body's first size report is no resize: it opens smoothly"
            (report! child boundary)
            (run-frame!)
            (is (= 141 (.-scrollTop boundary)))
            (is (= ["smooth"] @(.-behaviors boundary)))
            (is (empty? @*viewport-events))
            (scrolled! 141)
            (is (= [323 203] (position))))
          (testing "the body shrinks with the window: it plans again, once a frame"
            (set! (.-clientHeight boundary) 403)
            (aset window "innerHeight" 600)
            (report! boundary)
            ((get @*window-listeners "resize") #js {})
            (is (= 1 (count @*frames)))
            (run-frame!)
            (is (= 190 (.-scrollTop boundary)))
            (is (= "instant" (last @(.-behaviors boundary))))
            (is (= [323 154] (position)) "it follows the scroll at once")
            (is (= ["scroll"] @*viewport-events) "popups measure their room again")
            (scrolled! 49)
            (is (= [323 154] (position))))
          (testing "the anchor moves without a scroll (the dialog re-centres): the popup goes with it"
            (swap! *anchor assoc :left 195)
            ((get @*window-listeners "resize") #js {})
            (run-frame!)
            (is (= [195 154] (position)))
            (is (= 190 (.-scrollTop boundary))))
          (testing "the content growing still makes room smoothly"
            ;; 442 needed below 178, 422 there in the window
            (aset content "scrollHeight" 418)
            (report! child)
            (run-frame!)
            (is (= 210 (.-scrollTop boundary)))
            (is (= "smooth" (last @(.-behaviors boundary)))))
          (testing "cleanup stops watching"
            (cleanup)
            (is (nil? (get @*window-listeners "resize")))
            (is (:disconnected? @*observer))
            (is (empty? (get @(.-listeners boundary) "scroll")))))))
    (shui-popup/hide! id)))

(deftest refresh-popup-positions-test
  (let [refresh! #'shui-popup/refresh-popup-positions!
        *events (atom [])
        *frames (atom [])
        *observer (atom nil)
        wrapper #js {:getAttribute (fn [_] "transform: translate(8px, 300px);")}
        moved! (fn [old-style]
                 (let [{:keys [callback observer]} @*observer]
                   (callback #js [#js {:target wrapper :oldValue old-style}] observer)))]
    (with-globals
      {"window" #js {:visualViewport #js {:dispatchEvent
                                          (fn [^js e] (swap! *events conj (.-type e)))}}
       "document" #js {:querySelectorAll (fn [_] #js [wrapper])}
       "requestAnimationFrame" (fn [f] (swap! *frames conj f))
       "MutationObserver" (fn [callback]
                            (let [observer #js {:observed #js [] :disconnected false}]
                              (aset observer "observe" (fn [el _] (.push (.-observed observer) el)))
                              (aset observer "disconnect" (fn [] (aset observer "disconnected" true)))
                              (reset! *observer {:callback callback :observer observer})
                              observer))}
      (fn []
        (refresh!)
        (let [^js observer (:observer @*observer)]
          (testing "the open popups measure again, watched as they move"
            (is (= ["scroll"] @*events))
            (is (= [wrapper] (vec (.-observed observer)))))
          (testing "a popup moving has them measure again: one anchored in it follows"
            (moved! "transform: translate(8px, 326px);")
            (is (= ["scroll" "scroll"] @*events)))
          (testing "a style set to what it was is no move"
            (moved! "transform: translate(8px, 300px);")
            (is (= 2 (count @*events))))
          (testing "as deep as `popup-nesting` popups within each other, then it stops"
            (moved! "transform: translate(8px, 310px);")
            (is (= 3 (count @*events)))
            (is (false? (.-disconnected observer)))
            (moved! "transform: translate(8px, 320px);")
            (is (= 3 (count @*events)))
            (is (true? (.-disconnected observer)))))
        (testing "or once the frame is painted"
          (aset (:observer @*observer) "disconnected" false)
          (doseq [f @*frames] (f 16))
          (is (true? (.-disconnected ^js (:observer @*observer)))))))))

(def ^:private in-popper (fake-el {"[data-radix-popper-content-wrapper]" #js {}}))

(deftest escape-handled-test
  (let [e #js {:defaultPrevented false}]
    (is (false? (shui-popup/escape-handled? e)))
    (testing "an Escape a popup handled is handled"
      (.add @#'shui-popup/*escape-events e)
      (is (true? (shui-popup/escape-handled? e)))))
  (testing "an Escape a popup prevented inside its own content is handled"
    (is (true? (shui-popup/escape-handled? #js {:defaultPrevented true :target in-popper}))))
  (testing "a dialog preventing its own Escape doesn't count as a popup's"
    (is (false? (shui-popup/escape-handled? #js {:defaultPrevented true :target (fake-el {})})))
    (is (false? (shui-popup/escape-handled? #js {:defaultPrevented true :target #js {}}))))
  (testing "an Escape nobody prevented inside a popup is not handled yet"
    (is (false? (shui-popup/escape-handled? #js {:defaultPrevented false :target in-popper})))))

(deftest escape-pending-test
  (testing "nothing open: a capture-phase Escape handler may act"
    (is (false? (shui-popup/escape-pending? #js {:target (fake-el {})}))))
  (testing "pressed inside a popup's content (e.g. a select menu)"
    (is (true? (shui-popup/escape-pending? #js {:target in-popper}))))
  (testing "an open popup takes the Escape first (e.g. `[[` with focus in the editor)"
    (shui-popup/show! [10 10] (fn [] [:div "Pages"]) {:id :escape-pending-popup})
    (is (true? (shui-popup/escape-pending? #js {:target (fake-el {})})))
    (shui-popup/hide! :escape-pending-popup)
    (is (false? (shui-popup/escape-pending? #js {:target (fake-el {})})))))

(deftest dialog-escape-for-test
  (let [esc (fn [] #js {:key "Escape" :defaultPrevented false})]
    (shui-dialog/open! {:id :escape-page-dialog :content "Tag page"})
    (testing "Esc closes the dialog while it is the topmost modal"
      (is (true? (shui-dialog/escape-for? (esc) :escape-page-dialog))))
    (testing "Esc a popup handled closes only the popup"
      (let [e (esc)]
        (.add @#'shui-popup/*escape-events e)
        (is (false? (shui-dialog/escape-for? e :escape-page-dialog)))))
    (testing "Esc another layer marked (a property's value editor) leaves it too"
      (let [e (esc)]
        (shui-popup/mark-escape-handled! e)
        (is (false? (shui-dialog/escape-for? e :escape-page-dialog)))))
    (testing "marked through React's wrapper, seen on the DOM event"
      (let [e (esc)]
        (shui-popup/mark-escape-handled! #js {:nativeEvent e})
        (is (true? (shui-popup/escape-handled? e)))
        (is (true? (shui-popup/escape-handled? #js {:nativeEvent e})))
        (is (false? (shui-dialog/escape-for? e :escape-page-dialog)))))
    (testing "other keys don't close it"
      (is (false? (shui-dialog/escape-for? #js {:key "Enter"} :escape-page-dialog))))
    (testing "Esc for a dialog opened on top (a confirm) leaves the one below"
      (shui-dialog/open! {:id :escape-confirm :content "Sure?"})
      (is (false? (shui-dialog/escape-for? (esc) :escape-page-dialog)))
      (is (true? (shui-dialog/escape-for? (esc) :escape-confirm)))
      (shui-dialog/detach-modal! :escape-confirm))
    (shui-dialog/detach-modal! :escape-page-dialog)))

(defn- fake-node
  "A stand-in for a DOM node that records attributes and answers
  `querySelectorAll` from `children-by-selector`."
  [children-by-selector & {:keys [attrs]}]
  (let [*attrs (atom (or attrs {}))
        *classes (atom #{"dialog-phase-enter"})
        node #js {:scrollTop 0 :scrollLeft 0}]
    (set! (.-attrs node) *attrs)
    (set! (.-classes node) *classes)
    (set! (.-setAttribute node) (fn [k v] (swap! *attrs assoc k v)))
    (set! (.-removeAttribute node) (fn [k] (swap! *attrs dissoc k)))
    (set! (.-classList node) #js {:remove (fn [c] (swap! *classes disj c))})
    (set! (.-querySelectorAll node)
          (fn [selector]
            (let [arr (into-array (get children-by-selector selector []))]
              (set! (.-item arr) (fn [i] (aget arr i)))
              arr)))
    node))

(deftest dialog-crossfade-snapshot-test
  (let [id :crossfade-test
        with-id (fake-node {} :attrs {"id" "block-1"})
        iframe (fake-node {} :attrs {"srcdoc" "<p>x</p>"})
        video (fake-node {} :attrs {"autoplay" ""})
        copy-children [(fake-node {}) (fake-node {})]
        copy (fake-node {"[id]" [with-id] "iframe" [iframe] "video, audio" [video]
                         "*" copy-children}
                        :attrs {"data-modal-content" (str id)})
        live-children [#js {:scrollTop 0 :scrollLeft 0} #js {:scrollTop 40 :scrollLeft 0}]
        live #js {:cloneNode (fn [_deep] copy)
                  :querySelectorAll (fn [_] (into-array live-children))}
        *selectors (atom [])]
    (shui-dialog/open! {:id id :content "Search"})
    (with-globals {"document" #js {:querySelector (fn [selector]
                                                    (swap! *selectors conj selector)
                                                    live)}}
      #(shui-dialog/transition-to! id "Tag page"))
    (let [[_ config] (shui-dialog/get-modal id)
          {:keys [node scrolled]} (:prev-snapshot config)]
      (testing "the exit layer gets a still, inert copy of the old content"
        (is (= [(str "[data-modal-content=\"" id "\"]")] @*selectors))
        (is (identical? copy node))
        (is (= {"inert" ""} @(.-attrs copy)))
        (is (not (contains? @(.-classes copy) "dialog-phase-enter")))
        (is (= {} @(.-attrs with-id)) "ids are left to the live content")
        (is (= {"src" "about:blank"} @(.-attrs iframe)))
        (is (= {"preload" "none"} @(.-attrs video)))
        (is (= [[1 40 0]] scrolled) "scroll offsets are recorded"))
      (testing "the new content starts a fresh crossfade"
        (is (= "Tag page" (:content config)))
        (is (true? (:transitioning? config)))
        (is (= 1 (:transition-n config))))
      (testing "the copy is attached once, at the old scroll offsets"
        (let [*appended (atom [])
              layer #js {:contains (fn [n] (boolean (some #(identical? n %) @*appended)))
                         :appendChild (fn [n] (swap! *appended conj n))}]
          (#'shui-dialog/attach-snapshot! (:prev-snapshot config) layer)
          (#'shui-dialog/attach-snapshot! (:prev-snapshot config) layer)
          (is (= 1 (count @*appended)))
          (is (= 40 (.-scrollTop (second copy-children)))))))
    (testing "cleanup drops the snapshot and keeps the new content"
      (shui-dialog/clear-transition! id)
      (let [[_ config] (shui-dialog/get-modal id)]
        (is (nil? (:prev-snapshot config)))
        (is (nil? (:transitioning? config)))
        (is (= "Tag page" (:content config)))
        (is (= 1 (:transition-n config)) "the layers keep their keys")))
    (shui-dialog/detach-modal! id)
    (is (nil? (shui-dialog/get-modal id)))))

(deftest select-content-boundary-test
  (let [content-boundary #'shui-select/content-boundary
        with-boundary #'shui-select/with-boundary
        dialog-body #js {}
        trigger (fake-el {"[data-popup-boundary]" dialog-body})
        *selectors (atom [])]
    (testing "the list finds its trigger through aria-controls and takes its boundary"
      (is (identical? dialog-body
                      (with-globals {"document" #js {:querySelector (fn [s] (swap! *selectors conj s) trigger)}
                                     "CSS" #js {:escape (fn [s] (str "esc:" s))}}
                        #(content-boundary #js {:id "radix-:r1:"}))))
      (is (= ["[aria-controls=\"esc:radix-:r1:\"]"] @*selectors)))
    (testing "no trigger in a marked container: no boundary"
      (is (nil? (with-globals {"document" #js {:querySelector (fn [_] (fake-el {}))}
                               "CSS" #js {:escape identity}}
                  #(content-boundary #js {:id "radix-:r2:"})))))
    (testing "the boundary becomes the collision boundary, with padding"
      (is (= {:position "popper" :collision-boundary dialog-body :collision-padding 8}
             (with-boundary {:position "popper"} dialog-body)))
      (is (= {:position "popper"} (with-boundary {:position "popper"} nil))))
    (testing "a caller's own collision boundary wins"
      (is (= {:collision-boundary :own} (with-boundary {:collision-boundary :own} dialog-body))))))

(deftest overlay-scrollbar-thumb-geometry-test
  (let [thumb-geometry #'scrollbar/thumb-geometry
        scroller (fn [scroll-top]
                   #js {:clientHeight 204 :scrollHeight 816 :scrollTop scroll-top})]
    (testing "thumb length follows the visible share of the content, inset 2px at each end"
      (let [{:keys [track size offset]} (thumb-geometry (scroller 0) :y)]
        (is (= 200 track))
        (is (= 50 size))
        (is (= 0 offset))))
    (testing "thumb reaches the end of the track at the end of the content"
      (is (= 150 (:offset (thumb-geometry (scroller 612) :y)))))
    (testing "thumb never gets shorter than the minimum"
      (is (= 24 (:size (thumb-geometry #js {:clientHeight 204 :scrollHeight 100000 :scrollTop 0} :y)))))
    (testing "horizontal axis reads the width and scrollLeft"
      (is (= {:track 96 :size 48 :offset 48}
             (thumb-geometry #js {:clientWidth 100 :scrollWidth 200 :scrollLeft 100} :x))))))
