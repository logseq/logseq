(ns frontend.components.query.result-test
  (:require [cljs.test :refer [deftest is]]
            [frontend.components.query.result :as query-result]
            [frontend.db.hooks :as db-hooks]
            [logseq.shui.hooks :as hooks]))

(defn- with-query-snapshot
  [snapshot f]
  (let [resource-keys (atom [])]
    (with-redefs [db-hooks/use-resource-snapshot
                  (fn [resource-key]
                    (swap! resource-keys conj resource-key)
                    snapshot)
                  hooks/use-effect! (fn [& _args])]
      (f resource-keys))))

(deftest custom-query-subscribes-to-serialized-worker-resources-test
  (let [current-block-uuid (random-uuid)
        dsl-row-uuid (random-uuid)
        datalog-row-uuid (random-uuid)
        resource-keys (atom [])
        dsl-query {:query "(task TODO)"
                   :remove-block-children? false
                   :result-transform '(partial sort-by :block/title)}
        datalog-form '[:find (pull ?block [:block/uuid])
                       :in $ ?day ?current-page %
                       :where
                       [?block :block/journal-day ?day]
                       [(= ?current-page "Context Page")]
                       (journal-block ?block)]
        rules '[[(journal-block ?block)
                 [?block :block/journal-day]]]
        datalog-query {:query datalog-form
                       :inputs [:today :current-page]
                       :rules rules}]
    (with-redefs [db-hooks/use-resource-snapshot
                  (fn [resource-key]
                    (swap! resource-keys conj resource-key)
                    {:status :ready
                     :value {:rows [(if (= :dsl (get-in resource-key [1 :kind]))
                                      dsl-row-uuid
                                      datalog-row-uuid)]}})
                  hooks/use-effect! (fn [& _args])]
      (is (= {:status :ready :rows [dsl-row-uuid]}
             (query-result/use-query-result
              {:dsl-query? true
               :cards? true
               :current-page-title "Context Page"
               :current-block-uuid current-block-uuid
               :block/uuid current-block-uuid}
              dsl-query)))
      (is (= {:status :ready :rows [datalog-row-uuid]}
             (query-result/use-query-result
              {:dsl-query? false
               :current-page-title "Context Page"
               :today-day 20260721
               :current-block-uuid current-block-uuid
               :block/uuid current-block-uuid}
              datalog-query)))
      (is (= [[:query
               {:kind :dsl
                :query "(task TODO)"
                :cards? true
                :current-block-uuid current-block-uuid
                :remove-block-children? false
                :result-transform-edn
                "(partial sort-by :block/title)"}]
              [:query
               {:kind :datalog
                :query datalog-form
                :inputs [:today :current-page]
                :rules rules
                :current-page-title "Context Page"
                :today-day 20260721
                :current-block-uuid current-block-uuid}]]
             @resource-keys)))))

(deftest use-query-result-shares-rows-after-render-test
  (let [rows [(random-uuid)]
        query-result (atom :unset)
        effect (atom nil)
        current-block-uuid (random-uuid)]
    (with-redefs [db-hooks/use-resource-snapshot
                  (fn [_] {:status :ready :value {:rows rows}})
                  hooks/use-effect! (fn [setup-fn deps]
                                      (reset! effect [setup-fn deps]))]
      (is (= {:status :ready :rows rows}
             (query-result/use-query-result
              {:dsl-query? true
               :query-result query-result
               :current-block-uuid current-block-uuid}
              {:query "(task TODO)"})))
      (is (= :unset @query-result)
          "Rendering must not update consumers of the shared atom.")
      (is (= [query-result :ready rows] (second @effect)))
      (when-let [setup-fn (first @effect)]
        (setup-fn))
      (is (= rows @query-result)
          "Child {{function}} blocks read this atom from shared block config."))))

(deftest use-query-result-keeps-shared-rows-while-loading-test
  (let [query-result (atom :unset)
        effect (atom nil)]
    (with-redefs [db-hooks/use-resource-snapshot
                  (fn [_] {:status :loading})
                  hooks/use-effect! (fn [setup-fn deps]
                                      (reset! effect [setup-fn deps]))]
      (is (= {:status :loading :rows nil}
             (query-result/use-query-result
              {:dsl-query? true
               :query-result query-result
               :current-block-uuid (random-uuid)}
              {:query "(task TODO)"}))
          "Loading snapshots stay distinguishable from a ready empty result.")
      (when-let [setup-fn (first @effect)]
        (setup-fn))
      (is (= :unset @query-result)
          "Loading must not clear {{function}} consumers before rows arrive."))))

(deftest use-query-result-throws-worker-query-errors-test
  (with-query-snapshot
    {:status :ready
     :value {:rows []
             :error {:message "Invalid regular expression: /(/: Unterminated group"}}}
    (fn [_]
      (is (thrown-with-msg?
           js/Error
           #"Invalid regular expression"
           (query-result/use-query-result
            {:dsl-query? true
             :current-block-uuid (random-uuid)}
            {:query "(task TODO)"}))
          "Query syntax errors stay in the query error boundary instead of emptying the page."))))

(deftest use-query-result-throws-snapshot-errors-test
  (with-query-snapshot
    {:status :error :error (js/Error. "worker load failed")}
    (fn [_]
      (is (thrown-with-msg?
           js/Error
           #"worker load failed"
           (query-result/use-query-result
            {:dsl-query? true
             :current-block-uuid (random-uuid)}
            {:query "(task TODO)"}))))))

(deftest advanced-query-spec-sends-legacy-simple-query-list-as-datalog-test
  (let [current-block-uuid (random-uuid)]
    (with-query-snapshot
      {:status :ready :value {:rows []}}
      (fn [resource-keys]
        (is (= {:status :ready :rows []}
               (query-result/use-query-result
                {:dsl-query? false
                 :current-block-uuid current-block-uuid}
                {:query '(task WAIT WAITING)
                 :title "Tasks on wait/waiting"})))
        (is (= [[:query {:kind :datalog
                         :query '(task WAIT WAITING)
                         :current-block-uuid current-block-uuid}]]
               @resource-keys)
            "Advanced queries keep a simple-query list as :datalog; the worker isolates that shape.")))))
