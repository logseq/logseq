(ns frontend.components.query-test
  (:require ["react" :as react]
            ["react-dom/server" :as react-dom-server]
            [clojure.string :as string]
            [cljs.test :refer [deftest is]]
            [frontend.components.query :as query]
            [frontend.components.query.result :as query-result]
            [frontend.components.query.view :as query-view]
            [frontend.context.i18n :refer [t]]
            [frontend.rfx :as rfx]
            [frontend.state :as state]
            [frontend.ui :as ui]
            [goog.object :as gobj]
            [logseq.shui.hooks :as hooks]))

(defn- render-static
  [element]
  (let [previous-react (gobj/get js/globalThis "React")]
    (gobj/set js/globalThis "React" react)
    (try
      (.renderToStaticMarkup react-dom-server element)
      (finally
        (if (some? previous-react)
          (gobj/set js/globalThis "React" previous-react)
          (js-delete js/globalThis "React"))))))

(deftest built-in-custom-query-detection-requires-stable-title-key
  (let [repo-config {:default-queries
                     {:journals [{:title-key :journal.default-query/doing
                                  :query '[:find ?b]
                                  :inputs [:today]}]}}]
    (is (true? (#'query/built-in-custom-query? repo-config
                                                {:title-key :journal.default-query/doing
                                                 :query '[:find ?b]
                                                 :inputs [:today]})))
    (is (false? (#'query/built-in-custom-query? repo-config
                                                 {:query '[:find ?b]
                                                  :inputs [:today]})))
    (is (false? (#'query/built-in-custom-query? repo-config
                                                 {:title-key :journal.default-query/todo
                                                  :query '[:find ?b]
                                                  :inputs [:today]})))))

(deftest resolve-built-in-query-allows-explicit-built-in-queries
  (let [repo-config {:default-queries {:journals []}}]
    (is (true? (#'query/resolve-built-in-query? repo-config true {:title "TODO"})))
    (is (false? (#'query/resolve-built-in-query? repo-config false {:title "TODO"})))))

(deftest scalar-custom-query-results-render-as-list-test
  (let [html (render-static
              (query/custom-query-inner
               {:built-in-query? false}
               {:query '[:find ?b]}
               {:current-block {:block/uuid (random-uuid)}
                :result [42]
                :group-by-page? false}))]
    (is (string/includes? html "<li>42</li>"))))

(defn- render-query-inner
  [opts]
  (render-static
   (query/custom-query-inner
    {:built-in-query? false}
    {:query '[:find ?b]}
    (merge {:current-block {:block/uuid (random-uuid)}
            :group-by-page? false}
           opts))))

(deftest custom-query-inner-shows-loading-not-empty-while-resource-pending-test
  (doseq [status [:loading :missing]]
    (let [html (render-query-inner {:status status :result nil})]
      (is (string/includes? html "icon-loading")
          "A pending query resource must show the loading indicator.")
      (is (string/includes? html (t :ui/loading)))
      (is (not (string/includes? html (t :search/no-result)))
          "Loading must not reuse the empty-result copy."))))

(deftest custom-query-inner-shows-empty-only-when-ready-with-no-rows-test
  (let [html (render-query-inner {:status :ready :result []})]
    (is (string/includes? html (t :search/no-result)))
    (is (not (string/includes? html "icon-loading")))))

(deftest custom-query-inner-renders-ready-and-query-card-rows-test
  (let [card-uuid (random-uuid)
        rendered (atom nil)]
    (with-redefs [query-view/query-result
                  (fn [config _block rows]
                    (reset! rendered {:query (:query config)
                                      :cards? (:cards? config)
                                      :rows rows})
                    [:div.query-result-stub])]
      (let [html (render-static
                  (query/custom-query-inner
                   {:built-in-query? false
                    :cards? true}
                   {:query "(and)"}
                   {:current-block {:block/uuid (random-uuid)}
                    :status :ready
                    :result [card-uuid]
                    :group-by-page? false}))]
        (is (string/includes? html "query-result-stub")
            "Cards queries whose DSL is (and) still render matching card rows.")
        (is (not (string/includes? html (t :search/no-result))))
        (is (= {:query "(and)" :cards? true :rows [card-uuid]}
               @rendered))))))

(defn- render-custom-query*
  [config q result]
  (with-redefs [rfx/use-sub (constantly {})
                state/get-current-repo (constantly "query-test")
                hooks/use-memo (fn [f _deps] (f))
                hooks/use-atom (fn [a] [@a #(reset! a %)])
                query-result/use-query-result (fn [_config _query] result)
                ui/foldable (fn [_title body _opts] (body))]
    (render-static
     (query/custom-query* config q))))

(deftest custom-query-hides-no-result-while-query-resource-is-loading-test
  (let [html (render-custom-query*
              {:built-in-query? false
               :current-block {:block/uuid (random-uuid)}}
              {:query '[:find ?b]}
              {:status :loading :rows nil})]
    (is (string/includes? html "icon-loading"))
    (is (not (string/includes? html (t :search/no-result)))
        "custom-query* must not treat a loading snapshot as zero rows.")))

(deftest built-in-query-stays-visible-while-loading-and-hides-when-ready-empty-test
  (let [config {:built-in-query? true
                :current-block {:block/uuid (random-uuid)}
                :->hiccup (fn [_result _options _attrs] [:div])}
        q {:query '[:find ?b]
           :title-key :journal.default-query/doing}
        loading-html (render-custom-query* config q {:status :loading :rows nil})
        empty-html (render-custom-query* config q {:status :ready :rows []})]
    (is (string/includes? loading-html "custom-query")
        "Built-in queries must stay on screen while their resource is loading.")
    (is (string/includes? loading-html "icon-loading"))
    (is (not (string/includes? empty-html "custom-query"))
        "Ready built-in queries with zero rows stay hidden.")))

(deftest built-in-block-query-preserves-default-page-grouping-test
  (let [captured-options (atom nil)
        current-block {:block/uuid (random-uuid)}
        result [(random-uuid)]]
    (with-redefs [rfx/use-sub (constantly {})
                  state/get-current-repo (constantly "query-test")
                  hooks/use-memo (fn [f _deps] (f))
                  hooks/use-atom (fn [a] [@a #(reset! a %)])
                  query-result/use-query-result (fn [_config _query]
                                                  {:status :ready :rows result})
                  ui/foldable (fn [_title body _opts] (body))]
      (render-static
       (query/custom-query*
        {:built-in-query? true
         :current-block current-block
         :->hiccup (fn [_result options _attrs]
                     (reset! captured-options options)
                     [:div])}
        {:query '[:find ?b]}))
      (is (true? (:group-by-page? @captured-options))
          "Ordinary built-in block queries should keep the master default."))))
