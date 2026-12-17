(ns frontend.components.cmdk.state-test
  (:require [cljs.test :refer [deftest is testing]]
            [frontend.components.cmdk.state :as state]
            [frontend.util :as util]
            [goog.object :as gobj]
            [frontend.storage :as storage]))

(defn- key-event
  [{:keys [key ctrl? meta?]}]
  (let [prevented? (atom false)
        stopped? (atom false)
        event (js-obj)]
    (gobj/set event "key" key)
    (gobj/set event "ctrlKey" (boolean ctrl?))
    (gobj/set event "metaKey" (boolean meta?))
    (gobj/set event "preventDefault" #(reset! prevented? true))
    (gobj/set event "stopPropagation" #(reset! stopped? true))
    {:event event
     :prevented? prevented?
     :stopped? stopped?}))

(deftest default-cmdk-context?-true-for-global-open
  (testing "default cmdk context is true for global open"
    (is (true? (state/default-cmdk-context? {} :global nil)))
    (is (true? (state/default-cmdk-context? {} nil nil)))))

(deftest save-last-cmdk-search!-writes-per-repo
  (testing "save writes query and filter-group isolated by repo key"
    (let [saved* (atom {})]
      (with-redefs [storage/get (fn [_] @saved*)
                    storage/set (fn [_ value] (reset! saved* value))]
        (state/save-last-cmdk-search! "repo-a" "first query" :nodes)
        (state/save-last-cmdk-search! "repo-b" "second query" :code)
        (is (= "first query" (get-in @saved* ["repo-a" :query])))
        (is (= :nodes (get-in @saved* ["repo-a" :filter-group])))
        (is (= "second query" (get-in @saved* ["repo-b" :query])))
        (is (= :code (get-in @saved* ["repo-b" :filter-group])))))))

(deftest load-last-cmdk-search-reads-per-repo
  (testing "load reads persisted value by repo key"
    (with-redefs [storage/get (fn [_]
                                {"repo-a" {:query "alpha" :filter-group :nodes}
                                 "repo-b" {:query "beta" :filter-group :code}})]
      (is (= {:query "alpha" :filter-group :nodes}
             (state/load-last-cmdk-search "repo-a")))
      (is (= {:query "beta" :filter-group :code}
             (state/load-last-cmdk-search "repo-b")))
      (is (nil? (state/load-last-cmdk-search "repo-c"))))))

(deftest consume-open-search-sidebar-keydown-stops-editor-shortcut
  (testing "cmdk consumes mod+Enter before the focused editor can cycle todo"
    (let [{:keys [event prevented? stopped?]} (key-event {:key "Enter" :ctrl? true})
          opened? (atom false)]
      (with-redefs [util/meta-key? (constantly true)]
        (is (true? (state/consume-open-search-sidebar-keydown! event #(reset! opened? true))))
        (is (true? @opened?))
        (is (true? @prevented?))
        (is (true? @stopped?))))))

(deftest consume-open-search-sidebar-keydown-ignores-other-keys
  (testing "cmdk leaves non-shortcut keydowns available to normal handling"
    (let [{plain-enter :event plain-prevented? :prevented? plain-stopped? :stopped?}
          (key-event {:key "Enter"})
          {mod-n :event mod-n-prevented? :prevented? mod-n-stopped? :stopped?}
          (key-event {:key "n" :ctrl? true})
          opened* (atom 0)]
      (with-redefs [util/meta-key? (constantly false)]
        (is (nil? (state/consume-open-search-sidebar-keydown! plain-enter #(swap! opened* inc)))))
      (with-redefs [util/meta-key? (constantly true)]
        (is (nil? (state/consume-open-search-sidebar-keydown! mod-n #(swap! opened* inc)))))
      (is (= 0 @opened*))
      (is (false? @plain-prevented?))
      (is (false? @plain-stopped?))
      (is (false? @mod-n-prevented?))
      (is (false? @mod-n-stopped?)))))

(deftest init-prioritizes-initial-input-over-saved-query
  (testing "initial-input wins over persisted query when both exist"
    (with-redefs [storage/get (fn [_]
                                {"repo-a" {:query "persisted query"
                                           :filter-group :nodes}})]
      (let [result (state/build-initial-cmdk-search
                    {:initial-input "typed query"}
                    :global
                    nil
                    "repo-a")]
        (is (= "typed query" (:input result)))
        (is (nil? (:filter result)))))))

(deftest build-initial-exposes-filter-for-core-init
  (testing "restored filter should be available via :filter"
    (with-redefs [storage/get (fn [_]
                                {"repo-a" {:query "persisted query"
                                           :filter-group :code}})]
      (let [result (state/build-initial-cmdk-search {} :global nil "repo-a")]
        (is (= {:group :code} (:filter result)))))))

(deftest non-default-open-does-not-read-or-overwrite-saved-search
  (testing "non-default mode should not read or write cmdk last search"
    (let [get-count* (atom 0)
          set-count* (atom 0)]
      (with-redefs [storage/get (fn [_]
                                  (swap! get-count* inc)
                                  {"repo-a" {:query "persisted query"
                                             :filter-group :nodes}})
                    storage/set (fn [_ _]
                                  (swap! set-count* inc))]
        (let [result (state/build-initial-cmdk-search {} :themes nil "repo-a")]
          (is (= "" (:input result)))
          (is (= {:group :themes} (:filter result))))
        (state/persist-last-cmdk-search! {} :themes nil "repo-a" "fresh query" {:group :themes})
        (is (= 0 @get-count*))
        (is (= 0 @set-count*))))))

(deftest cmdk-block-search-options-default-and-nodes
  (testing "default and nodes options keep snippet enabled and include expected base params"
    (is (= {:limit 10 :search-limit 100 :dev? false :built-in? true :enable-snippet? true
            :include-matched-count? true}
           (state/cmdk-block-search-options {:dev? false})))
    (is (= {:limit 10 :search-limit 100 :dev? true :built-in? true :enable-snippet? true
            :include-matched-count? true}
           (state/cmdk-block-search-options {:filter-group :nodes :dev? true})))
    (is (= {:limit 100 :search-limit 100 :dev? true :built-in? true :enable-snippet? true
            :include-matched-count? true}
           (state/cmdk-block-search-options {:filter-group :nodes :dev? true :expanded? true})))))

(deftest cmdk-block-search-options-code
  (testing "code filter options include larger search limit and code-only flag"
    (is (= {:limit 20
            :search-limit 300
            :dev? true
            :built-in? true
            :enable-snippet? true
            :include-matched-count? true
            :code-only? true}
           (state/cmdk-block-search-options {:filter-group :code :dev? true})))))

(deftest cmdk-block-search-options-current-page-and-move-blocks
  (testing "current-page adds page and move-blocks adds page-only flag"
    (is (= {:limit 10
            :search-limit 100
            :enable-snippet? true
            :include-matched-count? true
            :page "00000000-0000-0000-0000-000000000111"}
           (state/cmdk-block-search-options {:filter-group :current-page
                                             :dev? false
                                             :page-uuid #uuid "00000000-0000-0000-0000-000000000111"})))
    (is (= {:limit 10
            :search-limit 100
            :dev? true
            :built-in? true
            :enable-snippet? true
            :include-matched-count? true
            :page-only? true}
           (state/cmdk-block-search-options {:filter-group :nodes
                                             :dev? true
                                             :action :move-blocks})))))

(deftest enter-plan-a-row-chosen-wins-and-a-wait-is-bounded
  (let [text ["Musr" nil]
        waiting {:searched text :at 1000}
        plan #(state/enter-plan (merge {:searched text :pending waiting :now 1025} %))]
    (testing "↵ again on the same text while the first waits on its page: held, one page opens"
      (is (= :hold (plan {}))))
    (testing "a row chosen meanwhile: ↵ acts on it at once"
      (is (= :act (plan {:chosen? true}))))
    (testing "the rows for the text in meanwhile: ↵ acts on them at once"
      (is (= :act (plan {:landed? true}))))
    (testing "the first ↵ waiting too long: another looks the page up again"
      (is (= :hold (plan {:now (+ 1000 (dec state/enter-hold-ms))})))
      (is (= :look-up (plan {:now (+ 1000 state/enter-hold-ms)}))))
    (testing "↵ on other text, or none waiting: the page is looked up"
      (is (= :look-up (plan {:searched ["Mus" nil]})))
      (is (= :look-up (plan {:pending nil}))))))

(deftest enter-still-wanted-only-while-the-omnibox-is-as-it-was-pressed
  (let [pressed {:searched ["Musr" nil] :repo "graph-a" :route {:path "/page/a"}
                 :up? true :top-dialog :ls-dialog-cmdk}
        wanted? (fn [waiting? changes] (state/enter-still-wanted? waiting? pressed (merge pressed changes)))]
    (testing "nothing changed: the page opens"
      (is (true? (wanted? true {}))))
    (testing "given way (a row chosen, ↵ on the rows, the text changed and back, the Omnibox gone)"
      (is (false? (wanted? false {}))))
    (testing "the Omnibox closing, by Esc or a click outside"
      (is (false? (wanted? true {:up? false}))))
    (testing "another dialog opened over it"
      (is (false? (wanted? true {:top-dialog 7}))))
    (testing "another graph, another route"
      (is (false? (wanted? true {:repo "graph-b"})))
      (is (false? (wanted? true {:route {:path "/page/b"}}))))
    (testing "other text, another filter (/)"
      (is (false? (wanted? true {:searched ["Musr hall" nil]})))
      (is (false? (wanted? true {:searched ["Musr" {:group :pages}]}))))))
