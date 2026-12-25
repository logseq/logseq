(ns frontend.extensions.graph-pixi-logic-test
  (:require [cljs.test :refer [async deftest do-report is testing]]
            [frontend.extensions.graph.pixi.logic :as logic]))

(def ^:private all-pages-fast-path-fns
  [:build-fast-degree-map :all-pages-fast-layout-nodes :decorate-large-page-node])

(def ^:private slow-layout-path-fns
  [:build-degree-map :decorate-node :simulation-node])

(defn- layout-with-path-spies
  "Calls `layout!` with spies on the layout-nodes strategies and returns
  `{:layouted result :calls {spied-fn call-count}}`.

  The all-pages fast path builds `build-fast-degree-map`, then
  `all-pages-fast-layout-nodes` places each node once with
  `decorate-large-page-node`. Every other strategy builds `build-degree-map`
  and places nodes with `decorate-node`, and the d3-force one also makes a
  `simulation-node` per node. The slow-path spies throw on their first call,
  so a regression fails at once instead of running a slow layout on
  thousands of nodes."
  [layout!]
  (let [calls (atom {})
        count! (fn [k] (swap! calls update k (fnil inc 0)))
        spy (fn [k f]
              (fn [& args]
                (count! k)
                (apply f args)))
        trap (fn [k]
               (fn [& _]
                 (count! k)
                 (throw (ex-info (str "Slow layout path ran: " (name k))
                                 {::slow-layout-path k}))))
        build-fast-degree-map @#'logic/build-fast-degree-map
        all-pages-fast-layout-nodes @#'logic/all-pages-fast-layout-nodes
        decorate-large-page-node @#'logic/decorate-large-page-node
        layouted (with-redefs [logic/build-fast-degree-map
                               (spy :build-fast-degree-map build-fast-degree-map)
                               logic/all-pages-fast-layout-nodes
                               (spy :all-pages-fast-layout-nodes all-pages-fast-layout-nodes)
                               logic/decorate-large-page-node
                               (spy :decorate-large-page-node decorate-large-page-node)
                               logic/build-degree-map (trap :build-degree-map)
                               logic/decorate-node (trap :decorate-node)
                               logic/simulation-node (trap :simulation-node)]
                   (try
                     (layout!)
                     (catch :default e
                       (when-not (::slow-layout-path (ex-data e))
                         (throw e)))))]
    {:layouted layouted
     :calls @calls}))

(defn- assert-all-pages-fast-path
  [node-count calls]
  (is (= {} (select-keys calls slow-layout-path-fns))
      "layout-nodes must not take a slow layout path")
  (is (= {:build-fast-degree-map 1
          :all-pages-fast-layout-nodes 1
          :decorate-large-page-node node-count}
         (select-keys calls all-pages-fast-path-fns))
      "layout-nodes must take the all-pages fast path once, one decoration per node"))

(def ^:private fast-layout-path-fns
  (conj all-pages-fast-path-fns :fast-layout-nodes))

(defn- stop-simulation-timers!
  "Stops the d3 timer of each simulation `layout-with-force-spies` captured,
  without recording a `.stop` call, so no simulation keeps ticking into later
  tests."
  [simulations]
  (doseq [{:keys [stop-timer!]} simulations]
    (stop-timer!)))

