(ns frontend.handler.page-test
  (:require [cljs.test :refer [async deftest is]]
            [clojure.string :as string]
            [frontend.commands :as commands]
            [frontend.config :as config]
            [frontend.context.i18n :refer [t]]
            [frontend.date :as date]
            [frontend.db.async :as db-async]
            [frontend.db.transact :as db-transact]
            [frontend.handler.common.page :as page-common-handler]
            [frontend.handler.db-based.page :as db-page-handler]
            [frontend.handler.editor :as editor-handler]
            [frontend.handler.graph :as graph-handler]
            [frontend.handler.notification :as notification]
            [frontend.handler.page :as page-handler]
            [frontend.handler.plugin :as plugin-handler]
            [frontend.state :as state]
            [frontend.util :as util]
            [frontend.util.url :as url-util]
            [promesa.core :as p]))

(deftest favorite-page-actions-load-page-through-worker-test
  (async done
    (let [page-id #uuid "33333333-3333-3333-3333-333333333333"
          calls (atom [])]
      (p/with-redefs [state/get-current-repo (constantly "test")
                      state/<invoke-db-worker
                      (fn [& args]
                        (swap! calls conj (vec args))
                        (p/resolved {:block/uuid page-id}))
                      page-common-handler/<db-favorite-page!
                      (fn [id]
                        (swap! calls conj [:favorite id])
                        (p/resolved nil))
                      page-common-handler/<db-unfavorite-page!
                      (fn [id]
                        (swap! calls conj [:unfavorite id])
                        (p/resolved nil))
                      state/update-favorites-updated!
                      (fn []
                        (swap! calls conj [:favorites-updated])
                        nil)]
        (-> (p/do!
             (page-handler/<favorite-page! "Page Name")
             (page-handler/<unfavorite-page! "Page Name"))
            (p/then
             (fn []
               (is (= [[:thread-api/pull "test" [:block/uuid] [:block/name "page name"]]
                       [:favorite page-id]
                       [:favorites-updated]
                       [:thread-api/pull "test" [:block/uuid] [:block/name "page name"]]
                       [:unfavorite page-id]
                       [:favorites-updated]]
                      @calls))))
            (p/catch
             (fn [error]
               (is false (str error))))
            (p/finally done))))))

(defn- install-page-on-chosen-stubs!
  [input loaded-page calls]
  (let [original-get-input state/get-input
        original-clear-editor-action! state/clear-editor-action!
        original-stop util/stop
        original-<get-block db-async/<get-block
        original-insert! commands/insert!
        original-get-selected-text editor-handler/get-selected-text
        original-conj-block-ref! state/conj-block-ref!
        original-create! page-handler/<create!]
    (set! state/get-input (constantly input))
    (set! state/clear-editor-action!
          (fn []
            (swap! calls conj [:clear-editor-action])))
    (set! util/stop
          (fn [e]
            (swap! calls conj [:stop e])))
    (set! db-async/<get-block
          (fn [repo id opts]
            (swap! calls conj [:get-block repo id opts])
            (p/resolved loaded-page)))
    (set! commands/insert!
          (fn [id value options]
            (set! (.-value input) value)
            (set! (.-selectionStart input) (count value))
            (swap! calls conj [:insert-command id value options])))
    (set! editor-handler/get-selected-text (constantly nil))
    (set! state/conj-block-ref!
          (fn [& args]
            (swap! calls conj (into [:conj-block-ref] args))))
    (set! page-handler/<create!
          (fn [& _]
            (throw (js/Error. "existing worker-loaded page should not be recreated"))))
    (fn restore-page-on-chosen-stubs! []
      (set! state/get-input original-get-input)
      (set! state/clear-editor-action! original-clear-editor-action!)
      (set! util/stop original-stop)
      (set! db-async/<get-block original-<get-block)
      (set! commands/insert! original-insert!)
      (set! editor-handler/get-selected-text original-get-selected-text)
      (set! state/conj-block-ref! original-conj-block-ref!)
      (set! page-handler/<create! original-create!))))

