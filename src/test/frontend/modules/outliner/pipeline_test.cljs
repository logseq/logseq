(ns frontend.modules.outliner.pipeline-test
  (:require [cljs.test :refer [deftest is]]
            [frontend.db.subs :as db-subs]
            [frontend.handler.route :as route-handler]
            [frontend.modules.outliner.pipeline :as pipeline]
            [frontend.state :as state]
            [frontend.util :as util]))

(deftest compact-worker-broadcast-applies-the-exact-delta-once-and-keeps-page-events-test
  (let [original-state (state/get-state)
        state-calls (atom [])
        applied-deltas (atom [])
        published-events (atom [])
        repo "broadcast-render-delta-test"
        delta {:graph-id repo
               :rev 7
               :blocks {}
               :deleted {}
               :children {}
               :affected-keys #{[:graph]}}
        rename-data {:old-name "before" :new-name "after"}
        tx-meta {:client-id "client"
                 :outliner-op :rename-page
                 :data rename-data}]
    (try
      (state/replace-state! {:client-id "client"})
      (with-redefs [db-subs/apply-delta! (fn [value]
                                           (swap! applied-deltas conj value)
                                           true)
                    state/get-current-repo (constantly repo)
                    state/get-current-page (constantly nil)
                    state/set-state! (fn [& args]
                                       (swap! state-calls conj args))
                    state/pub-event! (fn [event]
                                       (swap! published-events conj event))]
        (pipeline/invoke-hooks {:repo repo
                                :tx-meta tx-meta
                                :delta delta})
        (is (= 1 (count @applied-deltas)))
        (is (identical? delta (first @applied-deltas))
            "The broadcast entry point must pass the worker-owned delta through untouched.")
        (is (not-any? #(= :db/latest-transacted-entity-uuids (first %))
                      @state-calls))
        (is (= [[:page/renamed repo rename-data]] @published-events)
            "Page lifecycle events remain a narrow non-renderer side effect."))
      (finally
        (state/replace-state! original-state)))))

(deftest deleted-blocks-are-removed-from-the-sidebar-test
  (let [original-state (state/get-state)
        removed-ids (atom nil)
        repo "sidebar-tombstone-test"
        deleted-uuid (random-uuid)
        delta {:graph-id repo
               :rev 9
               :blocks {}
               :deleted {deleted-uuid {:rev 9 :db/id 42}}
               :children {}
               :affected-keys #{}}
        tx-meta {:client-id "client"}]
    (try
      (state/replace-state! {:client-id "client"})
      (with-redefs [db-subs/apply-delta! (constantly true)
                    state/get-current-repo (constantly repo)
                    state/get-current-page (constantly nil)
                    state/sidebar-remove-deleted-block! (fn [ids]
                                                          (reset! removed-ids ids))]
        (pipeline/invoke-hooks {:repo repo
                                :tx-meta tx-meta
                                :delta delta})
        (is (= [42] @removed-ids)
            "Deleted block tombstones drop the matching sidebar entries."))
      (finally
        (state/replace-state! original-state)))))

(deftest recycled-pages-are-removed-from-recents-test
  (let [original-state (state/get-state)
        repo "recycled-page-recents-test"
        page-uuid (random-uuid)
        delta {:graph-id repo
               :rev 10
               :blocks {page-uuid {:db/id 42
                                   :block/uuid page-uuid
                                   :block/tags [{:db/ident :logseq.class/Page}]
                                   :logseq.property/deleted-at 1}}
               :deleted {}
               :children {}
               :affected-keys #{[:entity page-uuid]}}
        tx-meta {:client-id "client"
                 :outliner-op :delete-page
                 :deleted-page "Deleted page"}]
    (try
      (state/replace-state! {:client-id "client"
                             :git/current-repo repo
                             :ui/recent-pages {repo [42 7]}})
      (with-redefs [db-subs/apply-delta! (constantly true)
                    state/get-current-page (constantly nil)
                    state/pub-event! (constantly nil)]
        (pipeline/invoke-hooks {:repo repo
                                :tx-meta tx-meta
                                :delta delta})
        (is (= [7] (state/get-recent-pages))
            "Recycling a page removes only that page from recent history."))
      (finally
        (state/replace-state! original-state)))))

(deftest hard-deleted-pages-are-removed-from-recents-test
  (let [original-state (state/get-state)
        repo "hard-deleted-page-recents-test"
        page-uuid (random-uuid)
        delta {:graph-id repo
               :rev 11
               :blocks {}
               :deleted {page-uuid {:rev 11 :db/id 42}}
               :children {}
               :affected-keys #{[:entity page-uuid]}}
        tx-meta {:client-id "client"
                 :outliner-op :delete-page
                 :deleted-page "Deleted page"}]
    (try
      (state/replace-state! {:client-id "client"
                             :git/current-repo repo
                             :ui/recent-pages {repo [42 7]}})
      (with-redefs [db-subs/apply-delta! (constantly true)
                    state/get-current-page (constantly nil)
                    state/sidebar-remove-deleted-block! (constantly nil)
                    state/pub-event! (constantly nil)]
        (pipeline/invoke-hooks {:repo repo
                                :tx-meta tx-meta
                                :delta delta})
        (is (= [7] (state/get-recent-pages))
            "Hard deletion removes only that page from recent history."))
      (finally
        (state/replace-state! original-state)))))

(defn- recycled-page-delta
  [page-uuid]
  {:graph-id "delete-nav-test"
   :rev 12
   :blocks {page-uuid {:db/id 42
                       :block/uuid page-uuid
                       :block/tags [{:db/ident :logseq.class/Page}]
                       :logseq.property/deleted-at 1}}
   :deleted {}
   :children {}
   :affected-keys #{[:entity page-uuid]}})

(defn- hard-deleted-page-delta
  [page-uuid]
  {:graph-id "delete-nav-test"
   :rev 13
   :blocks {}
   :deleted {page-uuid {:rev 13 :db/id 42}}
   :children {}
   :affected-keys #{[:entity page-uuid]}})

(defn- invoke-delete-hooks
  [{:keys [current-page delta tx-meta]}]
  (let [repo "delete-nav-test"
        nav-calls (atom [])]
    (with-redefs [db-subs/apply-delta! (constantly true)
                  state/get-current-repo (constantly repo)
                  state/get-current-page (constantly current-page)
                  state/sidebar-remove-deleted-block! (constantly nil)
                  state/pub-event! (constantly nil)
                  route-handler/redirect-to-previous! (fn []
                                                        (swap! nav-calls conj :previous))
                  route-handler/redirect-to-home! (fn [& _]
                                                    (swap! nav-calls conj :home))]
      (pipeline/invoke-hooks {:repo repo
                              :tx-meta (merge {:client-id "client"
                                               :outliner-op :delete-page
                                               :deleted-page "Page B"}
                                              tx-meta)
                              :delta delta})
      @nav-calls)))

(deftest recycling-current-page-goes-to-previous-route-test
  (let [original-state (state/get-state)
        page-uuid (random-uuid)]
    (try
      (state/replace-state! {:client-id "client"})
      (is (= [:previous]
             (invoke-delete-hooks
              {:current-page (str page-uuid)
               :delta (recycled-page-delta page-uuid)}))
          "Deleting the current page goes back to the previous page/block, not home.")
      (finally
        (state/replace-state! original-state)))))

(deftest recycling-other-page-does-not-navigate-test
  (let [original-state (state/get-state)
        page-uuid (random-uuid)]
    (try
      (state/replace-state! {:client-id "client"})
      (is (= []
             (invoke-delete-hooks
              {:current-page (str (random-uuid))
               :delta (recycled-page-delta page-uuid)}))
          "Deleting a page that is not the current route must not steal navigation.")
      (finally
        (state/replace-state! original-state)))))

(deftest hard-deleting-current-page-goes-to-previous-route-test
  (let [original-state (state/get-state)
        page-uuid (random-uuid)]
    (try
      (state/replace-state! {:client-id "client"})
      (is (= [:previous]
             (invoke-delete-hooks
              {:current-page (str page-uuid)
               :delta (hard-deleted-page-delta page-uuid)}))
          "Permanently deleting the current page goes back to the previous page/block.")
      (finally
        (state/replace-state! original-state)))))

(deftest hard-deleting-other-page-does-not-navigate-test
  (let [original-state (state/get-state)
        page-uuid (random-uuid)]
    (try
      (state/replace-state! {:client-id "client"})
      (is (= []
             (invoke-delete-hooks
              {:current-page (str (random-uuid))
               :delta (hard-deleted-page-delta page-uuid)}))
          "Permanently deleting a non-current page must not steal navigation.")
      (finally
        (state/replace-state! original-state)))))

(deftest recycling-current-page-on-mobile-goes-to-previous-route-test
  (let [original-state (state/get-state)
        page-uuid (random-uuid)]
    (try
      (state/replace-state! {:client-id "client"})
      (with-redefs [util/mobile? (constantly true)]
        (is (= [:previous]
               (invoke-delete-hooks
                {:current-page (str page-uuid)
                 :delta (recycled-page-delta page-uuid)}))
            "The shared page-menu deletion flow relies on pipeline navigation on mobile too."))
      (finally
        (state/replace-state! original-state)))))

(deftest recycling-current-block-goes-to-previous-route-test
  (let [original-state (state/get-state)
        block-uuid (random-uuid)]
    (try
      (state/replace-state! {:client-id "client"})
      (is (= [:previous]
             (invoke-delete-hooks
              {:current-page (str block-uuid)
               :delta {:graph-id "delete-nav-test"
                       :rev 14
                       :blocks {block-uuid {:db/id 99
                                            :block/uuid block-uuid
                                            :logseq.property/deleted-at 1}}
                       :deleted {}
                       :children {}
                       :affected-keys #{[:entity block-uuid]}}}))
          "Deleting the focused block also returns to the previous page/block.")
      (finally
        (state/replace-state! original-state)))))

(deftest recycling-current-page-during-initial-pages-does-not-navigate-test
  (let [original-state (state/get-state)
        page-uuid (random-uuid)]
    (try
      (state/replace-state! {:client-id "client"})
      (is (= []
             (invoke-delete-hooks
              {:current-page (str page-uuid)
               :delta (recycled-page-delta page-uuid)
               :tx-meta {:initial-pages? true}}))
          "Graph load must not treat recycled pages as a user delete navigation.")
      (finally
        (state/replace-state! original-state)))))

(deftest remote-title-update-skipped-during-ime-composition-test
  (let [original-state (state/get-state)
        repo "ime-composition-title-test"
        block-uuid (random-uuid)
        set-content-calls (atom [])
        delta {:graph-id repo
               :rev 15
               :blocks {block-uuid {:block/uuid block-uuid
                                    :block/title "[\"~#'\",\"你好\"]"}}
               :deleted {}
               :children {}
               :affected-keys #{[:entity block-uuid]}}
        tx-meta {:client-id "remote-client"}]
    (try
      (state/replace-state! {:client-id "local-client"
                             :editor/in-composition? true
                             :editor/block {:block/uuid block-uuid}
                             :editor/content {block-uuid "ni"}})
      (with-redefs [db-subs/apply-delta! (constantly true)
                    state/get-current-repo (constantly repo)
                    state/get-current-page (constantly nil)
                    state/set-edit-content! (fn
                                              ([title]
                                               (swap! set-content-calls conj title))
                                              ([_input-id title]
                                               (swap! set-content-calls conj title))
                                              ([_input-id title _opts]
                                               (swap! set-content-calls conj title)))]
        (pipeline/invoke-hooks {:repo repo
                                :tx-meta tx-meta
                                :delta delta})
        (is (= [] @set-content-calls)
            "Remote title updates must not overwrite the textarea while IME composition is active."))
      (finally
        (state/replace-state! original-state)))))

(deftest remote-title-update-applies-when-not-composing-test
  (let [original-state (state/get-state)
        repo "ime-idle-title-test"
        block-uuid (random-uuid)
        set-content-calls (atom [])
        delta {:graph-id repo
               :rev 16
               :blocks {block-uuid {:block/uuid block-uuid
                                    :block/title "你好"}}
               :deleted {}
               :children {}
               :affected-keys #{[:entity block-uuid]}}
        tx-meta {:client-id "remote-client"}]
    (try
      (state/replace-state! {:client-id "local-client"
                             :editor/in-composition? false
                             :editor/block {:block/uuid block-uuid}
                             :editor/content {block-uuid "old"}})
      (with-redefs [db-subs/apply-delta! (constantly true)
                    state/get-current-repo (constantly repo)
                    state/get-current-page (constantly nil)
                    state/set-edit-content! (fn
                                              ([title]
                                               (swap! set-content-calls conj title))
                                              ([_input-id title]
                                               (swap! set-content-calls conj title))
                                              ([_input-id title _opts]
                                               (swap! set-content-calls conj title)))]
        (pipeline/invoke-hooks {:repo repo
                                :tx-meta tx-meta
                                :delta delta})
        (is (= ["你好"] @set-content-calls)
            "Remote title updates still apply when IME composition is idle."))
      (finally
        (state/replace-state! original-state)))))

(deftest undo-redo-removes-deleted-pages-from-recent-test
  (let [original-state (state/get-state)
        repo "history-graph"
        page-uuid (random-uuid)
        page {:db/id 42
              :block/uuid page-uuid
              :block/tags [{:db/ident :logseq.class/Page}]
              :logseq.property/deleted-at 1}]
    (try
      (with-redefs [db-subs/apply-delta! (constantly true)
                    state/get-current-page (constantly nil)
                    state/sidebar-remove-deleted-block! (constantly nil)
                    state/pub-event! (constantly nil)]
        (doseq [action [:undo? :redo?]
                delta [{:blocks {page-uuid page} :deleted {}}
                       {:blocks {} :deleted {page-uuid {:db/id 42}}}]]
          (state/replace-state! {:client-id "client"
                                :git/current-repo repo
                                :ui/recent-pages {repo [42 7]}})
          (pipeline/invoke-hooks {:repo repo
                                  :tx-meta {:client-id "client" action true}
                                  :delta delta})
          (is (= [7] (state/get-recent-pages)))
          (pipeline/invoke-hooks {:repo repo
                                  :tx-meta {:client-id "client" action true}
                                  :delta {:blocks {page-uuid (dissoc page :logseq.property/deleted-at)}
                                          :deleted {}}})
          (is (= [7] (state/get-recent-pages)))))
      (finally
        (state/replace-state! original-state)))))