(defn- layout-with-force-spies
  "Calls `layout!` with spies on the d3-force path of layout-nodes and returns
  `{:layouted result :calls {spied-fn call-count} :simulations [simulation-info]}`.

  Each simulation `force-simulation` creates records its node count, and its
  `.tick` is wrapped to count every step it runs (d3's `(.tick sim n)` runs n
  steps). d3 also starts a timer that ticks the simulation by itself until
  `.stop`, bypassing `.tick`, so `.stop`/`.restart` are wrapped to track
  `:running?`, and `:timer-ticks` is an atom counting the timer's \"tick\"
  events, which `.tick` never fires. The all-pages fast path fns and the
  `:fast` mode `fast-layout-nodes` throw on their first call, so a regression
  fails at once. If `layout!` throws, every captured simulation's timer is
  stopped before the error propagates."
  [layout!]
  (let [calls (atom {})
        simulations (atom [])
        count! (fn [k] (swap! calls update k (fnil inc 0)))
        trap (fn [k]
               (fn [& _]
                 (count! k)
                 (throw (ex-info (str "Fast layout path ran: " (name k))
                                 {::fast-layout-path k}))))
        force-simulation @#'logic/force-simulation
        simulation-node @#'logic/simulation-node
        spy-force-simulation
        (fn [simulation-nodes]
          (count! :force-simulation)
          (let [^js simulation (force-simulation simulation-nodes)
                tick (.-tick simulation)
                stop (.-stop simulation)
                restart (.-restart simulation)
                timer-ticks (atom 0)
                idx (count @simulations)]
            (swap! simulations conj {:simulation simulation
                                     :nodes (alength simulation-nodes)
                                     :ticks 0
                                     :running? true
                                     :restarts 0
                                     :timer-ticks timer-ticks
                                     :stop-timer! #(.call stop simulation)})
            (set! (.-tick simulation)
                  (fn [iterations]
                    (swap! simulations update-in [idx :ticks]
                           + (if (undefined? iterations) 1 iterations))
                    (.call tick simulation iterations)))
            (set! (.-stop simulation)
                  (fn []
                    (swap! simulations assoc-in [idx :running?] false)
                    (.call stop simulation)))
            (set! (.-restart simulation)
                  (fn []
                    (swap! simulations update idx
                           #(-> % (assoc :running? true) (update :restarts inc)))
                    (.call restart simulation)))
            (.on simulation "tick.layout-test" #(swap! timer-ticks inc))
            simulation))
        layouted (with-redefs [logic/force-simulation spy-force-simulation
                               logic/simulation-node
                               (fn [& args]
                                 (count! :simulation-node)
                                 (apply simulation-node args))
                               logic/build-fast-degree-map (trap :build-fast-degree-map)
                               logic/all-pages-fast-layout-nodes (trap :all-pages-fast-layout-nodes)
                               logic/decorate-large-page-node (trap :decorate-large-page-node)
                               logic/fast-layout-nodes (trap :fast-layout-nodes)]
                   (try
                     (layout!)
                     (catch :default e
                       (stop-simulation-timers! @simulations)
                       (when-not (::fast-layout-path (ex-data e))
                         (throw e)))))]
    {:layouted layouted
     :calls @calls
     :simulations @simulations}))

(deftest visibility-state-keeps-details-visible-and-uses-label-hysteresis
  (let [thresholds {:show-detail-scale 1.0
                    :hide-detail-scale 0.8
                    :show-label-scale 1.3
                    :hide-label-scale 1.1}
        initial {:detail-expanded? false
                 :label-visible? false}
        expanded (logic/next-visibility-state initial 1.05 thresholds)
        sticky (logic/next-visibility-state expanded 0.92 thresholds)
        collapsed (logic/next-visibility-state sticky 0.75 thresholds)
        labels-on (logic/next-visibility-state expanded 1.35 thresholds)
        labels-sticky (logic/next-visibility-state labels-on 1.2 thresholds)
        labels-off (logic/next-visibility-state labels-sticky 1.05 thresholds)]
    (testing "Detail layer stays visible while zooming"
      (is (= {:detail-expanded? true :label-visible? false}
             expanded)))
    (testing "Detail layer does not collapse below the old hide threshold"
      (is (= {:detail-expanded? true :label-visible? false}
             sticky)))
    (testing "Detail layer remains visible at small scale"
      (is (= {:detail-expanded? true :label-visible? false}
             collapsed)))
    (testing "Labels also use hysteresis to avoid flicker"
      (is (= {:detail-expanded? true :label-visible? true}
             labels-on))
      (is (= {:detail-expanded? true :label-visible? true}
             labels-sticky))
      (is (= {:detail-expanded? true :label-visible? false}
             labels-off)))))

(deftest select-label-node-ids-culls-overlap-and-prioritizes-tags
  (let [nodes [{:id "tag-a" :kind "tag" :degree 10 :x 100 :y 120 :label "Tag A"}
               {:id "obj-a" :kind "object" :degree 20 :x 108 :y 122 :label "Object A"}
               {:id "obj-b" :kind "object" :degree 5 :x 310 :y 210 :label "Object B"}
               {:id "obj-c" :kind "object" :degree 5 :x 900 :y 900 :label "Offscreen"}
               {:id "no-label" :kind "tag" :degree 99 :x 120 :y 120 :label nil}]
        ids (logic/select-label-node-ids nodes
                                         {:viewport {:min-x 0 :min-y 0 :max-x 500 :max-y 400}
                                          :transform {:scale 1.4 :x 0 :y 0}
                                          :screen-cell-width 140
                                          :screen-cell-height 26
                                          :max-labels 20})]
    (testing "Tag keeps the overlapping label slot over non-tag nodes"
      (is (= "tag-a" (first ids)))
      (is (not (some #{"obj-a"} ids))))
    (testing "Visible non-overlapping nodes still get labels"
      (is (some #{"obj-b"} ids)))
    (testing "Offscreen and empty labels are ignored"
      (is (not (some #{"obj-c"} ids)))
      (is (not (some #{"no-label"} ids))))))

(deftest select-label-node-ids-respects-max-label-cap
  (let [nodes (mapv (fn [idx]
                      {:id (str "node-" idx)
                       :kind (if (zero? (mod idx 7)) "tag" "object")
                       :degree (- 500 idx)
                       :x (+ 10 (* idx 30))
                       :y (+ 10 (* (mod idx 8) 40))
                       :label (str "Node " idx)})
                    (range 400))
        ids (logic/select-label-node-ids nodes
                                         {:viewport {:min-x 0 :min-y 0 :max-x 2000 :max-y 1200}
                                          :transform {:scale 1.2 :x 0 :y 0}
                                          :screen-cell-width 120
                                          :screen-cell-height 24
                                          :max-labels 60})]
    (is (= 60 (count ids)))))

(deftest select-scoped-label-node-ids-uses-smart-culling-for-related-nodes
  (let [nodes [{:id "selected" :kind "object" :degree 1 :x 100 :y 100 :label "Selected"}
               {:id "nearby" :kind "object" :degree 20 :x 106 :y 102 :label "Nearby"}
               {:id "far" :kind "object" :degree 2 :x 340 :y 180 :label "Far"}]
        ids (logic/select-scoped-label-node-ids
             nodes
             {:viewport {:min-x 0 :min-y 0 :max-x 500 :max-y 400}
              :transform {:scale 1.4 :x 0 :y 0}
              :screen-cell-width 140
              :screen-cell-height 26
              :max-labels 20
              :pinned-node-ids #{"selected"}})]
    (is (= "selected" (first ids)))
    (is (some #{"far"} ids))
    (is (not (some #{"nearby"} ids)))))

(deftest edge-label-angle-stays-aligned-and-readable
  (is (= 0 (logic/readable-edge-label-angle 0 0 100 0)))
  (is (= 0 (logic/readable-edge-label-angle 100 0 0 0)))
  (is (= (/ js/Math.PI 2) (logic/readable-edge-label-angle 0 0 0 100)))
  (is (= (/ js/Math.PI -2) (logic/readable-edge-label-angle 0 100 0 0))))

(deftest edge-render-runs-separate-bidirectional-links
  (let [runs (logic/edge-render-runs [{:source "a" :target "b"}
                                      {:source "b" :target "a"}
                                      {:source "a" :target "c"}]
                                     true)]
    (is (= [true true true] (mapv :show-arrow? runs)))
    (is (not= 0 (:parallel-offset (first runs))))
    (is (= (:parallel-offset (first runs))
           (:parallel-offset (second runs))))
    (is (= 0 (:parallel-offset (nth runs 2)))))
  (is (= [false]
         (mapv :show-arrow? (logic/edge-render-runs [{:source "a" :target "b"}] false)))))

(deftest edge-render-runs-deduplicate-same-direction-links
  (let [runs (logic/edge-render-runs [{:source "tienson" :target "publish" :label "Project"}
                                      {:source "tienson" :target "publish" :label "Project"}
                                      {:source "publish" :target "tienson" :label "Lead"}]
                                     true)]
    (is (= 2 (count runs)))
    (is (= #{["tienson" "publish"] ["publish" "tienson"]}
           (set (map (juxt :source :target) runs))))
    (is (= [true true] (mapv :show-arrow? runs)))
    (is (= 1 (count (filter #(= ["tienson" "publish"]
                                ((juxt :source :target) %))
                             runs))))))

(deftest icon-display-text-renders-emoji-icons
  (is (= "⭐" (logic/icon-display-text {:type :emoji :id "star"})))
  (is (= "🚀" (logic/icon-display-text {:type "emoji" :id "rocket"})))
  (is (= "★" (logic/icon-display-text "★")))
  (is (nil? (logic/icon-display-text {:type :tabler-icon :id "star"}))))

(deftest connected-drag-weights-attenuates-by-depth
  (let [neighbor-map {"a" ["b" "c"]
                      "b" ["a" "d"]
                      "c" ["a"]
                      "d" ["b" "e"]
                      "e" ["d"]}
        weights (logic/connected-drag-weights neighbor-map "a"
                                              {:max-depth 2
                                               :decay 0.5
                                               :min-weight 0.2})]
    (is (= 1.0 (get weights "a")))
    (is (= 0.5 (get weights "b")))
    (is (= 0.5 (get weights "c")))
    (is (= 0.25 (get weights "d")))
    (is (nil? (get weights "e")))))

(deftest merge-node-positions-updates-drag-preview-layout
  (let [layout-by-id {"a" {:id "a" :x 0 :y 0}
                      "b" {:id "b" :x 10 :y 10}}
        result (logic/merge-node-positions
                layout-by-id
                {"a" {:x 25 :y 30}
                 "missing" {:x 5 :y 6}})]
    (is (= {:id "a" :x 25 :y 30} (get result "a")))
    (is (= {:id "b" :x 10 :y 10} (get result "b")))
    (is (not (contains? result "missing")))))

(deftest current-layout-prefers-drag-preview-for-label-positioning
  (let [committed {"a" {:id "a" :x 0 :y 0}}
        preview {"a" {:id "a" :x 50 :y 60}}]
    (is (= preview (logic/current-layout-by-id committed preview)))
    (is (= committed (logic/current-layout-by-id committed nil)))))

(deftest highlighted-node-selection-supports-add-remove-and-one-hop-state
  (let [neighbor-map {"a" ["b" "c"]
                      "b" ["a" "d"]
                      "c" ["a"]
                      "d" ["b"]}
        selected (-> #{}
                     (logic/update-highlighted-node-ids "a" false)
                     (logic/update-highlighted-node-ids "d" false)
                     (logic/update-highlighted-node-ids "a" true))
        state (logic/highlight-state selected neighbor-map)]
    (is (= #{"d"} selected))
    (is (= #{"d"} (:selected-ids state)))
    (is (= #{"b"} (:connected-ids state)))
    (is (= :selected (logic/node-emphasis state "d")))
    (is (= :connected (logic/node-emphasis state "b")))
    (is (= :dimmed (logic/node-emphasis state "a")))
    (is (= :normal (logic/node-emphasis (logic/highlight-state #{} neighbor-map) "a")))))

(deftest highlighted-node-selection-respects-depth
  (let [neighbor-map {"a" ["b" "c"]
                      "b" ["a" "d"]
                      "c" ["a"]
                      "d" ["b" "e"]
                      "e" ["d"]}
        one-hop (logic/highlight-state #{"a"} neighbor-map 1)
        two-hop (logic/highlight-state #{"a"} neighbor-map 2)]
    (is (= #{"a" "b" "c"} (:active-ids one-hop)))
    (is (= #{"a" "b" "c" "d"} (:active-ids two-hop)))
    (is (= :dimmed (logic/node-emphasis one-hop "d")))
    (is (= :connected (logic/node-emphasis two-hop "d")))))

(deftest tag-focus-display-limits-context-to-related-tags
  (let [visible-tag-ids #{"tag-a" "tag-b" "tag-c"}
        focused-object-ids #{"a-1" "a-2"}
        crossed-tag-ids #{"tag-b"}
        background-object-ids #{"a-1" "a-2" "b-1" "b-2"}
        focused-ids (logic/tag-focus-active-node-ids visible-tag-ids
                                                     :objects
                                                     "tag-a"
                                                     focused-object-ids
                                                     crossed-tag-ids)
        display-ids (logic/tag-focus-display-node-ids visible-tag-ids
                                                      :objects
                                                      "tag-a"
                                                      focused-object-ids
                                                      crossed-tag-ids
                                                      background-object-ids)]
    (is (= #{"tag-a" "tag-b" "a-1" "a-2"}
           focused-ids))
    (is (= #{"tag-a" "tag-b" "a-1" "a-2"}
           display-ids))
    (is (= :preview
           (logic/node-emphasis {:tag-focus-mode? true
                                 :tag-focus-ids focused-ids}
                                "a-1")))
    (is (= :background
           (logic/node-emphasis {:tag-focus-mode? true
                                 :tag-focus-ids focused-ids}
                                "tag-c")))))

(deftest tag-focus-context-hides-unrelated-tag-objects
  (let [visible-tag-ids #{"tag-a" "tag-b" "tag-c"}
        focused-object-ids #{"a-1" "a-2"}
        crossed-tag-ids #{"tag-b"}
        background-node-ids #{"tag-a" "tag-b" "tag-c" "a-1" "a-2" "b-1" "b-2" "c-1"}]
    (is (= #{"tag-a" "tag-b" "a-1" "a-2"}
           (logic/tag-focus-context-node-ids visible-tag-ids
                                             :objects
                                             "tag-a"
                                             focused-object-ids
                                             crossed-tag-ids
                                             background-node-ids)))
    (is (= background-node-ids
           (logic/tag-focus-context-node-ids visible-tag-ids
                                             :name
                                             nil
                                             #{}
                                             #{}
                                             background-node-ids)))))

(deftest selected-tag-scope-hides-unrelated-nodes
  (let [neighbor-map {"tag-a" ["a-1" "a-2"]
                      "a-1" ["tag-a" "tag-b" "other-page"]
                      "a-2" ["tag-a"]
                      "tag-b" ["a-1" "b-1"]
                      "tag-c" ["c-1"]
                      "b-1" ["tag-b"]
                      "c-1" ["tag-c"]
                      "other-page" ["a-1"]}
        tag-id? #{"tag-a" "tag-b" "tag-c"}]
    (is (= #{"tag-a" "tag-b" "a-1" "a-2"}
           (logic/tag-related-node-ids #{"tag-a"} neighbor-map tag-id?)))
    (is (= #{"tag-a" "tag-b" "tag-c" "a-1" "a-2" "c-1"}
           (logic/tag-related-node-ids #{"tag-a" "tag-c"} neighbor-map tag-id?)))))

(deftest tag-focus-exits-below-object-zoom
  (is (true? (logic/tag-focus-active-level? :objects)))
  (is (false? (logic/tag-focus-active-level? :isolate)))
  (is (false? (logic/tag-focus-active-level? :name)))
  (is (false? (logic/tag-focus-active-level? nil))))

(deftest highlighted-links-hide-default-lines-and-filter-selected-neighborhood
  (let [links [{:source "a" :target "b"}
               {:source "a" :target "c"}
               {:source "b" :target "d"}
               {:source "d" :target "e"}]
        neighbor-map {"a" ["b" "c"]
                      "b" ["a" "d"]
                      "c" ["a"]
                      "d" ["b" "e"]
                      "e" ["d"]}
        state (logic/highlight-state #{"a"} neighbor-map 2)]
    (is (empty? (logic/highlight-visible-links links (logic/highlight-state #{} neighbor-map))))
    (is (= #{{:source "a" :target "b"}
             {:source "a" :target "c"}
             {:source "b" :target "d"}}
           (set (logic/highlight-visible-links links state))))))

(deftest node-click-action-distinguishes-highlight-unhighlight-and-open
  (is (= {:action :highlight
          :next-click {:node-id "a" :time 1000}}
         (logic/node-click-action nil "a" {:selected? false} 1000)))
  (is (= {:action :open
          :next-click nil}
         (logic/node-click-action {:node-id "a" :time 1000} "a" {:selected? true} 1210)))
  (is (= {:action :highlight
          :next-click {:node-id "b" :time 1210}}
         (logic/node-click-action {:node-id "a" :time 1000} "b" {:selected? false} 1210)))
  (is (= {:action :unhighlight
          :next-click {:node-id "a" :time 1400}}
         (logic/node-click-action {:node-id "a" :time 1000} "a" {:selected? true} 1400)))
  (is (= {:action :open
          :next-click nil}
         (logic/node-click-action {:node-id "a" :time 1000} "a" {:open? true} 1210))))

(deftest label-render-state-does-not-expand-labels-while-fading-out
  (testing "Zoomed-in labels are shown without hover"
    (is (= {:target-alpha 1.0
            :update? true
            :hovered-only? false}
           (logic/label-render-state nil {:label-visible? true} 0.0))))
  (testing "Nearby hover shows only the focused label while zoom labels are hidden"
    (is (= {:target-alpha 1.0
            :update? true
            :hovered-only? true}
           (logic/label-render-state "node-a" {:label-visible? false} 0.0))))
  (testing "Fading alpha without hover does not recalculate normal label candidates"
    (is (= {:target-alpha 0.0
            :update? false
            :hovered-only? true}
           (logic/label-render-state nil {:label-visible? false} 0.35)))))

(deftest label-render-state-filters-labels-in-select-mode
  (is (= {:target-alpha 1.0
          :update? true
          :hovered-only? false
          :selected-only? false
          :active-only? true}
         (logic/label-render-state nil #{"a"} #{"a" "b"} {:label-visible? false
                                                           :linked-label-visible? false} 0.0)))
  (is (= {:target-alpha 1.0
          :update? true
          :hovered-only? false
          :selected-only? false
          :active-only? true}
         (logic/label-render-state nil #{"a"} #{"a" "b"} {:label-visible? true
                                                           :linked-label-visible? false} 1.0)))
  (is (= {:target-alpha 1.0
          :update? true
          :hovered-only? false
          :selected-only? false
          :active-only? true}
         (logic/label-render-state nil #{"a"} #{"a" "b"} {:label-visible? true
                                                           :linked-label-visible? true} 1.0))))

(deftest label-focus-mode-limits-labels-to-the-focused-group-and-related-tags
  (let [focused-ids #{"tag-app" "object-1" "tag-related"}]
    (testing "Focused zoom keeps label filtering active even after labels are globally visible"
      (is (true? (logic/focus-labels-only? focused-ids {:label-visible? true})))
      (is (true? (logic/focus-labels-only? focused-ids {:label-visible? false}))))
    (testing "Focused group node labels and related tag labels are eligible"
      (is (true? (logic/focused-label-node? focused-ids {:id "tag-app" :kind "tag"})))
      (is (true? (logic/focused-label-node? focused-ids {:id "object-1" :kind "object"})))
      (is (true? (logic/focused-label-node? focused-ids {:id "tag-related" :kind "tag"})))
      (is (false? (logic/focused-label-node? focused-ids {:id "tag-other" :kind "tag"})))
      (is (false? (logic/focused-label-node? focused-ids {:id "object-a" :kind "object"})))))
  (is (false? (logic/focus-labels-only? #{} {:label-visible? true}))))

(deftest fit-transform-scales-graph-into-viewport
  (let [nodes [{:x -500 :y -250 :radius 10}
               {:x 500 :y 250 :radius 10}]
        transform (logic/fit-transform nodes 1000 500 {:padding 50})]
    (is (= 0.7692307692307693 (:scale transform)))
    (is (= 500 (:x transform)))
    (is (= 250 (:y transform)))))

(deftest zoom-scale-bounds-allow-farther-zoom-out
  (is (= 0.05 logic/min-zoom-scale))
  (is (= 0.05 (logic/clamp-zoom-scale 0.01)))
  (is (= 3.6 (logic/clamp-zoom-scale 10))))

(deftest layout-nodes-uses-link-forces
  (let [nodes [{:id "tag-a" :kind "tag" :label "Tag A"}
               {:id "obj-linked" :kind "object" :label "Linked object"}
               {:id "obj-island" :kind "object" :label "Island object"}]
        links [{:source "obj-linked" :target "tag-a"}]
        layouted (logic/layout-nodes nodes links :tags-and-objects false)
        by-id (into {} (map (juxt :id identity) layouted))
        node-distance (fn [a b]
                        (let [a* (get by-id a)
                              b* (get by-id b)
                              dx (- (:x a*) (:x b*))
                              dy (- (:y a*) (:y b*))]
                          (js/Math.sqrt (+ (* dx dx) (* dy dy)))))]
    (is (= 3 (count layouted)))
    (is (every? #(and (number? (:x %))
                      (number? (:y %))
                      (number? (:degree %))
                      (number? (:radius %))
                      (number? (:color-int %)))
                layouted))
    (is (< (node-distance "tag-a" "obj-linked")
           (node-distance "tag-a" "obj-island")))))

(deftest layout-nodes-tags-mode-assigns-clusters
  (let [nodes [{:id "tag-a" :kind "tag" :label "Tag A"}
               {:id "tag-b" :kind "tag" :label "Tag B"}
               {:id "obj-a" :kind "object" :label "Object A"}
               {:id "obj-b" :kind "object" :label "Object B"}]
        links [{:source "obj-a" :target "tag-a"}
               {:source "obj-b" :target "tag-b"}]
        layouted (logic/layout-nodes nodes links :tags-and-objects false)
        by-id (into {} (map (juxt :id identity) layouted))]
    (is (= "tag-a" (:cluster-id (get by-id "tag-a"))))
    (is (= "tag-a" (:cluster-id (get by-id "obj-a"))))
    (is (= "tag-b" (:cluster-id (get by-id "tag-b"))))
    (is (= "tag-b" (:cluster-id (get by-id "obj-b"))))))

(deftest layout-nodes-tags-mode-grid-layout-keeps-clusters-apart
  (let [tag-count 18
        object-count 12
        tags (mapv (fn [idx]
                     {:id (str "tag-" idx)
                      :kind "tag"
                      :label (str "Tag " idx)})
                   (range tag-count))
        objects (mapcat (fn [tag-idx]
                          (mapv (fn [object-idx]
                                  {:id (str "obj-" tag-idx "-" object-idx)
                                   :kind "object"
                                   :label (str "Object " tag-idx "-" object-idx)})
                                (range object-count)))
                        (range tag-count))
        links (mapcat (fn [tag-idx]
                        (mapv (fn [object-idx]
                                {:source (str "obj-" tag-idx "-" object-idx)
                                 :target (str "tag-" tag-idx)})
                              (range object-count)))
                      (range tag-count))
        layouted (logic/layout-nodes (vec (concat tags objects))
                                     (vec links)
                                     :tags-and-objects
                                     false
                                     {:grid-layout? true})
        backgrounds (logic/tag-cluster-backgrounds
                     layouted
                     :tags-and-objects
                     {:grid-layout? true})
        center-distance (fn [a b]
                          (let [dx (- (:x a) (:x b))
                                dy (- (:y a) (:y b))]
                            (js/Math.sqrt (+ (* dx dx) (* dy dy)))))
        width (- (apply max (map :x backgrounds))
                 (apply min (map :x backgrounds)))
        height (- (apply max (map :y backgrounds))
                  (apply min (map :y backgrounds)))]
    (is (= tag-count (count backgrounds)))
    (is (< width 2200))
    (is (< height 1800))
    (is (every? (fn [[a b]]
                  (> (center-distance a b)
                     (+ (:radius a) (:radius b) 24)))
                (for [a backgrounds
                      b backgrounds
                      :when (neg? (compare (:id a) (:id b)))]
                  [a b])))))

(deftest layout-nodes-tags-mode-can-use-relaxed-clusters
  (let [tag-count 6
        object-count 4
        tags (mapv (fn [idx]
                     {:id (str "tag-" idx)
                      :kind "tag"
                      :label (str "Tag " idx)})
                   (range tag-count))
        objects (mapcat (fn [tag-idx]
                          (mapv (fn [object-idx]
                                  {:id (str "obj-" tag-idx "-" object-idx)
                                   :kind "object"
                                   :label (str "Object " tag-idx "-" object-idx)})
                                (range object-count)))
                        (range tag-count))
        links (mapcat (fn [tag-idx]
                        (mapv (fn [object-idx]
                                {:source (str "obj-" tag-idx "-" object-idx)
                                 :target (str "tag-" tag-idx)})
                              (range object-count)))
                      (range tag-count))
        relaxed (logic/layout-nodes (vec (concat tags objects))
                                    (vec links)
                                    :tags-and-objects
                                    false
                                    {:grid-layout? false})
        by-id (into {} (map (juxt :id identity) relaxed))
        origin-distance (fn [node]
                          (js/Math.sqrt (+ (* (:x node) (:x node))
                                           (* (:y node) (:y node)))))]
    (is (some #(<= (origin-distance (get by-id (str "tag-" %))) 420)
              (range tag-count)))))

(deftest layout-nodes-tags-mode-grid-layout-duplicates-multi-tag-nodes
  (let [nodes [{:id "tag-a" :kind "tag" :label "Tag A"}
               {:id "tag-b" :kind "tag" :label "Tag B"}
               {:id "obj-a" :kind "object" :label "Object A"}]
        links [{:source "obj-a" :target "tag-a"}
               {:source "obj-a" :target "tag-b"}]
        layouted (logic/layout-nodes nodes links :tags-and-objects false {:grid-layout? true})
        object-copies (filter #(= "obj-a" (logic/node-source-id %)) layouted)
        display-links (logic/display-links links layouted)]
    (is (= 4 (count layouted)))
    (is (= #{"tag-a" "tag-b"} (set (map :cluster-id object-copies))))
    (is (= 2 (count (set (map :id object-copies)))))
    (is (= #{{:source (logic/visual-node-id "tag-a" "obj-a") :target "tag-a"}
             {:source (logic/visual-node-id "tag-b" "obj-a") :target "tag-b"}}
           (set (map #(select-keys % [:source :target]) display-links))))))

(deftest layout-nodes-tags-mode-non-grid-keeps-single-multi-tag-node
  (let [nodes [{:id "tag-a" :kind "tag" :label "Tag A"}
               {:id "tag-b" :kind "tag" :label "Tag B"}
               {:id "obj-a" :kind "object" :label "Object A"}]
        links [{:source "obj-a" :target "tag-a"}
               {:source "obj-a" :target "tag-b"}]
        layouted (logic/layout-nodes nodes links :tags-and-objects false {:grid-layout? false})
        object-nodes (filter #(= "obj-a" (logic/node-source-id %)) layouted)]
    (is (= 3 (count layouted)))
    (is (= 1 (count object-nodes)))
    (is (= "obj-a" (:id (first object-nodes))))))

(deftest layout-nodes-tags-mode-non-grid-keeps-old-seed-shape
  (let [tag-count 8
        object-count 120
        tags (mapv (fn [idx]
                     {:id (str "tag-" idx)
                      :kind "tag"
                      :label (str "Tag " idx)})
                   (range tag-count))
        objects (mapcat (fn [tag-idx]
                          (mapv (fn [object-idx]
                                  {:id (str "obj-" tag-idx "-" object-idx)
                                   :kind "object"
                                   :label (str "Object " tag-idx "-" object-idx)})
                                (range object-count)))
                        (range tag-count))
        links (mapcat (fn [tag-idx]
                        (mapv (fn [object-idx]
                                {:source (str "obj-" tag-idx "-" object-idx)
                                 :target (str "tag-" tag-idx)})
                              (range object-count)))
                      (range tag-count))
        layouted (logic/layout-nodes (vec (concat tags objects))
                                     (vec links)
                                     :tags-and-objects
                                     false
                                     {:grid-layout? false})
        tag-radius (fn [idx]
                     (let [{:keys [x y]} (some #(when (= (str "tag-" idx) (:id %)) %) layouted)]
                       (js/Math.round (js/Math.sqrt (+ (* x x) (* y y))))))]
    (is (= 968 (count layouted)))
    (is (every? #(<= 240 (tag-radius %) 760) (range tag-count)))))

(deftest tag-cluster-backgrounds-wrap-clustered-nodes
  (let [backgrounds (logic/tag-cluster-backgrounds
                     [{:id "tag-a" :kind "tag" :cluster-id "tag-a" :x 0 :y 0 :radius 10}
                      {:id "obj-a" :kind "object" :cluster-id "tag-a" :x 60 :y 0 :radius 8}
                      {:id "tag-b" :kind "tag" :cluster-id "tag-b" :x 300 :y 0 :radius 10}
                      {:id "obj-b" :kind "object" :cluster-id "tag-b" :x 360 :y 0 :radius 8}]
                     :tags-and-objects)]
    (is (= #{"tag-a" "tag-b"} (set (map :id backgrounds))))
    (is (every? #(>= (:radius %) 84) backgrounds))
    (is (= [] (logic/tag-cluster-backgrounds
               [{:id "tag-a" :kind "tag" :cluster-id "tag-a" :x 0 :y 0 :radius 10}]
               :all-pages)))))

(deftest tag-cluster-backgrounds-are-centered-on-tag-node
  (let [[background] (logic/tag-cluster-backgrounds
                      [{:id "tag-a" :kind "tag" :label "Tag A" :cluster-id "tag-a" :x 100 :y 80 :radius 10}
                       {:id "obj-a" :kind "object" :cluster-id "tag-a" :x 260 :y 80 :radius 8}
                       {:id "obj-b" :kind "object" :cluster-id "tag-a" :x 100 :y 220 :radius 8}]
                      :tags-and-objects
                      {:grid-layout? true})]
    (is (= 100 (:x background)))
    (is (= 80 (:y background)))
    (is (> (:radius background) 170))))

(deftest tag-cluster-backgrounds-use-bounds-center-for-non-grid
  (let [[background] (logic/tag-cluster-backgrounds
                      [{:id "tag-a" :kind "tag" :label "Tag A" :cluster-id "tag-a" :x 100 :y 80 :radius 10}
                       {:id "obj-a" :kind "object" :cluster-id "tag-a" :x 260 :y 80 :radius 8}
                       {:id "obj-b" :kind "object" :cluster-id "tag-a" :x 100 :y 220 :radius 8}]
                      :tags-and-objects
                      {:grid-layout? false})]
    (is (= 179 (:x background)))
    (is (= 149 (:y background)))))

(deftest layout-nodes-ignores-links-with-missing-nodes
  (let [nodes [{:id 168 :kind "page" :label "Existing page"}
               {:id 169 :kind "page" :label "Linked page"}]
        links [{:source 168 :target 169}
               {:source 168 :target 170}]
        layouted (logic/layout-nodes nodes links :all-pages false)
        by-id (into {} (map (juxt :id identity) layouted))]
    (is (= #{168 169} (set (map :id layouted))))
    (is (= 1 (:degree (get by-id 168))))
    (is (= 1 (:degree (get by-id 169))))))

(deftest layout-nodes-sizes-hubs-by-edge-count
  (let [nodes (mapv (fn [id]
                      {:id id
                       :kind "page"
                       :label (str "Page " id)})
                    ["hub" "leaf-1" "leaf-2" "leaf-3" "leaf-4" "leaf-5" "island"])
        links (mapv (fn [target]
                      {:source "hub"
                       :target target})
                    ["leaf-1" "leaf-2" "leaf-3" "leaf-4" "leaf-5"])
        layouted (logic/layout-nodes nodes links :all-pages false)
        by-id (into {} (map (juxt :id identity) layouted))]
    (is (= 5 (:degree (get by-id "hub"))))
    (is (<= (+ (:radius (get by-id "leaf-1")) 4.0)
            (:radius (get by-id "hub"))))
    (is (< (:radius (get by-id "island"))
           (:radius (get by-id "leaf-1"))))))

(deftest layout-nodes-tags-mode-keeps-non-tag-radii-uniform
  (let [nodes [{:id "tag-a" :kind "tag" :label "Tag A"}
               {:id "tag-b" :kind "tag" :label "Tag B"}
               {:id "obj-hub" :kind "object" :label "Object Hub"}
               {:id "obj-leaf" :kind "object" :label "Object Leaf"}
               {:id "page-leaf" :kind "page" :label "Page Leaf"}]
        links [{:source "obj-hub" :target "tag-a"}
               {:source "obj-hub" :target "tag-b"}
               {:source "obj-hub" :target "obj-leaf"}
               {:source "obj-leaf" :target "tag-a"}
               {:source "page-leaf" :target "tag-b"}]
        layouted (logic/layout-nodes nodes links :tags-and-objects false)
        by-id (into {} (map (juxt :id identity) layouted))]
    (is (= 3 (:degree (get by-id "obj-hub"))))
    (is (= 2 (:degree (get by-id "obj-leaf"))))
    (is (= 1 (:degree (get by-id "page-leaf"))))
    (is (= (:radius (get by-id "obj-hub"))
           (:radius (get by-id "obj-leaf"))
           (:radius (get by-id "page-leaf"))))
    (is (< (:radius (get by-id "obj-hub"))
           (:radius (get by-id "tag-a"))))))

(deftest layout-nodes-fast-all-pages-keeps-degree-based-sizing
  (let [nodes (mapv (fn [idx]
                      {:id idx
                       :kind "page"
                       :label (str "Page " idx)})
                    (range 3000))
        links (conj (mapv (fn [target]
                            {:source 0
                             :target target})
                          (range 1 101))
                    {:source 0 :target 999999})
        layouted (logic/layout-nodes nodes links :all-pages false)
        by-id (into {} (map (juxt :id identity) layouted))]
    (is (= 3000 (count layouted)))
    (is (= 100 (:degree (get by-id 0))))
    (is (= 1 (:degree (get by-id 1))))
    (is (= 0 (:degree (get by-id 101))))
    (is (< (:radius (get by-id 1))
           (:radius (get by-id 0))))))

;; Proves which layout path ran and its work count (one decoration per node).
;; Speed is not covered here: it belongs in a benchmark, not a wall-clock assert on shared CPUs.
(deftest layout-nodes-large-graph-uses-fast-path
  (let [nodes (mapv (fn [idx]
                      {:id idx
                       :kind "page"
                       :label (str "Page " idx)})
                    (range 50000))
        links (mapv (fn [idx]
                      {:source idx
                       :target (mod (inc idx) 50000)})
                    (range 50000))
        {:keys [calls layouted]} (layout-with-path-spies
                                  #(logic/layout-nodes nodes links :all-pages false))
        sample (take 100 layouted)]
    (assert-all-pages-fast-path 50000 calls)
    (is (= 50000 (count layouted)))
    (is (every? #(and (number? (:x %))
                      (number? (:y %))
                      (number? (:degree %))
                      (number? (:radius %))
                      (number? (:color-int %)))
                sample))))

;; Proves which layout path ran and its work count (one decoration per node).
;; Speed is not covered here: it belongs in a benchmark, not a wall-clock assert on shared CPUs.
(deftest layout-nodes-4k-all-pages-uses-fast-path
  (let [nodes (mapv (fn [idx]
                      {:id idx
                       :kind "page"
                       :label (str "Movie " idx)})
                    (range 4000))
        links (mapv (fn [idx]
                      {:source idx
                       :target (mod (inc idx) 4000)})
                    (range 4000))
        {:keys [calls layouted]} (layout-with-path-spies
                                  #(logic/layout-nodes nodes links :all-pages false))]
    (assert-all-pages-fast-path 4000 calls)
    (is (= 4000 (count layouted)))))

;; Proves which layout path ran and its work count (simulated nodes and ticks).
;; Speed is not covered here: it belongs in a benchmark, not a wall-clock assert on shared CPUs.
(deftest layout-nodes-medium-tags-and-objects-uses-bounded-d3-force
  (let [tag-count 12
        object-count 3875
        tags (mapv (fn [idx]
                     {:id (str "tag-" idx)
                      :kind "tag"
                      :label (str "Tag " idx)})
                   (range tag-count))
        objects (mapv (fn [idx]
                        {:id (str "obj-" idx)
                         :kind "object"
                         :label (str "Object " idx)})
                      (range object-count))
        nodes (into tags objects)
        links (mapv (fn [idx]
                      {:source (str "obj-" idx)
                       :target (str "tag-" (mod idx tag-count))})
                    (range object-count))
        tag-force-node-limit @#'logic/tag-force-node-limit
        tick-bound (logic/layout-tick-count (count nodes) :tags-and-objects)
        {:keys [calls simulations layouted]} (layout-with-force-spies
                                              #(logic/layout-nodes nodes links :tags-and-objects false))
        [{simulation :simulation simulated-nodes :nodes ticks :ticks
          running? :running? restarts :restarts timer-ticks :timer-ticks
          :or {simulated-nodes 0 ticks 0 running? false restarts 0 timer-ticks (atom 0)}}] simulations
        by-id (into {} (map (juxt :id identity) layouted))]
    (try
      (testing "takes the d3-force path"
        (is (= {} (select-keys calls fast-layout-path-fns))
            "layout-nodes must not take a fast layout path")
        (is (= 1 (count simulations))
            "layout-nodes must run exactly one d3-force simulation"))
      (testing "bounds the simulation's nodes and ticks"
        (is (pos? simulated-nodes) "the simulation must hold nodes")
        (is (<= simulated-nodes tag-force-node-limit)
            "the simulation must hold at most tag-force-node-limit nodes")
        (is (= simulated-nodes (:simulation-node calls))
            "layout-nodes must build one simulation-node per simulated node")
        (is (pos? ticks) "the simulation must tick")
        (is (<= ticks tick-bound)
            "the simulation must run at most layout-tick-count ticks for this graph")
        (is (< tick-bound (logic/layout-tick-count tag-force-node-limit :tags-and-objects))
            "this graph must get fewer ticks than a graph small enough to simulate whole"))
      (testing "stops the simulation's d3 timer before returning"
        (is (false? running?)
            "layout-nodes must stop the simulation before it returns: d3 starts its timer on creation")
        (is (zero? restarts) "layout-nodes must not restart the simulation"))
      (is (= (+ tag-count object-count) (count layouted)))
      (is (every? #(and (number? (:x %))
                        (number? (:y %))
                        (number? (:degree %))
                        (number? (:radius %))
                        (number? (:color-int %)))
                  (take 200 layouted)))
      (is (< (js/Math.abs (:x (get by-id "tag-0"))) 900))
      (is (< (js/Math.abs (:y (get by-id "tag-0"))) 900))
      (catch :default e
        (stop-simulation-timers! simulations)
        (throw e)))
    (let [alpha (when simulation (.alpha ^js simulation))]
      (async done
        ;; About 6 d3 timer frames: a simulation left running ticks here.
        (js/setTimeout
         (fn []
           (try
             (testing "runs no timer ticks after layout-nodes returns"
               (is (zero? @timer-ticks)
                   "the simulation's d3 timer must not tick after layout-nodes returns")
               (is (= alpha (when simulation (.alpha ^js simulation)))
                   "the simulation's alpha must not change after layout-nodes returns"))
             (catch :default e
               (do-report {:type :error
                           :message "the timer check threw"
                           :expected nil
                           :actual e}))
             (finally
               (stop-simulation-timers! simulations)
               (done))))
         100)))))

(deftest layout-nodes-non-grid-tags-keeps-force-layout-controls
  (let [tag-count 8
        object-count 960
        tags (mapv (fn [idx]
                     {:id (str "tag-" idx)
                      :kind "tag"
                      :label (str "Tag " idx)})
                   (range tag-count))
        objects (mapv (fn [idx]
                        {:id (str "obj-" idx)
                         :kind "object"
                         :label (str "Object " idx)})
                      (range object-count))
        nodes (into tags objects)
        links (mapv (fn [idx]
                      {:source (str "obj-" idx)
                       :target (str "tag-" (mod idx tag-count))})
                    (range object-count))
        compact (logic/layout-nodes nodes links :tags-and-objects false {:link-distance 40})
        loose (logic/layout-nodes nodes links :tags-and-objects false {:link-distance 140})
        compact-by-id (into {} (map (juxt :id identity) compact))
        loose-by-id (into {} (map (juxt :id identity) loose))
        compact-node (get compact-by-id "obj-100")
        loose-node (get loose-by-id "obj-100")]
    (is (not= [(:x compact-node) (:y compact-node)]
              [(:x loose-node) (:y loose-node)]))))