(deftest page-on-chosen-loads-uuid-result-through-worker-test
  (async done
    (let [page-id #uuid "11111111-1111-1111-1111-111111111111"
          loaded-page {:db/id 10
                       :block/uuid page-id
                       :block/title "Page"
                       :block/name "page"
                       :block/tags [{:db/ident :logseq.class/Page}]}
          event (doto (js-obj)
                  (aset "preventDefault" (fn []))
                  (aset "stopPropagation" (fn [])))
          calls (atom [])
          previous-state (state/get-state)
          previous-worker @state/*db-worker
          input #js {:value "[[Pa]]" :selectionStart 4}
          restore! (install-page-on-chosen-stubs! input loaded-page calls)]
      (state/swap-state! assoc :git/current-repo "test")
      (reset! state/*db-worker
              (fn [& args]
                (swap! calls conj (vec args))
                (p/resolved [])))
      (let [handler (page-handler/on-chosen-handler input "edit-input" 2 :markdown)]
        (-> (try
              (let [pending (handler {:db/id 10 :block/uuid page-id :block/title "Page" :page-ref "Page"} event)]
                (is (= "[[Page]]" (.-value input)))
                pending)
              (catch :default error
                (p/rejected error)))
            (p/then
             (fn []
               (let [calls' (vec (remove #(= :thread-api/update-thread-atom (first %)) @calls))
                     insert-call (some #(when (= :insert-command (first %)) %) calls')
                     insert-opts (nth insert-call 3 nil)]
                 (is (= [[:stop event]
                         [:insert-command "edit-input" "[[Page]]"
                          {:last-pattern "[[Pa"
                           :end-pattern "]]"
                           :command :page-ref}]
                         [:clear-editor-action]
                         [:get-block "test" page-id {:children? false}]
                         [:conj-block-ref loaded-page]]
                        (mapv (fn [call]
                                (if (= :insert-command (first call))
                                  (update call 3 dissoc :postfix-fn)
                                  call))
                              calls'))
                      (pr-str calls'))
                 (is (fn? (:postfix-fn insert-opts))))))
            (p/catch
             (fn [error]
               (is false (str error))))
            (p/finally
             (fn []
               (restore!)
               (state/replace-state! previous-state)
               (reset! state/*db-worker previous-worker)
               (done))))))))

(defn- install-hashtag-on-chosen-stubs!
  [page-class calls]
  (let [original-get-current-repo state/get-current-repo
        original-get-editor-action state/get-editor-action
        original-get-edit-content state/get-edit-content
        original-clear-editor-action! state/clear-editor-action!
        original-stop util/stop
        original-<get-block db-async/<get-block
        original-<get-alias-source-page db-async/<get-alias-source-page
        original-get-selected-text editor-handler/get-selected-text
        original-insert-command! editor-handler/insert-command!
        original-tag-on-chosen-handler db-page-handler/tag-on-chosen-handler]
    (set! state/get-current-repo (constantly "test"))
    (set! state/get-editor-action (constantly :page-search-hashtag))
    (set! state/get-edit-content (constantly ""))
    (set! state/clear-editor-action!
          (fn []
            (swap! calls conj [:clear-editor-action])))
    (set! util/stop
          (fn [e]
            (swap! calls conj [:stop e])))
    (set! db-async/<get-block
          (fn [repo id opts]
            (swap! calls conj [:get-block repo id opts])
            (p/resolved page-class)))
    (set! db-async/<get-alias-source-page
          (fn [repo id]
            (swap! calls conj [:get-alias-source-page repo id])
            (p/resolved nil)))
    (set! editor-handler/get-selected-text (constantly nil))
    (set! editor-handler/insert-command!
          (fn [& args]
            (swap! calls conj (into [:insert-command] args))
            (p/resolved nil)))
    (set! db-page-handler/tag-on-chosen-handler
          (fn [& args]
            (swap! calls conj (into [:tag-on-chosen] args))
            (p/resolved nil)))
    (fn restore-hashtag-on-chosen-stubs! []
      (set! state/get-current-repo original-get-current-repo)
      (set! state/get-editor-action original-get-editor-action)
      (set! state/get-edit-content original-get-edit-content)
      (set! state/clear-editor-action! original-clear-editor-action!)
      (set! util/stop original-stop)
      (set! db-async/<get-block original-<get-block)
      (set! db-async/<get-alias-source-page original-<get-alias-source-page)
      (set! editor-handler/get-selected-text original-get-selected-text)
      (set! editor-handler/insert-command! original-insert-command!)
      (set! db-page-handler/tag-on-chosen-handler original-tag-on-chosen-handler))))

(deftest hashtag-chosen-uses-current-input-value-when-editor-state-is-stale-test
  (async done
    (let [page-id #uuid "44444444-4444-4444-4444-444444444444"
          page-class {:db/id 4
                      :block/uuid page-id
                      :block/title "Page"
                      :block/name "page"
                      :db/ident :logseq.class/Page
                      :block/tags [{:db/ident :logseq.class/Tag}]}
          input (doto (js-obj)
                  (aset "value" "b1 #Page")
                  (aset "selectionStart" 8)
                  (aset "selectionEnd" 8)
                  (aset "focus" (fn [])))
          event (doto (js-obj)
                  (aset "identifier" "auto-complete/select")
                  (aset "preventDefault" (fn []))
                  (aset "stopPropagation" (fn [])))
          calls (atom [])
          restore! (install-hashtag-on-chosen-stubs! page-class calls)]
        (-> (try
              ((page-handler/on-chosen-handler input "edit-input" 4 :markdown)
               {:block/uuid page-id
                :block/title "Page"}
               event)
              (catch :default error
                (p/rejected error)))
            (p/then
             (fn []
               (let [tag-call (some #(when (= :tag-on-chosen (first %)) %) @calls)
                     insert-call (some #(when (= :insert-command (first %)) %) @calls)]
                 (is (= ["Page" page-class true "b1 #Page" 8 "#Page"]
                        (subvec tag-call 1)))
                 (is (= [:insert-command "edit-input" "" :markdown
                         {:last-pattern "#Page"
                          :end-pattern nil
                          :command :page-ref}]
                        insert-call)))))
            (p/catch
             (fn [error]
               (is false (str error))))
            (p/finally
             (fn []
               (restore!)
               (done)))))))

(deftest hashtag-chosen-keeps-input-value-when-menu-click-loses-cursor-test
  (async done
    (let [page-id #uuid "55555555-5555-5555-5555-555555555555"
          page-class {:db/id 4
                      :block/uuid page-id
                      :block/title "Page"
                      :block/name "page"
                      :db/ident :logseq.class/Page
                      :block/tags [{:db/ident :logseq.class/Tag}]}
          input (doto (js-obj)
                  (aset "value" "b1 #Page")
                  (aset "selectionStart" 0)
                  (aset "selectionEnd" 0)
                  (aset "focus" (fn [])))
          event (doto (js-obj)
                  (aset "identifier" "auto-complete/select")
                  (aset "preventDefault" (fn []))
                  (aset "stopPropagation" (fn [])))
          calls (atom [])
          restore! (install-hashtag-on-chosen-stubs! page-class calls)]
        (-> (try
              ((page-handler/on-chosen-handler input "edit-input" 4 :markdown)
               {:block/uuid page-id
                :block/title "Page"}
               event)
              (catch :default error
                (p/rejected error)))
            (p/then
             (fn []
               (let [tag-call (some #(when (= :tag-on-chosen (first %)) %) @calls)
                     insert-call (some #(when (= :insert-command (first %)) %) @calls)]
                 (is (= ["Page" page-class true "b1 #Page" 8 "#Page"]
                        (subvec tag-call 1)))
                 (is (= [:insert-command "edit-input" "" :markdown
                         {:last-pattern "#Page"
                          :end-pattern nil
                          :command :page-ref}]
                        insert-call)))))
            (p/catch
             (fn [error]
               (is false (str error))))
            (p/finally
             (fn []
               (restore!)
               (done)))))))

(deftest hashtag-chosen-skips-org-directive-query-test
  (let [input (doto (js-obj)
                (aset "value" "#+BEGIN_NOTE")
                (aset "selectionStart" 12)
                (aset "selectionEnd" 12)
                (aset "focus" (fn [])))
        event (doto (js-obj)
                (aset "identifier" "auto-complete/shift-complete")
                (aset "preventDefault" (fn []))
                (aset "stopPropagation" (fn [])))
        calls (atom [])
        restore! (install-hashtag-on-chosen-stubs! {:block/title "ignored"} calls)]
    (try
      ((page-handler/on-chosen-handler input "edit-input" 1 :markdown)
       {:block/title "New tag +BEGIN_NOTE"}
       event)
      (is (nil? (some #(when (= :tag-on-chosen (first %)) %) @calls))
          "Org directives do not create tags")
      (is (nil? (some #(when (= :insert-command (first %)) %) @calls))
          "Org directives do not rewrite the editor as a tag")
      (is (some #(= :clear-editor-action (first %)) @calls)
          "Hashtag search is closed without creating a tag")
      (finally
        (restore!)))))

(defn- autocomplete-input
  [value pos]
  (doto (js-obj)
    (aset "value" value)
    (aset "selectionStart" pos)
    (aset "selectionEnd" pos)
    (aset "focus" (fn []))))

(defn- autocomplete-select-event
  []
  (doto (js-obj)
    (aset "identifier" "auto-complete/select")
    (aset "preventDefault" (fn []))
    (aset "stopPropagation" (fn []))))

(defn- <save-new-page-reference
  [title page]
  (let [block {:db/id 42 :block/uuid (random-uuid) :block/title ""}
        input (autocomplete-input (str "[[" title "]]") (+ 2 (count title)))
        creation (p/deferred)
        saved (atom nil)
        previous-state (state/get-state)]
    (state/set-state! :editor/block-refs #{})
    (p/with-redefs [state/get-input (constantly input)
                    state/get-edit-block (constantly block)
                    state/get-date-formatter (constantly "yyyy/MM/dd")
                    state/get-editor-info (constantly nil)
                    commands/insert! (fn [_ value _] (set! (.-value input) value))
                    page-handler/<create! (fn [_ _] creation)
                    db-transact/apply-outliner-ops
                    (fn [_ ops _] (reset! saved (get-in ops [0 1 0])))]
      (let [choose (page-handler/on-chosen-handler input "edit-input" 2 :markdown)
            completion (choose {:block/title (str (t :editor/new-page) " " title)}
                               (autocomplete-select-event))
            value (.-value input)
            expected-ref (str "[[" (:block/uuid page) "]]")
            save (editor-handler/save-block-if-changed! block value)]
        (is (= (str "[[" (:block/title page) "]]") value))
        (p/resolve! creation page)
        (-> (p/do!
             (p/all [completion save])
             (is (= expected-ref (:block/title @saved)))
             (is (= [(:block/uuid page)] (mapv :block/uuid (:block/refs @saved))))
             (editor-handler/save-block-if-changed! block (str value " more"))
             (is (= (str expected-ref " more") (:block/title @saved))))
            (p/finally #(state/replace-state! previous-state)))))))

(deftest save-new-page-reference-before-creation-finishes-test
  (async done
    (-> (p/do!
         (<save-new-page-reference "Projects/Launch"
                                   {:db/id 12 :block/title "Launch" :block/name "launch"
                                    :block/uuid (random-uuid)})
         (<save-new-page-reference "2026/05/18"
                                   {:db/id 13 :block/title "2026/05/18" :block/journal-day 20260518
                                    :block/uuid #uuid "00000001-2026-0518-0000-000000000000"}))
        (p/catch (fn [error] (is false (str error))))
        (p/finally done))))

(defn- run-hashtag-convert-selection
  [page-id]
  (try
    ((page-handler/on-chosen-handler (autocomplete-input "#test" 5) "edit-input" 0 :markdown)
     {:block/title "test"
      :db/id 4
      :block/uuid page-id
      :convert-page-to-tag? true}
     (autocomplete-select-event))
    (catch :default error
      (p/rejected error))))

(defn- install-convert-page-to-tag-stubs!
  "Like `install-hashtag-on-chosen-stubs!` but <get-block resolves entities
   from the get-block-results queue atom (pre/post-conversion snapshots) and
   convert-page-to-tag! is stubbed too. Returns a restore fn."
  [get-block-results calls]
  (let [restore-hashtag! (install-hashtag-on-chosen-stubs! nil calls)
        original-convert-page-to-tag! db-page-handler/convert-page-to-tag!]
    (set! db-async/<get-block
          (fn [repo id opts]
            (swap! calls conj [:get-block repo id opts])
            (let [result (first @get-block-results)]
              (swap! get-block-results
                     (fn [results] (if (next results) (next results) results)))
              (p/resolved result))))
    (set! db-page-handler/convert-page-to-tag!
          (fn [& args]
            (swap! calls conj (into [:convert-page-to-tag] args))
            (p/resolved nil)))
    (fn []
      (set! db-page-handler/convert-page-to-tag! original-convert-page-to-tag!)
      (restore-hashtag!))))

(deftest hashtag-convert-page-to-tag-uses-post-conversion-snapshot-test
  (async done
    (let [page-id #uuid "66666666-6666-6666-6666-666666666666"
          page-entity {:db/id 4
                       :block/uuid page-id
                       :block/title "test"
                       :block/name "test"
                       :block/tags [{:db/ident :logseq.class/Page}]}
          class-entity (assoc page-entity
                              :db/ident :logseq.class.test
                              :block/tags [{:db/ident :logseq.class/Tag}])
          get-block-results (atom [page-entity class-entity])
          calls (atom [])
          restore! (install-convert-page-to-tag-stubs! get-block-results calls)]
      (-> (run-hashtag-convert-selection page-id)
          (p/then
           (fn []
             (let [convert-calls (filter #(= :convert-page-to-tag (first %)) @calls)
                   get-block-calls (filter #(= :get-block (first %)) @calls)
                   tag-call (some #(when (= :tag-on-chosen (first %)) %) @calls)
                   insert-call (some #(when (= :insert-command (first %)) %) @calls)]
               (is (= 1 (count convert-calls))
                   "convert-page-to-tag! runs once for the pre-conversion page")
               (is (= [page-entity] (subvec (first convert-calls) 1)))
               (is (= 2 (count get-block-calls))
                   "chosen-result is re-resolved after conversion")
               (is (= ["test" class-entity true "#test" 5 "#test"]
                      (subvec tag-call 1))
                   "tag-on-chosen sees the post-conversion class snapshot")
               (is (= [:insert-command "edit-input" "" :markdown
                       {:last-pattern "#test"
                        :end-pattern nil
                        :command :page-ref}]
                      insert-call)))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (restore!)
             (done)))))))

(deftest hashtag-convert-page-to-tag-rejected-keeps-editor-text-test
  (async done
    (let [page-id #uuid "77777777-7777-7777-7777-777777777777"
          page-entity {:db/id 4
                       :block/uuid page-id
                       :block/title "test"
                       :block/name "test"
                       :block/tags [{:db/ident :logseq.class/Page}]}
          ;; Conversion rejected (e.g. duplicate tag): page is still a Page
          get-block-results (atom [page-entity])
          calls (atom [])
          restore! (install-convert-page-to-tag-stubs! get-block-results calls)]
      (-> (run-hashtag-convert-selection page-id)
          (p/then
           (fn []
             (let [convert-calls (filter #(= :convert-page-to-tag (first %)) @calls)
                   tag-call (some #(when (= :tag-on-chosen (first %)) %) @calls)
                   insert-call (some #(when (= :insert-command (first %)) %) @calls)]
               (is (= 1 (count convert-calls))
                   "convert-page-to-tag! is still attempted")
               (is (nil? insert-call)
                   "rejected conversion does not rewrite the typed hashtag")
               (is (nil? tag-call)
                   "rejected conversion does not tag the block"))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (restore!)
             (done)))))))

(deftest hashtag-class-alias-does-not-convert-page-test
  (async done
    (let [alias-id #uuid "88888888-8888-8888-8888-888888888888"
          class-id #uuid "99999999-9999-9999-9999-999999999999"
          alias-entity {:db/id 5
                        :block/uuid alias-id
                        :block/title "ET"
                        :block/name "et"
                        :block/tags [{:db/ident :logseq.class/Page}]
                        :block/alias-source-page-class? true
                        :block/alias-source-page-id 6
                        :block/alias-source-page-uuid class-id}
          class-entity {:db/id 6
                        :block/uuid class-id
                        :block/title "Example Tag"
                        :block/name "example tag"
                        :db/ident :user.class/ExampleTag
                        :block/tags [{:db/ident :logseq.class/Tag}]}
          get-block-results (atom [alias-entity])
          calls (atom [])
          restore! (install-convert-page-to-tag-stubs! get-block-results calls)]
      (set! db-async/<get-alias-source-page
            (fn [repo id]
              (swap! calls conj [:get-alias-source-page repo id])
              (p/resolved class-entity)))
      (-> (try
            ((page-handler/on-chosen-handler (autocomplete-input "#ET" 3) "edit-input" 0 :markdown)
             {:block/title "ET"
              :db/id 5
              :block/uuid alias-id
              :convert-page-to-tag? true}
             (autocomplete-select-event))
            (catch :default error
              (p/rejected error)))
          (p/then
           (fn []
             (let [convert-calls (filter #(= :convert-page-to-tag (first %)) @calls)
                   tag-call (some #(when (= :tag-on-chosen (first %)) %) @calls)
                   insert-call (some #(when (= :insert-command (first %)) %) @calls)]
               (is (empty? convert-calls)
                   "An alias of a tag must never be converted")
               (is (= ["Example Tag" class-entity true "#ET" 3 "#ET"]
                      (subvec tag-call 1))
                   "Choosing the alias tags the block with the source tag")
               (is (= [:insert-command "edit-input" "" :markdown
                       {:last-pattern "#ET"
                        :end-pattern nil
                        :command :page-ref}]
                      insert-call)))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (restore!)
             (done)))))))


(deftest chosen-result-loads-uuid-result-through-worker-test
  (async done
    (let [tag-id #uuid "22222222-2222-2222-2222-222222222222"
          loaded-tag {:db/id 11
                      :block/uuid tag-id
                      :block/title "Tag"
                      :block/name "tag"}
          calls (atom [])
          previous-worker @state/*db-worker]
      (reset! state/*db-worker
              (fn [api repo requests]
                (case api
                  :thread-api/get-blocks
                  (do
                    (swap! calls conj [api repo requests])
                    (p/resolved [{:id (str tag-id) :block loaded-tag}]))

                  (p/resolved nil))))
      (-> (#'page-handler/<chosen-result
           "test"
           {:block/uuid tag-id
            :block/title "Tag"})
          (p/then
           (fn [result]
             (is (= loaded-tag result))
             (is (= [[:thread-api/get-blocks
                      "test"
                      [{:id (str tag-id) :opts {:children? false}}]]]
                    @calls))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (reset! state/*db-worker previous-worker)
             (done)))))))

(deftest reorder-favorites-uses-worker-outliner-ops-test
  (async done
    (let [page-a #uuid "11111111-1111-1111-1111-111111111111"
          page-b #uuid "22222222-2222-2222-2222-222222222222"
          calls (atom [])
          previous-state (state/get-state)
          previous-worker @state/*db-worker
          original-update-favorites-updated! state/update-favorites-updated!]
      (state/swap-state! assoc :git/current-repo "test")
      (reset! state/*db-worker
              (fn [api repo & args]
                (swap! calls conj (into [api repo] args))
                (case api
                  :thread-api/reorder-favorites (p/resolved nil)
                  (p/resolved nil))))
      (set! state/update-favorites-updated!
            (fn []
              (swap! calls conj [:favorites-updated])))
      (-> (page-handler/<reorder-favorites! [page-a page-b])
          (p/then
           (fn []
             (let [calls' (vec (remove #(= :thread-api/update-thread-atom (first %)) @calls))]
               (is (= [[:thread-api/reorder-favorites "test" [page-a page-b]]
                       [:favorites-updated]]
                      calls')))))
          (p/catch
           (fn [error]
             (is false (str error))))
          (p/finally
           (fn []
             (set! state/update-favorites-updated! original-update-favorites-updated!)
             (reset! state/*db-worker previous-worker)
             (state/replace-state! previous-state)
             (done)))))))

(deftest today-journal-actions-load-page-through-worker-test
  (async done
    (let [calls (atom [])
          journal-page-results (atom [nil {:db/id 42}])
          created-page {:block/title "Jul 7th, 2026"}
          previous-state (state/get-state)
          previous-worker @state/*db-worker]
      (state/swap-state! assoc :git/current-repo "test")
      (reset! state/*db-worker
              (fn [& args]
                (if (= :thread-api/get-journal-page-by-day (first args))
                  (let [result (first @journal-page-results)]
                    (swap! journal-page-results rest)
                    (swap! calls conj (vec args))
                    (p/resolved result))
                  (p/resolved nil))))
      (p/with-redefs [date/today (constantly "Jul 7th, 2026")
                      date/today-journal-day (constantly 20260707)
                      state/set-today!
                      (fn [title]
                        (swap! calls conj [:set-today title]))
                      page-handler/<create!
                      (fn [& args]
                        (swap! calls conj (vec args))
                        (p/resolved created-page))
                      plugin-handler/hook-plugin-app
                      (fn [& args]
                        (swap! calls conj (vec args)))
                      state/sidebar-add-block!
                      (fn [& args]
                        (swap! calls conj (vec args)))]
        (-> (p/do!
             (page-handler/create-today-journal!)
             (page-handler/open-today-in-sidebar))
            (p/then
             (fn []
               (is (= [[:set-today "Jul 7th, 2026"]
                       [:thread-api/get-journal-page-by-day "test" 20260707]
                       ["Jul 7th, 2026" {:redirect? false
                                          :split-namespace? false
                                          :today-journal? true}]
                       [:today-journal-created {:title "jul 7th, 2026"}]
                       [:thread-api/get-journal-page-by-day "test" 20260707]
                       ["test" 42 :page]]
                      @calls))))
            (p/catch
             (fn [error]
               (is false (str error))))
            (p/finally
             (fn []
               (state/replace-state! previous-state)
               (reset! state/*db-worker previous-worker)
               (done))))))))

(deftest copy-page-url-uses-web-url-when-graph-id-is-known-test
  (let [page-uuid #uuid "33333333-3333-3333-3333-333333333333"
        copied (atom nil)
        shown (atom [])]
    (with-redefs [graph-handler/current-graph-id (constantly "remote-graph-uuid")
                  state/get-current-repo (constantly "logseq_db_work")
                  util/copy-to-clipboard! (fn [text & _opts]
                                            (reset! copied text))
                  notification/show! (fn [content status & _]
                                       (swap! shown conj [content status]))]
      (page-handler/copy-page-url page-uuid)
      (is (= (url-util/get-logseq-web-page-url config/app-website
                                               "remote-graph-uuid"
                                               (str page-uuid))
             @copied))
      (is (string/includes? @copied "/#/page/"))
      (is (not (string/starts-with? @copied "https://logseq.com/")))
      (is (empty? @shown)))))

(deftest copy-page-url-uses-desktop-url-when-graph-id-is-missing-test
  (let [page-uuid #uuid "33333333-3333-3333-3333-333333333333"
        copied (atom nil)
        shown (atom [])]
    (with-redefs [graph-handler/current-graph-id (constantly nil)
                  state/get-current-repo (constantly "logseq_db_work")
                  util/copy-to-clipboard! (fn [text & _opts]
                                            (reset! copied text))
                  notification/show! (fn [content status & _]
                                       (swap! shown conj [content status]))]
      (page-handler/copy-page-url page-uuid)
      (is (= "logseq://graph/work?block-id=33333333-3333-3333-3333-333333333333"
             @copied))
      (is (empty? @shown)))))

(deftest copy-page-url-uses-desktop-url-for-local-graph-id-test
  (let [page-uuid #uuid "33333333-3333-3333-3333-333333333333"
        copied (atom nil)
        shown (atom [])]
    (with-redefs [graph-handler/current-graph-id (constantly "00000000-b7a0-4824-9d31-60fdbf37d922")
                  state/get-current-repo (constantly "logseq_db_work")
                  util/copy-to-clipboard! (fn [text & _opts]
                                            (reset! copied text))
                  notification/show! (fn [content status & _]
                                       (swap! shown conj [content status]))]
      (page-handler/copy-page-url page-uuid)
      (is (= "logseq://graph/work?block-id=33333333-3333-3333-3333-333333333333"
             @copied))
      (is (not (string/includes? @copied "app.logseq.com")))
      (is (empty? @shown)))))

(deftest copy-page-url-uses-desktop-url-for-self-hosted-sync-graph-test
  (let [page-uuid #uuid "33333333-3333-3333-3333-333333333333"
        copied (atom nil)
        shown (atom [])]
    (with-redefs [graph-handler/current-graph-id (constantly "remote-graph-uuid")
                  config/get-custom-sync-server-url (constantly "https://sync.example.com")
                  state/get-current-repo (constantly "logseq_db_work")
                  util/copy-to-clipboard! (fn [text & _opts]
                                            (reset! copied text))
                  notification/show! (fn [content status & _]
                                       (swap! shown conj [content status]))]
      (page-handler/copy-page-url page-uuid)
      (is (= "logseq://graph/work?block-id=33333333-3333-3333-3333-333333333333"
             @copied))
      (is (not (string/includes? @copied "app.logseq.com")))
      (is (empty? @shown)))))

(deftest copy-page-url-warns-when-no-url-can-be-built-test
  (let [shown (atom [])]
    (with-redefs [graph-handler/current-graph-id (constantly nil)
                  state/get-current-repo (constantly nil)
                  util/copy-to-clipboard! (fn [& _]
                                            (throw (js/Error. "must not copy")))
                  notification/show! (fn [content status & _]
                                       (swap! shown conj [content status]))]
      (page-handler/copy-page-url #uuid "33333333-3333-3333-3333-333333333333")
      (is (= [[(t :page/copy-url-unavailable-warning) :warning]]
             @shown))
      (page-handler/copy-page-url nil)
      (is (= [[(t :page/copy-url-unavailable-warning) :warning]
              [(t :page/no-page-found-to-copy) :warning]]
             @shown)))))
